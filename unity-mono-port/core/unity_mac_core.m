// Generic macOS native platform core for Unity (Mono) visual novel ports (libunitymac.dylib).
// Provides: Application::get_dataPath redirect, ProMotion 60fps cap, notched safe-area fullscreen canvas,
// visibleFrame bidirectional window clamping, XDR notification-storm deduplication, trackpad discrete/continuous
// scroll filtering, Command/Control/IME paired key suppression, async-signal-safe SIGTERM handling,
// POSIX atomic file writes, and Win32 (user32/comdlg32/kernel32) + System.Drawing GDI+ shims.
#import "unity_mac_core.h"
#import <ImageIO/ImageIO.h>
#import <Accelerate/Accelerate.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#import <objc/message.h>
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <math.h>
#include <pthread.h>
#include <signal.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

static __weak NSWindow *g_gameWindow;
static __weak NSScreen *g_lastScreen;
static BOOL g_clampingWindow;
static BOOL g_pendingClampAfterDrag;
static BOOL g_systemSleeping;
static atomic_int g_displayChangeGen;
static atomic_int g_wakeGen;
static atomic_int g_focusGen;
static atomic_int g_appActive = 1;
static atomic_int g_unityTextInputFocused = 0;
static atomic_int g_continuousScrollMode = 0;
static atomic_int g_importedSaveFlags = 0;
static atomic_int g_pendingTextEditAction = 0;
static atomic_uint g_atomicTmpSeq = 0;
static volatile sig_atomic_t g_sigtermReceived = 0;
static dispatch_source_t g_sigtermSource;

BOOL umac_is_batch_mode(void) {
    const char *qa = getenv("UNITY_PORT_QA_MODE");
    if (qa && *qa && strcmp(qa, "0") != 0) return YES;
    id lsui = [NSBundle.mainBundle objectForInfoDictionaryKey:@"LSUIElement"];
    if ([lsui respondsToSelector:@selector(boolValue)] && [lsui boolValue]) return YES;
    for (NSString *arg in NSProcessInfo.processInfo.arguments) {
        if ([arg isEqualToString:@"-batchmode"] || [arg isEqualToString:@"-nographics"]) return YES;
    }
    return NO;
}

static BOOL IsPrimaryGameWindow(NSWindow *w) {
    if (!w || !w.contentView) return NO;
    if ([w isKindOfClass:NSPanel.class]) return NO;
    if (w.level != NSNormalWindowLevel) return NO;
    return YES;
}

NSWindow *umac_game_window(void) {
    NSWindow *w = nil;
    if (IsPrimaryGameWindow(NSApp.mainWindow)) w = NSApp.mainWindow;
    else if (IsPrimaryGameWindow(NSApp.keyWindow)) w = NSApp.keyWindow;
    if (!w) {
        NSWindow *cached = g_gameWindow;
        if (cached && [NSApp.windows containsObject:cached] && IsPrimaryGameWindow(cached)) w = cached;
    }
    if (!w) {
        for (NSWindow *x in NSApp.windows) {
            if (x.isVisible && IsPrimaryGameWindow(x)) { w = x; break; }
        }
    }
    if (!w) {
        for (NSWindow *x in NSApp.windows) {
            if (IsPrimaryGameWindow(x)) { w = x; break; }
        }
    }
    if (w) {
        g_gameWindow = w;
        if (w.screen) g_lastScreen = w.screen;
    }
    return w;
}

static NSScreen *GameScreen(void) {
    NSWindow *w = umac_game_window();
    if (w && w.screen) {
        g_lastScreen = w.screen;
        return w.screen;
    }
    NSScreen *cached = g_lastScreen;
    if (cached && [NSScreen.screens containsObject:cached]) return cached;
    return NSScreen.screens.firstObject ?: NSScreen.mainScreen;
}

void umac_on_main(void (^block)(void)) {
    if (NSThread.isMainThread) block(); else dispatch_sync(dispatch_get_main_queue(), block);
}

#pragma mark - Application.dataPath redirect (zero-copy in-place mount)

static char g_dataPath[PATH_MAX];
static void *(*p_mono_string_new)(void *domain, const char *text);
static void *(*p_mono_domain_get)(void);
static void *DataPathOverride(void) { return p_mono_string_new(p_mono_domain_get(), g_dataPath); }

#pragma mark - 60 fps cap across 60/120/144/arbitrary Hz displays

typedef void (*SetIntFn)(int32_t);
typedef int32_t (*GetIntFn)(void);
static SetIntFn orig_setVsync;
static SetIntFn orig_setTargetFps;
static int32_t g_gameVsync = 1;
static int32_t g_gameTargetFps = -1;
static int32_t g_lastAppliedVsync = -999;
static int32_t g_lastAppliedFps = -999;
static int32_t g_lastLoggedHz = -1;
static int32_t g_lastLoggedLimit = -1;

UMAC_EXPORT void umac_calc_frame_cap(int32_t hz, int32_t limit, int32_t game_vsync, int32_t game_fps,
                                     int32_t *out_vsync, int32_t *out_fps) {
    if (hz <= 0) hz = 60;
    int32_t eff_vsync = game_vsync;
    int32_t eff_fps = game_fps;
    if (game_vsync <= 0) {
        eff_vsync = 0;
        if (limit && (eff_fps <= 0 || eff_fps > 60)) eff_fps = 60;
    } else if (!limit || hz <= 65) {
        eff_vsync = game_vsync > 4 ? 4 : game_vsync;
        eff_fps = -1;
    } else {
        int32_t mult = (hz + 30) / 60;
        if (mult >= 2 && mult <= 4 && abs(hz - mult * 60) <= 2) {
            eff_vsync = game_vsync < mult ? mult : game_vsync;
            if (eff_vsync > 4) eff_vsync = 4;
            eff_fps = -1;
        } else {
            eff_vsync = 0;
            eff_fps = 60;
        }
    }
    if (out_vsync) *out_vsync = eff_vsync;
    if (out_fps) *out_fps = eff_fps;
}

static void ApplyFrameCap(BOOL logChanges) {
    if (!orig_setVsync) return;
    NSScreen *s = GameScreen();
    int32_t hz = (s && s.maximumFramesPerSecond > 0) ? (int32_t)s.maximumFramesPerSecond : 60;
    int32_t limit = [NSUserDefaults.standardUserDefaults boolForKey:@"LimitFrameRate"] ? 1 : 0;
    int32_t effVsync = 1, effFps = -1;
    umac_calc_frame_cap(hz, limit, g_gameVsync, g_gameTargetFps, &effVsync, &effFps);

    if (effVsync != g_lastAppliedVsync) {
        g_lastAppliedVsync = effVsync;
        orig_setVsync(effVsync);
    }
    if (orig_setTargetFps && effFps != g_lastAppliedFps) {
        g_lastAppliedFps = effFps;
        orig_setTargetFps(effFps);
    }
    if (logChanges && (hz != g_lastLoggedHz || limit != g_lastLoggedLimit)) {
        g_lastLoggedHz = hz;
        g_lastLoggedLimit = limit;
        if (!limit) {
            fprintf(stderr, "[UnityMac] frame cap: %d Hz display, off (vsync=%d)\n", hz, effVsync);
        } else if (effVsync == 0 && effFps == 60) {
            fprintf(stderr, "[UnityMac] frame cap: %d Hz non-multiple display, targetFrameRate=60 (vsync=0)\n", hz);
        } else if (effVsync > 1) {
            fprintf(stderr, "[UnityMac] frame cap: %d Hz display, one frame per %d vblanks (%d fps)\n",
                    hz, effVsync, hz / effVsync);
        } else {
            fprintf(stderr, "[UnityMac] frame cap: %d Hz display, native hardware VSync (vsync=%d)\n", hz, effVsync);
        }
    }
}

static void SetVsyncOverride(int32_t v) {
    g_gameVsync = v;
    ApplyFrameCap(NO);
}
static int32_t GetVsyncOverride(void) { return g_gameVsync; }

static void SetTargetFpsOverride(int32_t fps) {
    g_gameTargetFps = fps;
    ApplyFrameCap(NO);
}
static int32_t GetTargetFpsOverride(void) { return g_gameTargetFps; }

static void UpdateFrameCap(void) { ApplyFrameCap(YES); }

static void *UnityIcall(void *mono, const char *klass, const char *method, int nargs) {
    void *(*name_new)(const char *) = dlsym(mono, "mono_assembly_name_new");
    void *(*loaded)(void *) = dlsym(mono, "mono_assembly_loaded");
    void *(*get_image)(void *) = dlsym(mono, "mono_assembly_get_image");
    void *(*class_from_name)(void *, const char *, const char *) = dlsym(mono, "mono_class_from_name");
    void *(*method_from_name)(void *, const char *, int) = dlsym(mono, "mono_class_get_method_from_name");
    void *(*lookup)(void *) = dlsym(mono, "mono_lookup_internal_call");
    if (!name_new || !loaded || !get_image || !class_from_name || !method_from_name || !lookup) return NULL;
    void *aname = name_new("UnityEngine.CoreModule");
    void *assembly = aname ? loaded(aname) : NULL;
    void *image = assembly ? get_image(assembly) : NULL;
    void *cls = image ? class_from_name(image, "UnityEngine", klass) : NULL;
    void *m = cls ? method_from_name(cls, method, nargs) : NULL;
    return m ? lookup(m) : NULL;
}

static BOOL InstallFrameCap(void *mono, void (*add_icall)(const char *, const void *)) {
    GetIntFn getVsync = UnityIcall(mono, "QualitySettings", "get_vSyncCount", 0);
    orig_setVsync = UnityIcall(mono, "QualitySettings", "set_vSyncCount", 1);
    if (!getVsync || !orig_setVsync) return NO;
    g_gameVsync = getVsync();
    add_icall("UnityEngine.QualitySettings::get_vSyncCount", (const void *)GetVsyncOverride);
    add_icall("UnityEngine.QualitySettings::set_vSyncCount", (const void *)SetVsyncOverride);

    GetIntFn getFps = UnityIcall(mono, "Application", "get_targetFrameRate", 0);
    orig_setTargetFps = UnityIcall(mono, "Application", "set_targetFrameRate", 1);
    if (getFps && orig_setTargetFps) {
        g_gameTargetFps = getFps();
        add_icall("UnityEngine.Application::get_targetFrameRate", (const void *)GetTargetFpsOverride);
        add_icall("UnityEngine.Application::set_targetFrameRate", (const void *)SetTargetFpsOverride);
    }
    UpdateFrameCap();
    [NSNotificationCenter.defaultCenter addObserverForName:NSUserDefaultsDidChangeNotification object:nil
                                                     queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *note) {
        (void)note;
        UpdateFrameCap();
    }];
    return YES;
}

#pragma mark - Windowed visibleFrame bidirectional clamping, notch fullscreen & multi-display refresh

static void ClampWindowToVisibleFrame(BOOL center) {
    if (g_clampingWindow || umac_is_batch_mode()) return;
    NSWindow *w = umac_game_window();
    if (!w || !w.isVisible || w.isMiniaturized || w.inLiveResize) return;
    if (w.styleMask & NSWindowStyleMaskFullScreen) return;
    if (NSEvent.pressedMouseButtons != 0) {
        g_pendingClampAfterDrag = YES;
        return;
    }
    g_pendingClampAfterDrag = NO;
    NSScreen *s = w.screen ?: GameScreen();
    if (!s) return;
    NSRect vis = s.visibleFrame;
    if (vis.size.width <= 0 || vis.size.height <= 0) return;

    NSRect frame = w.frame;
    NSRect content = [w contentRectForFrameRect:frame];
    CGFloat chromeW = frame.size.width - content.size.width;
    CGFloat chromeH = frame.size.height - content.size.height;
    CGFloat availW = MAX(160.0, vis.size.width - chromeW);
    CGFloat availH = MAX(90.0, vis.size.height - chromeH);

    CGFloat cw = content.size.width;
    CGFloat ch = content.size.height;
    if (cw <= 0 || ch <= 0) return;

    CGFloat aspect = cw / ch;
    if (aspect < 0.5 || aspect > 3.5) aspect = 16.0 / 9.0;

    CGFloat scale = MIN(MIN(availW / cw, availH / ch), 1.0);
    BOOL needResize = (scale < 0.999);
    if (needResize) {
        CGFloat targetW = floor(cw * scale);
        CGFloat targetH = floor(targetW / aspect);
        if (targetH > availH) {
            targetH = floor(availH);
            targetW = floor(targetH * aspect);
        }
        if (targetW > availW) {
            targetW = floor(availW);
            targetH = floor(targetW / aspect);
        }
        if (fabs(aspect - (16.0 / 9.0)) < 0.02) {
            CGFloat units = floor(MIN(targetW / 16.0, targetH / 9.0));
            if (units >= 20.0) {
                cw = units * 16.0;
                ch = units * 9.0;
            } else {
                cw = MAX(160.0, targetW);
                ch = MAX(90.0, targetH);
            }
        } else {
            cw = MAX(160.0, targetW);
            ch = MAX(90.0, targetH);
        }
    }

    NSRect newFrame = [w frameRectForContentRect:NSMakeRect(0, 0, cw, ch)];
    BOOL outside = (NSMinX(frame) < NSMinX(vis) - 1.0 || NSMaxX(frame) > NSMaxX(vis) + 1.0 ||
                    NSMinY(frame) < NSMinY(vis) - 1.0 || NSMaxY(frame) > NSMaxY(vis) + 1.0);
    if (center || needResize || outside) {
        newFrame.origin.x = floor(vis.origin.x + (vis.size.width - newFrame.size.width) * 0.5);
        newFrame.origin.y = floor(vis.origin.y + (vis.size.height - newFrame.size.height) * 0.5);
        if (!NSEqualRects(frame, newFrame)) {
            g_clampingWindow = YES;
            [w setFrame:newFrame display:YES];
            g_clampingWindow = NO;
            fprintf(stderr, "[UnityMac] window clamped/centered: %.0fx%.0f content (visible %.0fx%.0f)\n",
                    cw, ch, vis.size.width, vis.size.height);
        }
    }
}

UMAC_EXPORT void umac_clamp_window(int32_t center) {
    umac_on_main(^{ ClampWindowToVisibleFrame(center != 0); });
}

typedef struct { int32_t width, height, refreshRate; } UnityResolution;
static void (*orig_currentResolution)(UnityResolution *);
static int32_t g_loggedCanvasW, g_loggedCanvasH;

static void CurrentResolutionOverride(UnityResolution *r) {
    orig_currentResolution(r);
    NSWindow *w = umac_game_window();
    NSScreen *s = (w && w.screen) ? w.screen : GameScreen();
    if (!s) return;
    NSRect f = s.frame, wf = w ? w.frame : NSZeroRect;
    CGFloat scale = s.backingScaleFactor > 0 ? s.backingScaleFactor : 1.0;
    int32_t screenW = (int32_t)lround(f.size.width * scale);
    int32_t screenH = (int32_t)lround(f.size.height * scale);
    if (screenW > 0 && screenH > 0) {
        r->width = screenW;
        r->height = screenH;
    }
    if (s.maximumFramesPerSecond > 0) r->refreshRate = (int32_t)s.maximumFramesPerSecond;

    CGFloat top = s.safeAreaInsets.top;
    if (top <= 0) return;

    CGFloat menuBand = NSApp.mainMenu ? NSApp.mainMenu.menuBarHeight : 0.0;
    CGFloat maxBand = MIN(top + 24.0, f.size.height * 0.25);
    CGFloat band = MAX(menuBand, top);
    if (band > maxBand) band = top;
    if (w && (w.styleMask & NSWindowStyleMaskFullScreen) &&
        fabs(wf.size.width - f.size.width) < 1.0 && fabs(NSMinY(wf) - NSMinY(f)) < 1.0) {
        CGFloat measured = NSMaxY(f) - NSMaxY(wf);
        if (measured >= top && measured <= maxBand) band = measured;
    }
    int32_t h = (int32_t)lround((f.size.height - band) * scale);
    if (h <= 0 || r->height <= h) return;
    if (r->width != g_loggedCanvasW || h != g_loggedCanvasH) {
        g_loggedCanvasW = r->width;
        g_loggedCanvasH = h;
        fprintf(stderr, "[UnityMac] full-screen canvas %dx%d (reported %dx%d)\n", r->width, h, r->width, r->height);
    }
    r->height = h;
}

static BOOL InstallCanvasFix(void *mono, void (*add_icall)(const char *, const void *)) {
    orig_currentResolution = UnityIcall(mono, "Screen", "get_currentResolution_Injected", 1);
    if (!orig_currentResolution) return NO;
    add_icall("UnityEngine.Screen::get_currentResolution_Injected", (const void *)CurrentResolutionOverride);
    return YES;
}

#pragma mark - Trackpad scroll flood filter & Command/Control/IME hotkey guard

static double g_scrollAccumY = 0.0;
static double g_lastScrollTs = 0.0;
static const double kTrackpadScrollStep = 26.0;

#define MAX_SUPPRESSED_KEYS 16
static uint16_t g_suppressedKeyUps[MAX_SUPPRESSED_KEYS];
static int g_suppressedKeyCount = 0;

static void ResetInputFilterState(void) {
    g_scrollAccumY = 0.0;
    g_lastScrollTs = 0.0;
    g_suppressedKeyCount = 0;
}

static void RecordSuppressedKeyUp(uint16_t keyCode) {
    for (int i = 0; i < g_suppressedKeyCount; i++) {
        if (g_suppressedKeyUps[i] == keyCode) return;
    }
    if (g_suppressedKeyCount < MAX_SUPPRESSED_KEYS) {
        g_suppressedKeyUps[g_suppressedKeyCount++] = keyCode;
    }
}

static BOOL IsSuppressedKeyUp(uint16_t keyCode) {
    for (int i = 0; i < g_suppressedKeyCount; i++) {
        if (g_suppressedKeyUps[i] == keyCode) return YES;
    }
    return NO;
}

static BOOL ConsumeSuppressedKeyUp(uint16_t keyCode) {
    for (int i = 0; i < g_suppressedKeyCount; i++) {
        if (g_suppressedKeyUps[i] == keyCode) {
            g_suppressedKeyUps[i] = g_suppressedKeyUps[--g_suppressedKeyCount];
            return YES;
        }
    }
    return NO;
}

UMAC_EXPORT int32_t umac_is_lang_switch_keycode(uint16_t keycode) {
    switch (keycode) {
        case 8:  // kVK_ANSI_C
        case 14: // kVK_ANSI_E
        case 38: // kVK_ANSI_J
        case 17: // kVK_ANSI_T
            return 1;
        default:
            return 0;
    }
}

UMAC_EXPORT int32_t umac_filter_trackpad_scroll(double dy, int32_t is_precise, int32_t phase, int32_t momentum_phase,
                                                double timestamp, double *io_accum, double *io_last_ts) {
    if (!io_accum || !io_last_ts) return 1;
    if (momentum_phase != (int32_t)NSEventPhaseNone) {
        *io_accum = 0.0;
        return 0;
    }
    if (!is_precise) return 1;
    if (phase == (int32_t)NSEventPhaseBegan || phase == (int32_t)NSEventPhaseMayBegin) {
        *io_accum = 0.0;
    }
    if (*io_last_ts > 0.0 && (timestamp - *io_last_ts) > 0.35) {
        *io_accum = 0.0;
    }
    *io_last_ts = timestamp;
    if (phase == (int32_t)NSEventPhaseEnded || phase == (int32_t)NSEventPhaseCancelled) {
        *io_accum = 0.0;
        return 0;
    }
    if (dy == 0.0) return 0;
    if ((*io_accum > 0.0 && dy < 0.0) || (*io_accum < 0.0 && dy > 0.0)) {
        *io_accum = 0.0;
    }
    *io_accum += dy;
    if (fabs(*io_accum) < kTrackpadScrollStep) return 0;
    if (*io_accum > 0.0) *io_accum = fmin(*io_accum - kTrackpadScrollStep, kTrackpadScrollStep * 0.5);
    else *io_accum = fmax(*io_accum + kTrackpadScrollStep, -kTrackpadScrollStep * 0.5);
    return 1;
}

static BOOL g_observersInstalled = NO;
static id g_scrollMonitor;
static id g_keyMonitor;
static id g_mouseUpMonitor;

static BOOL ObjHasMarkedText(id obj) {
    if (!obj || ![obj respondsToSelector:@selector(hasMarkedText)]) return NO;
    return ((BOOL (*)(id, SEL))objc_msgSend)(obj, @selector(hasMarkedText));
}

static BOOL HasIMEMarkedText(NSWindow *gw) {
    if (!gw) return NO;
    if (ObjHasMarkedText(gw.firstResponder)) return YES;
    Class uivClass = NSClassFromString(@"UnicodeInputView");
    if (uivClass && [uivClass respondsToSelector:@selector(getCurrentEventInputView)]) {
        id cur = ((id (*)(id, SEL))objc_msgSend)(uivClass, @selector(getCurrentEventInputView));
        if (ObjHasMarkedText(cur)) return YES;
    }
    NSView *cv = gw.contentView;
    if (ObjHasMarkedText(cv)) return YES;
    for (NSView *sub in cv.subviews) {
        if (ObjHasMarkedText(sub)) return YES;
    }
    return NO;
}

UMAC_EXPORT int32_t umac_has_ime_marked_text(void) {
    __block BOOL marked = NO;
    umac_on_main(^{ marked = HasIMEMarkedText(umac_game_window()); });
    return marked ? 1 : 0;
}

UMAC_EXPORT void umac_set_text_input_focused(int32_t focused) {
    atomic_store(&g_unityTextInputFocused, focused ? 1 : 0);
}

UMAC_EXPORT int32_t umac_is_text_input_focused(void) {
    return atomic_load(&g_unityTextInputFocused);
}

UMAC_EXPORT void umac_set_continuous_scroll_mode(int32_t enabled) {
    int32_t next = enabled ? 1 : 0;
    int32_t prev = atomic_exchange(&g_continuousScrollMode, next);
    if (prev != next) {
        umac_on_main(^{
            g_scrollAccumY = 0.0;
            g_lastScrollTs = 0.0;
        });
    }
}

UMAC_EXPORT void umac_queue_text_edit_action(int32_t action) {
    atomic_store(&g_pendingTextEditAction, action);
}

UMAC_EXPORT int32_t umac_consume_text_edit_action(void) {
    return atomic_exchange(&g_pendingTextEditAction, 0);
}

UMAC_EXPORT void umac_notify_saves_imported(int32_t flags) {
    atomic_fetch_or(&g_importedSaveFlags, flags);
}

UMAC_EXPORT int32_t umac_consume_imported_saves(void) {
    return atomic_exchange(&g_importedSaveFlags, 0);
}

static void SigtermSignalHandler(int sig) {
    (void)sig;
    g_sigtermReceived = 1;
}

static void InstallSigtermHandler(void) {
    struct sigaction sa;
    memset(&sa, 0, sizeof sa);
    sa.sa_handler = SigtermSignalHandler;
    sigemptyset(&sa.sa_mask);
    sa.sa_flags = SA_RESTART;
    sigaction(SIGTERM, &sa, NULL);

    if (!g_sigtermSource) {
        dispatch_queue_t q = dispatch_get_global_queue(QOS_CLASS_USER_INTERACTIVE, 0);
        g_sigtermSource = dispatch_source_create(DISPATCH_SOURCE_TYPE_SIGNAL, SIGTERM, 0, q);
        if (g_sigtermSource) {
            dispatch_source_set_event_handler(g_sigtermSource, ^{
                g_sigtermReceived = 1;
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3.5 * NSEC_PER_SEC)), q, ^{
                    fprintf(stderr, "[UnityMac] SIGTERM fallback watchdog exiting cleanly (code 0)\n");
                    fflush(NULL);
                    _exit(0);
                });
            });
            dispatch_resume(g_sigtermSource);
        }
    }
}

UMAC_EXPORT int32_t umac_poll_sigterm(void) {
    return g_sigtermReceived ? 1 : 0;
}

UMAC_EXPORT void umac_complete_sigterm_flush(void) {
    dispatch_queue_t q = dispatch_get_global_queue(QOS_CLASS_USER_INTERACTIVE, 0);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.6 * NSEC_PER_SEC)), q, ^{
        fflush(NULL);
        _exit(0);
    });
}

static void SyncParentDirOfPath(const char *path) {
    if (!path || !*path) return;
    NSString *ns = [NSFileManager.defaultManager stringWithFileSystemRepresentation:path length:strlen(path)];
    NSString *dir = ns.stringByDeletingLastPathComponent;
    if (!dir.length) return;
    int dfd = open(dir.fileSystemRepresentation, O_RDONLY | O_DIRECTORY);
    if (dfd >= 0) {
        (void)fsync(dfd);
        close(dfd);
    }
}

UMAC_EXPORT int32_t umac_atomic_write_file(const char *path, const uint8_t *data, int32_t len) {
    if (!path || !*path || len < 0 || (len > 0 && !data)) return -EINVAL;
    NSString *dst = [NSFileManager.defaultManager stringWithFileSystemRepresentation:path length:strlen(path)];
    if (!dst.length) return -EINVAL;
    NSString *dir = dst.stringByDeletingLastPathComponent;
    if (dir.length) {
        NSError *dirErr = nil;
        if (![NSFileManager.defaultManager createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:&dirErr]) {
            return -(errno ? errno : EIO);
        }
    }
    uint32_t seq = atomic_fetch_add(&g_atomicTmpSeq, 1u) + 1u;
    NSString *tmp = [dir stringByAppendingPathComponent:
                     [NSString stringWithFormat:@".%@.tmp.%d.%u", dst.lastPathComponent, (int)getpid(), seq]];
    int fd = open(tmp.fileSystemRepresentation, O_WRONLY | O_CREAT | O_TRUNC, 0644);
    if (fd < 0) return -(errno ? errno : EIO);

    int savedErr = 0;
    int32_t off = 0;
    while (off < len) {
        ssize_t w = write(fd, data + off, (size_t)(len - off));
        if (w < 0) {
            if (errno == EINTR) continue;
            savedErr = errno ? errno : EIO;
            break;
        }
        off += (int32_t)w;
    }
    if (savedErr == 0 && fsync(fd) != 0) savedErr = errno ? errno : EIO;
    if (close(fd) != 0 && savedErr == 0) savedErr = errno ? errno : EIO;
    if (savedErr != 0) {
        unlink(tmp.fileSystemRepresentation);
        return -savedErr;
    }
    if (rename(tmp.fileSystemRepresentation, dst.fileSystemRepresentation) != 0) {
        savedErr = errno ? errno : EIO;
        unlink(tmp.fileSystemRepresentation);
        return -savedErr;
    }
    SyncParentDirOfPath(dst.fileSystemRepresentation);
    return 1;
}

UMAC_EXPORT int32_t umac_atomic_rename_file(const char *src_path, const char *dst_path) {
    if (!src_path || !*src_path || !dst_path || !*dst_path) return -EINVAL;
    if (rename(src_path, dst_path) != 0) return -(errno ? errno : EIO);
    SyncParentDirOfPath(dst_path);
    return 1;
}

UMAC_EXPORT void umac_report_save_write_error(const char *file_name, int32_t err_code) {
    const char *fn = (file_name && *file_name) ? file_name : "save.dat";
    const char *reason = err_code > 0 ? strerror(err_code) : "I/O error";
    fprintf(stderr, "[UnityMac] ERROR: atomic save write failed for %s: %s (errno=%d)\n", fn, reason, err_code);
    if (umac_is_batch_mode()) return;
    NSString *nsFn = @(fn);
    NSString *nsReason = @(reason ?: "未知写入错误");
    dispatch_async(dispatch_get_main_queue(), ^{
        umac_prepare_for_modal_panel();
        NSAlert *a = [NSAlert new];
        a.alertStyle = NSAlertStyleCritical;
        a.messageText = @"存档写入失败";
        a.informativeText = [NSString stringWithFormat:@"无法写入存档文件“%@”（原因：%@）。\n请检查磁盘剩余空间与存档目录读写权限；原有旧存档未被破坏。", nsFn, nsReason];
        [a addButtonWithTitle:@"确定"];
        [a runModal];
        umac_finish_modal_panel();
    });
}

UMAC_EXPORT void umac_prepare_for_modal_panel(void) {
    umac_on_main(^{
        ResetInputFilterState();
        if (umac_is_batch_mode()) return;
        NSWindow *gw = umac_game_window();
        if (gw && (gw.styleMask & NSWindowStyleMaskFullScreen)) {
            SEL toggleSel = NSSelectorFromString(@"ToggleFullscreen:");
            if (![NSApp sendAction:toggleSel to:nil from:nil]) {
                [gw toggleFullScreen:nil];
            }
            NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:0.8];
            while ((gw.styleMask & NSWindowStyleMaskFullScreen) && [deadline timeIntervalSinceNow] > 0) {
                CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.03, false);
            }
        }
    });
}

UMAC_EXPORT void umac_finish_modal_panel(void) {
    umac_on_main(^{
        ResetInputFilterState();
    });
}

typedef struct {
    BOOL valid;
    NSRect frame;
    NSRect visibleFrame;
    CGFloat scale;
    CGFloat safeTop;
    NSInteger maxFps;
    BOOL isFullScreen;
} DisplayGeometrySnapshot;

static DisplayGeometrySnapshot g_lastDisplaySnap;

static DisplayGeometrySnapshot CaptureDisplaySnapshot(NSScreen *s, NSWindow *w) {
    DisplayGeometrySnapshot snap;
    memset(&snap, 0, sizeof snap);
    if (!s) return snap;
    snap.valid = YES;
    snap.frame = s.frame;
    snap.visibleFrame = s.visibleFrame;
    snap.scale = s.backingScaleFactor > 0 ? s.backingScaleFactor : 1.0;
    snap.safeTop = s.safeAreaInsets.top;
    snap.maxFps = s.maximumFramesPerSecond;
    snap.isFullScreen = (w && (w.styleMask & NSWindowStyleMaskFullScreen)) ? YES : NO;
    return snap;
}

static BOOL DisplaySnapshotEquals(const DisplayGeometrySnapshot *a, const DisplayGeometrySnapshot *b) {
    if (!a->valid || !b->valid) return NO;
    return NSEqualRects(a->frame, b->frame) &&
            NSEqualRects(a->visibleFrame, b->visibleFrame) &&
            fabs(a->scale - b->scale) < 0.001 &&
            fabs(a->safeTop - b->safeTop) < 0.1 &&
            a->maxFps == b->maxFps &&
            a->isFullScreen == b->isFullScreen;
}

static BOOL IsDirectTextFieldCommandKey(uint16_t kc) {
    switch (kc) {
        case 0:   // kVK_ANSI_A (Select All)
        case 6:   // kVK_ANSI_Z (Undo/Redo)
        case 7:   // kVK_ANSI_X (Cut)
        case 8:   // kVK_ANSI_C (Copy)
        case 9:   // kVK_ANSI_V (Paste)
        case 51:  // kVK_Delete (⌘Backspace)
        case 115: // kVK_Home
        case 117: // kVK_ForwardDelete
        case 119: // kVK_End
        case 123: // kVK_LeftArrow
        case 124: // kVK_RightArrow
        case 125: // kVK_DownArrow
        case 126: // kVK_UpArrow
            return YES;
        default:
            return NO;
    }
}

static void InstallObserversAndMonitors(void) {
    if (g_observersInstalled) return;
    g_observersInstalled = YES;
    g_lastDisplaySnap = CaptureDisplaySnapshot(GameScreen(), umac_game_window());

    NSNotificationCenter *nc = NSNotificationCenter.defaultCenter;
    for (NSNotificationName n in @[ NSWindowDidChangeScreenNotification,
                                    NSWindowDidChangeBackingPropertiesNotification,
                                    NSApplicationDidChangeScreenParametersNotification ]) {
        [nc addObserverForName:n object:nil queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *note) {
            NSWindow *gw = umac_game_window();
            if (note.object && [note.object isKindOfClass:NSWindow.class] && note.object != gw) return;
            NSScreen *sc = (gw && gw.screen) ? gw.screen : GameScreen();
            DisplayGeometrySnapshot cur = CaptureDisplaySnapshot(sc, gw);
            if (DisplaySnapshotEquals(&g_lastDisplaySnap, &cur)) {
                return;
            }
            g_lastDisplaySnap = cur;
            g_loggedCanvasW = 0; g_loggedCanvasH = 0;
            UpdateFrameCap();
            atomic_fetch_add(&g_displayChangeGen, 1);
            ClampWindowToVisibleFrame(NO);
        }];
    }
    [nc addObserverForName:NSWindowDidExitFullScreenNotification object:nil queue:NSOperationQueue.mainQueue
                usingBlock:^(NSNotification *note) {
        NSWindow *gw = umac_game_window();
        if (note.object && note.object != gw) return;
        dispatch_async(dispatch_get_main_queue(), ^{
            g_lastDisplaySnap = CaptureDisplaySnapshot(GameScreen(), umac_game_window());
            UpdateFrameCap();
            ClampWindowToVisibleFrame(YES);
        });
    }];
    [nc addObserverForName:NSWindowDidEndLiveResizeNotification object:nil queue:NSOperationQueue.mainQueue
                usingBlock:^(NSNotification *note) {
        NSWindow *gw = umac_game_window();
        if (note.object && note.object != gw) return;
        ClampWindowToVisibleFrame(NO);
    }];

    g_mouseUpMonitor = [NSEvent addLocalMonitorForEventsMatchingMask:NSEventMaskLeftMouseUp handler:^NSEvent *(NSEvent *event) {
        if (g_pendingClampAfterDrag) {
            dispatch_async(dispatch_get_main_queue(), ^{
                if (g_pendingClampAfterDrag && NSEvent.pressedMouseButtons == 0) ClampWindowToVisibleFrame(NO);
            });
        }
        return event;
    }];

    [nc addObserverForName:NSApplicationDidResignActiveNotification object:nil queue:NSOperationQueue.mainQueue
                usingBlock:^(NSNotification *note) {
        (void)note;
        ResetInputFilterState();
        atomic_store(&g_appActive, 0);
        atomic_fetch_add(&g_focusGen, 1);
    }];
    [nc addObserverForName:NSApplicationDidBecomeActiveNotification object:nil queue:NSOperationQueue.mainQueue
                usingBlock:^(NSNotification *note) {
        (void)note;
        ResetInputFilterState();
        atomic_store(&g_appActive, 1);
        atomic_fetch_add(&g_focusGen, 1);
        UpdateFrameCap();
        ClampWindowToVisibleFrame(NO);
    }];
    NSNotificationCenter *wnc = NSWorkspace.sharedWorkspace.notificationCenter;
    [wnc addObserverForName:NSWorkspaceWillSleepNotification object:nil queue:NSOperationQueue.mainQueue
                 usingBlock:^(NSNotification *note) {
        (void)note;
        g_systemSleeping = YES;
        ResetInputFilterState();
        fprintf(stderr, "[UnityMac] system sleep detected\n");
    }];
    [wnc addObserverForName:NSWorkspaceDidWakeNotification object:nil queue:NSOperationQueue.mainQueue
                 usingBlock:^(NSNotification *note) {
        (void)note;
        g_systemSleeping = NO;
        ResetInputFilterState();
        g_loggedCanvasW = 0; g_loggedCanvasH = 0;
        g_lastDisplaySnap = CaptureDisplaySnapshot(GameScreen(), umac_game_window());
        atomic_fetch_add(&g_wakeGen, 1);
        atomic_fetch_add(&g_displayChangeGen, 1);
        UpdateFrameCap();
        ClampWindowToVisibleFrame(NO);
        fprintf(stderr, "[UnityMac] system wake detected: refreshing display/audio\n");
    }];

    g_scrollMonitor = [NSEvent addLocalMonitorForEventsMatchingMask:NSEventMaskScrollWheel handler:^NSEvent *(NSEvent *event) {
        NSWindow *gw = umac_game_window();
        if (!gw || event.window != gw) return event;
        if (atomic_load(&g_continuousScrollMode) != 0) return event;
        int32_t pass = umac_filter_trackpad_scroll(event.scrollingDeltaY,
                                                   event.hasPreciseScrollingDeltas ? 1 : 0,
                                                   (int32_t)event.phase,
                                                   (int32_t)event.momentumPhase,
                                                   event.timestamp,
                                                   &g_scrollAccumY,
                                                   &g_lastScrollTs);
        return pass ? event : nil;
    }];

    g_keyMonitor = [NSEvent addLocalMonitorForEventsMatchingMask:(NSEventMaskKeyDown | NSEventMaskKeyUp)
                                                         handler:^NSEvent *(NSEvent *event) {
        NSWindow *gw = umac_game_window();
        uint16_t kc = event.keyCode;
        if (!gw || event.window != gw) {
            if (event.type == NSEventTypeKeyUp) {
                ConsumeSuppressedKeyUp(kc);
            }
            return event;
        }
        NSEventModifierFlags mods = event.modifierFlags & NSEventModifierFlagDeviceIndependentFlagsMask;
        BOOL hasCmd = (mods & NSEventModifierFlagCommand) != 0;
        BOOL hasCtrl = (mods & NSEventModifierFlagControl) != 0;
        BOOL hasOpt = (mods & NSEventModifierFlagOption) != 0;
        BOOL textFocused = atomic_load(&g_unityTextInputFocused) != 0;

        if (event.type == NSEventTypeKeyDown) {
            if (hasCmd) {
                if (event.isARepeat && IsSuppressedKeyUp(kc)) return nil;
                if (textFocused && !hasOpt && !hasCtrl && IsDirectTextFieldCommandKey(kc)) {
                    return event;
                }
                BOOL menuHandled = event.isARepeat ? NO : [NSApp.mainMenu performKeyEquivalent:event];
                if (menuHandled) {
                    RecordSuppressedKeyUp(kc);
                    return nil;
                }
                RecordSuppressedKeyUp(kc);
                return nil;
            }
            if (hasCtrl && !textFocused && umac_is_lang_switch_keycode(kc)) {
                RecordSuppressedKeyUp(kc);
                return nil;
            }
            return event;
        }
        if (event.type == NSEventTypeKeyUp) {
            if (ConsumeSuppressedKeyUp(kc)) return nil;
            return event;
        }
        return event;
    }];
}

UMAC_EXPORT int32_t umac_poll_display_change(void) {
    if (g_pendingClampAfterDrag && NSThread.isMainThread && NSEvent.pressedMouseButtons == 0) {
        ClampWindowToVisibleFrame(NO);
    }
    return atomic_load(&g_displayChangeGen);
}

UMAC_EXPORT void umac_poll_interrupt_state(int32_t *out_wake, int32_t *out_focus_gen, int32_t *out_app_active) {
    if (out_wake) *out_wake = atomic_load(&g_wakeGen);
    if (out_focus_gen) *out_focus_gen = atomic_load(&g_focusGen);
    if (out_app_active) *out_app_active = atomic_load(&g_appActive);
}

UMAC_EXPORT int32_t umac_init(void) {
    InstallSigtermHandler();
    const char *dp = getenv("UNITY_PORT_DATA_PATH");
    if (!dp || !*dp) return 0;
    void *mono = dlopen("@executable_path/../Frameworks/libmonobdwgc-2.0.dylib", RTLD_NOLOAD | RTLD_LAZY);
    if (!mono) mono = RTLD_DEFAULT;
    p_mono_string_new = dlsym(mono, "mono_string_new");
    p_mono_domain_get = dlsym(mono, "mono_domain_get");
    void (*add_icall)(const char *, const void *) = dlsym(mono, "mono_add_internal_call");
    if (!p_mono_string_new || !p_mono_domain_get || !add_icall) return -1;
    strlcpy(g_dataPath, dp, sizeof g_dataPath);
    add_icall("UnityEngine.Application::get_dataPath", (const void *)DataPathOverride);
    if (!NSThread.isMainThread) {
        fprintf(stderr, "[UnityMac] not on the main thread: frame cap, canvas fix and observers skipped\n");
    } else {
        if (!InstallFrameCap(mono, add_icall)) fprintf(stderr, "[UnityMac] frame cap: Unity icalls not found\n");
        if (!InstallCanvasFix(mono, add_icall)) fprintf(stderr, "[UnityMac] canvas fix: Unity icall not found\n");
        InstallObserversAndMonitors();
    }
    return 1;
}

#pragma mark - user32 / kernel32

typedef struct { int32_t x, y; } POINT32;

UMAC_EXPORT intptr_t FindWindow(const char *cls, const char *title) { (void)cls; (void)title; return 1; }

UMAC_EXPORT int32_t SetWindowText(intptr_t hwnd, const char *text) {
    (void)hwnd;
    if (!text || umac_is_batch_mode()) return 1;
    NSString *s = [NSBundle.mainBundle objectForInfoDictionaryKey:@"CFBundleDisplayName"] ?: [NSString stringWithUTF8String:text];
    if (!s) return 0;
    umac_on_main(^{
        NSWindow *w = umac_game_window();
        if (w) w.title = s;
    });
    return 1;
}

UMAC_EXPORT int32_t IsIconic(intptr_t hwnd) {
    (void)hwnd;
    __block BOOL r = NO;
    umac_on_main(^{
        NSWindow *w = umac_game_window();
        r = (w && w.isMiniaturized) || NSApp.isHidden || g_systemSleeping;
    });
    return r ? 1 : 0;
}

static CGFloat WindowScale(void) {
    __block CGFloat s = 1;
    umac_on_main(^{
        NSWindow *w = umac_game_window();
        NSScreen *sc = (w && w.screen) ? w.screen : GameScreen();
        s = w ? w.backingScaleFactor : (sc ? sc.backingScaleFactor : 1.0);
    });
    return s > 0 ? s : 1;
}

UMAC_EXPORT int32_t GetCursorPos(POINT32 *p) {
    if (!p) return 0;
    CGEventRef e = CGEventCreate(NULL);
    if (!e) return 0;
    CGPoint loc = CGEventGetLocation(e);
    CFRelease(e);
    CGFloat s = WindowScale();
    p->x = (int32_t)lround(loc.x * s); p->y = (int32_t)lround(loc.y * s);
    return 1;
}

UMAC_EXPORT int32_t SetCursorPos(int32_t x, int32_t y) {
    if (umac_is_batch_mode()) return 1;
    CGFloat s = WindowScale();
    if (CGWarpMouseCursorPosition(CGPointMake(x / s, y / s)) != kCGErrorSuccess) return 0;
    CGAssociateMouseAndMouseCursorPosition(true);
    return 1;
}

UMAC_EXPORT int32_t ClientToScreen(intptr_t hwnd, POINT32 *p) {
    (void)hwnd;
    if (!p) return 0;
    __block BOOL ok = NO; __block CGFloat ox = 0, oy = 0, s = 1;
    umac_on_main(^{
        NSWindow *w = umac_game_window();
        if (!w) return;
        NSRect cr = [w contentRectForFrameRect:w.frame];
        CGFloat primaryH = NSScreen.screens.firstObject.frame.size.height;
        ox = cr.origin.x; oy = primaryH - (cr.origin.y + cr.size.height); s = w.backingScaleFactor; ok = YES;
    });
    if (!ok) return 0;
    p->x += (int32_t)lround(ox * s); p->y += (int32_t)lround(oy * s);
    return 1;
}

UMAC_EXPORT uint16_t GetUserDefaultUILanguage(void) {
    NSString *l = NSLocale.preferredLanguages.firstObject ?: @"en";
    if ([l hasPrefix:@"zh-Hant-HK"] || [l hasPrefix:@"zh-Hant-MO"] || [l hasPrefix:@"zh-HK"]) return 0x0C04;
    if ([l hasPrefix:@"zh-Hant"] || [l hasPrefix:@"zh-TW"]) return 0x0404;
    if ([l hasPrefix:@"zh"]) return 0x0804;
    if ([l hasPrefix:@"ja"]) return 0x0411;
    if ([l hasPrefix:@"ko"]) return 0x0412;
    return 0x0409;
}

#pragma mark - comdlg32: GetOpenFileNameW / GetSaveFileNameW

typedef struct {
    int32_t lStructSize; void *hwndOwner; void *hInstance;
    char *lpstrFilter; char *lpstrCustomFilter; int32_t nMaxCustFilter; int32_t nFilterIndex;
    char *lpstrFile; int32_t nMaxFile; char *lpstrFileTitle; int32_t nMaxFileTitle;
    char *lpstrInitialDir; char *lpstrTitle; int32_t Flags; int16_t nFileOffset; int16_t nFileExtension;
    char *lpstrDefExt; void *lCustData; void *lpfnHook; char *lpTemplateName; void *pvReserved;
    int32_t dwReserved; int32_t FlagsEx;
} OFN;

static NSString *NextItemUTF8(const char *base, size_t *pos) {
    if (!base) return nil;
    const char *c = base + *pos;
    size_t n = strlen(c);
    if (!n) return nil;
    *pos += n + 1;
    return [NSString stringWithUTF8String:c];
}

static NSString *StrUTF8(const char *s) {
    if (!s || !s[0]) return nil;
    return [NSString stringWithUTF8String:s];
}

static NSArray<NSString *> *FilterExtensions(const char *filter) {
    NSMutableArray<NSString *> *exts = [NSMutableArray array];
    size_t pos = 0;
    NSString *firstLabel = nil;
    for (;;) {
        NSString *label = NextItemUTF8(filter, &pos); if (!label) break;
        if (!firstLabel) firstLabel = label;
        NSString *pattern = NextItemUTF8(filter, &pos); if (!pattern) break;
        for (NSString *p in [pattern componentsSeparatedByString:@";"]) {
            NSString *e = [[p stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet]
                           stringByReplacingOccurrencesOfString:@"*." withString:@""];
            if (e.length && ![e isEqualToString:@"*"] && ![exts containsObject:e.lowercaseString])
                [exts addObject:e.lowercaseString];
        }
    }
    if (exts.count == 0 && firstLabel.length > 0) {
        NSString *low = firstLabel.lowercaseString;
        for (NSString *cand in @[ @"png", @"jpg", @"jpeg", @"bmp", @"webp" ]) {
            NSString *dotted = [@"." stringByAppendingString:cand];
            if ([low containsString:dotted] || [low hasPrefix:[cand stringByAppendingString:@" "]] ||
                [low isEqualToString:cand]) {
                if (![exts containsObject:cand]) [exts addObject:cand];
            }
        }
    }
    return exts;
}

static int32_t WritePathUTF8(OFN *o, NSString *path) {
    if (!o->lpstrFile || o->nMaxFile <= 1) return 0;
    const char *u = path.fileSystemRepresentation;
    size_t ulen = strlen(u);
    if (ulen >= (size_t)o->nMaxFile) {
        fprintf(stderr, "[UnityMac] selected file path exceeds %d UTF-8 bytes (%zu bytes)\n", o->nMaxFile - 1, ulen);
        if (!umac_is_batch_mode()) {
            NSAlert *a = [NSAlert new];
            a.alertStyle = NSAlertStyleWarning;
            a.messageText = @"文件路径过长，无法导入";
            a.informativeText = [NSString stringWithFormat:
                                 @"所选文件的完整路径长度为 %zu 字节，超过游戏原版缓冲区上限（%d 字节）。\n请将该文件移动到桌面或层级较浅的文件夹后重试。",
                                 ulen, o->nMaxFile - 1];
            [a addButtonWithTitle:@"确定"];
            [a runModal];
        }
        return 0;
    }
    strlcpy(o->lpstrFile, u, (size_t)o->nMaxFile);
    return 1;
}

static NSArray<UTType *> *TypesFor(NSArray<NSString *> *exts) {
    NSMutableArray *t = [NSMutableArray array];
    for (NSString *e in exts) { UTType *u = [UTType typeWithFilenameExtension:e]; if (u) [t addObject:u]; }
    return t;
}

UMAC_EXPORT int32_t GetOpenFileNameW(OFN *o) {
    if (!o || umac_is_batch_mode()) return 0;
    __block int32_t ok = 0;
    umac_on_main(^{
        umac_prepare_for_modal_panel();
        NSOpenPanel *p = NSOpenPanel.openPanel;
        p.canChooseFiles = YES; p.canChooseDirectories = NO; p.allowsMultipleSelection = NO;
        NSString *title = StrUTF8(o->lpstrTitle); if (title) p.message = title;
        NSArray *types = TypesFor(FilterExtensions(o->lpstrFilter)); if (types.count) p.allowedContentTypes = types;
        if ([p runModal] == NSModalResponseOK && p.URL) ok = WritePathUTF8(o, p.URL.path);
        umac_finish_modal_panel();
    });
    return ok;
}

UMAC_EXPORT int32_t GetSaveFileNameW(OFN *o) {
    if (!o || umac_is_batch_mode()) return 0;
    __block int32_t ok = 0;
    umac_on_main(^{
        umac_prepare_for_modal_panel();
        NSSavePanel *p = NSSavePanel.savePanel;
        NSString *title = StrUTF8(o->lpstrTitle); if (title) p.message = title;
        NSArray *exts = FilterExtensions(o->lpstrFilter);
        NSArray *types = TypesFor(exts); if (types.count) p.allowedContentTypes = types;
        NSString *preset = StrUTF8(o->lpstrFile); if (preset) p.nameFieldStringValue = preset.lastPathComponent;
        if ([p runModal] == NSModalResponseOK && p.URL) ok = WritePathUTF8(o, p.URL.path);
        umac_finish_modal_panel();
    });
    return ok;
}

#pragma mark - gdiplus subset used by Mono's System.Drawing for save thumbnails

enum { GpOk = 0, GpInvalidParameter = 2, GpOutOfMemory = 3, GpNotImplemented = 6 };
enum { PF24bppRGB = 0x21808, PF32bppRGB = 0x22009, PF32bppARGB = 0x26200A, PF32bppPARGB = 0xE200B };

typedef struct { int32_t w, h, stride, format, bpp; uint8_t *scan0, *owned; } GpBitmap;
typedef struct { GpBitmap *target; int32_t interpolation, pixelOffset, smoothing; } GpGraphics;

static int BytesPerPixel(int32_t f) {
    switch (f) { case PF24bppRGB: return 3; case PF32bppRGB: case PF32bppARGB: case PF32bppPARGB: return 4; }
    return 0;
}

UMAC_EXPORT int32_t GdiplusStartup(uint64_t *token, const void *input, void *output) { (void)input; (void)output; if (token) *token = 1; return GpOk; }
UMAC_EXPORT void GdiplusShutdown(uint64_t *token) { (void)token; }

UMAC_EXPORT int32_t GdipCreateBitmapFromScan0(int32_t w, int32_t h, int32_t stride, int32_t format, uint8_t *scan0, GpBitmap **out) {
    int bpp = BytesPerPixel(format);
    if (!out || w <= 0 || h <= 0 || !bpp) return GpInvalidParameter;
    GpBitmap *b = calloc(1, sizeof *b);
    if (!b) return GpOutOfMemory;
    b->w = w; b->h = h; b->format = format; b->bpp = bpp;
    if (scan0) {
        b->scan0 = scan0; b->stride = stride;
    } else {
        size_t rowBytes = ((size_t)w * (size_t)bpp + 3u) & ~3u;
        if (rowBytes > (size_t)INT32_MAX || (size_t)h > SIZE_MAX / rowBytes) { free(b); return GpInvalidParameter; }
        b->stride = (int32_t)rowBytes;
        b->owned = calloc(rowBytes * (size_t)h, 1);
        if (!b->owned) { free(b); return GpOutOfMemory; }
        b->scan0 = b->owned;
    }
    *out = b;
    return GpOk;
}

UMAC_EXPORT int32_t GdipDisposeImage(GpBitmap *b) { if (b) { free(b->owned); free(b); } return GpOk; }
UMAC_EXPORT int32_t GdipGetImageWidth(GpBitmap *b, uint32_t *w) { if (!b || !w) return GpInvalidParameter; *w = (uint32_t)b->w; return GpOk; }
UMAC_EXPORT int32_t GdipGetImageHeight(GpBitmap *b, uint32_t *h) { if (!b || !h) return GpInvalidParameter; *h = (uint32_t)b->h; return GpOk; }
UMAC_EXPORT int32_t GdipGetImagePixelFormat(GpBitmap *b, int32_t *f) { if (!b || !f) return GpInvalidParameter; *f = b->format; return GpOk; }
UMAC_EXPORT int32_t GdipGetImageGraphicsContext(GpBitmap *b, GpGraphics **g) {
    if (!b || !g) return GpInvalidParameter;
    GpGraphics *x = calloc(1, sizeof *x);
    if (!x) return GpOutOfMemory;
    x->target = b; *g = x; return GpOk;
}
UMAC_EXPORT int32_t GdipDeleteGraphics(GpGraphics *g) { free(g); return GpOk; }
UMAC_EXPORT int32_t GdipSetInterpolationMode(GpGraphics *g, int32_t m) { if (!g) return GpInvalidParameter; g->interpolation = m; return GpOk; }
UMAC_EXPORT int32_t GdipSetPixelOffsetMode(GpGraphics *g, int32_t m) { if (!g) return GpInvalidParameter; g->pixelOffset = m; return GpOk; }
UMAC_EXPORT int32_t GdipSetSmoothingMode(GpGraphics *g, int32_t m) { if (!g) return GpInvalidParameter; g->smoothing = m; return GpOk; }
UMAC_EXPORT int32_t GdipSetVisibleClip_linux(GpGraphics *g, void *rect) { (void)g; (void)rect; return GpOk; }
UMAC_EXPORT int32_t GdipDisposeImageAttributes(void *a) { (void)a; return GpOk; }

static void ToARGB(const GpBitmap *b, uint8_t *dst) {
    for (int y = 0; y < b->h; y++) {
        const uint8_t *row = b->scan0 + (ptrdiff_t)y * b->stride;
        uint8_t *o = dst + (size_t)y * (size_t)b->w * 4;
        for (int x = 0; x < b->w; x++, row += b->bpp, o += 4) {
            o[0] = b->bpp == 4 && b->format != PF32bppRGB ? row[3] : 255; o[1] = row[2]; o[2] = row[1]; o[3] = row[0];
        }
    }
}

UMAC_EXPORT int32_t GdipDrawImageRectI(GpGraphics *g, GpBitmap *src, int32_t x, int32_t y, int32_t w, int32_t h) {
    if (!g || !g->target || !src || src->w <= 0 || src->h <= 0 || w <= 0 || h <= 0) return GpInvalidParameter;
    GpBitmap *dst = g->target;
    if ((size_t)src->w > SIZE_MAX / 4 / (size_t)src->h || (size_t)w > SIZE_MAX / 4 / (size_t)h) return GpInvalidParameter;
    uint8_t *in = malloc((size_t)src->w * (size_t)src->h * 4);
    uint8_t *out = malloc((size_t)w * (size_t)h * 4);
    if (!in || !out) { free(in); free(out); return GpOutOfMemory; }
    ToARGB(src, in);
    vImage_Buffer vi = { in, (vImagePixelCount)src->h, (vImagePixelCount)src->w, (size_t)src->w * 4 };
    vImage_Buffer vo = { out, (vImagePixelCount)h, (vImagePixelCount)w, (size_t)w * 4 };
    vImage_Error e = vImageScale_ARGB8888(&vi, &vo, NULL, kvImageHighQualityResampling | kvImageEdgeExtend);
    if (e == kvImageNoError) {
        for (int yy = 0; yy < h; yy++) {
            int ty = y + yy; if (ty < 0 || ty >= dst->h) continue;
            uint8_t *row = dst->scan0 + (ptrdiff_t)ty * dst->stride;
            const uint8_t *p = out + (size_t)yy * (size_t)w * 4;
            for (int xx = 0; xx < w; xx++, p += 4) {
                int tx = x + xx; if (tx < 0 || tx >= dst->w) continue;
                uint8_t *q = row + tx * dst->bpp;
                q[0] = p[3]; q[1] = p[2]; q[2] = p[1];
                if (dst->bpp == 4) q[3] = dst->format == PF32bppRGB ? 255 : p[0];
            }
        }
    }
    free(in); free(out);
    return e == kvImageNoError ? GpOk : GpInvalidParameter;
}

typedef struct {
    uint8_t Clsid[16]; uint8_t FormatID[16];
    const uint16_t *CodecName, *DllName, *FormatDescription, *FilenameExtension, *MimeType;
    int32_t Flags, Version, SigCount, SigSize;
    const uint8_t *SigPattern, *SigMask;
} GpCodecInfo;

#define GUIDBYTES(a, b, c, d0, d1, d2, d3, d4, d5, d6, d7) \
    { (a) & 0xFF, ((a) >> 8) & 0xFF, ((a) >> 16) & 0xFF, ((a) >> 24) & 0xFF, (b) & 0xFF, ((b) >> 8) & 0xFF, \
      (c) & 0xFF, ((c) >> 8) & 0xFF, d0, d1, d2, d3, d4, d5, d6, d7 }

static const uint8_t kJpegEncoder[16] = GUIDBYTES(0x557CF401u, 0x1A04, 0x11D3, 0x9A, 0x73, 0x00, 0x00, 0xF8, 0x1E, 0xF3, 0x2E);
static const uint8_t kPngEncoder[16]  = GUIDBYTES(0x557CF406u, 0x1A04, 0x11D3, 0x9A, 0x73, 0x00, 0x00, 0xF8, 0x1E, 0xF3, 0x2E);
static const uint8_t kJpegFormat[16]  = GUIDBYTES(0xB96B3CAEu, 0x0728, 0x11D3, 0x9D, 0x7B, 0x00, 0x00, 0xF8, 0x1E, 0xF3, 0x2E);
static const uint8_t kPngFormat[16]   = GUIDBYTES(0xB96B3CAFu, 0x0728, 0x11D3, 0x9D, 0x7B, 0x00, 0x00, 0xF8, 0x1E, 0xF3, 0x2E);
static const uint8_t kQualityParam[16] = GUIDBYTES(0x1D5BE4B5u, 0xFA4A, 0x452D, 0x9C, 0xDD, 0x5D, 0xB3, 0x51, 0x05, 0xE7, 0xEB);
static const uint16_t uJpegName[] = u"Built-in JPEG Codec", uPngName[] = u"Built-in PNG Codec", uDll[] = u"",
    uJpegDesc[] = u"JPEG", uPngDesc[] = u"PNG", uJpegExt[] = u"*.JPG;*.JPEG;*.JPE;*.JFIF", uPngExt[] = u"*.PNG",
    uJpegMime[] = u"image/jpeg", uPngMime[] = u"image/png";

UMAC_EXPORT int32_t GdipGetImageEncodersSize(int32_t *num, int32_t *size) {
    if (!num || !size) return GpInvalidParameter;
    *num = 2; *size = (int32_t)(2 * sizeof(GpCodecInfo)); return GpOk;
}

UMAC_EXPORT int32_t GdipGetImageEncoders(int32_t num, int32_t size, GpCodecInfo *out) {
    if (!out || num < 2 || size < (int32_t)(2 * sizeof(GpCodecInfo))) return GpInvalidParameter;
    memset(out, 0, 2 * sizeof(GpCodecInfo));
    memcpy(out[0].Clsid, kJpegEncoder, 16); memcpy(out[0].FormatID, kJpegFormat, 16);
    out[0].CodecName = uJpegName; out[0].DllName = uDll; out[0].FormatDescription = uJpegDesc;
    out[0].FilenameExtension = uJpegExt; out[0].MimeType = uJpegMime;
    memcpy(out[1].Clsid, kPngEncoder, 16); memcpy(out[1].FormatID, kPngFormat, 16);
    out[1].CodecName = uPngName; out[1].DllName = uDll; out[1].FormatDescription = uPngDesc;
    out[1].FilenameExtension = uPngExt; out[1].MimeType = uPngMime;
    for (int i = 0; i < 2; i++) { out[i].Flags = 0x10007; out[i].Version = 1; }
    return GpOk;
}

static int QualityFrom(const uint8_t *params, int fallback) {
    if (!params) return fallback;
    intptr_t count = 0;
    memcpy(&count, params, sizeof(count));
    if (count <= 0 || count > 64) return fallback;
    for (intptr_t i = 0; i < count; i++) {
        const uint8_t *p = params + sizeof(void *) + (size_t)i * 32;
        if (memcmp(p, kQualityParam, 16) != 0) continue;
        const void *value = NULL;
        memcpy(&value, p + 24, sizeof(value));
        if (value) {
            int32_t q = fallback;
            memcpy(&q, value, sizeof(q));
            return q < 0 ? 0 : q > 100 ? 100 : q;
        }
    }
    return fallback;
}

UMAC_EXPORT int32_t umac_gdiplus_quality_from(const uint8_t *params, int32_t fallback) {
    return (int32_t)QualityFrom(params, fallback);
}

typedef int32_t (*PutBytesFn)(const void *buf, int32_t len);
UMAC_EXPORT int32_t GdipSaveImageToDelegate_linux(GpBitmap *img, void *getBytes, PutBytesFn putBytes, void *seek,
                                                 void *close, void *size, const uint8_t *clsid, const uint8_t *params) {
    (void)getBytes; (void)seek; (void)close; (void)size;
    if (!img || !putBytes || !clsid || img->w <= 0 || img->h <= 0) return GpInvalidParameter;
    BOOL jpeg = !memcmp(clsid, kJpegEncoder, 16), png = !memcmp(clsid, kPngEncoder, 16);
    if (!jpeg && !png) return GpNotImplemented;
    size_t w = (size_t)img->w, h = (size_t)img->h;
    if (w > SIZE_MAX / 4 / h) return GpInvalidParameter;
    uint8_t *rgba = malloc(w * h * 4);
    if (!rgba) return GpOutOfMemory;
    for (size_t y = 0; y < h; y++) {
        const uint8_t *row = img->scan0 + (ptrdiff_t)y * img->stride;
        uint8_t *o = rgba + y * w * 4;
        for (size_t x = 0; x < w; x++, row += img->bpp, o += 4) {
            o[0] = row[2]; o[1] = row[1]; o[2] = row[0];
            o[3] = img->bpp == 4 && img->format != PF32bppRGB ? row[3] : 255;
        }
    }
    CGColorSpaceRef cs = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    CGDataProviderRef dp = CGDataProviderCreateWithData(NULL, rgba, w * h * 4, NULL);
    CGBitmapInfo bmpInfo = (jpeg ? kCGImageAlphaNoneSkipLast : kCGImageAlphaLast) | kCGBitmapByteOrderDefault;
    CGImageRef cg = CGImageCreate(w, h, 8, 32, w * 4, cs, bmpInfo,
                                  dp, NULL, false, kCGRenderingIntentDefault);
    NSMutableData *data = [NSMutableData data];
    CGImageDestinationRef d = CGImageDestinationCreateWithData((__bridge CFMutableDataRef)data,
                                                               (__bridge CFStringRef)(jpeg ? @"public.jpeg" : @"public.png"), 1, NULL);
    NSDictionary *opts = jpeg ? @{ (__bridge NSString *)kCGImageDestinationLossyCompressionQuality: @(QualityFrom(params, 75) / 100.0) } : @{};
    BOOL ok = NO;
    if (d && cg) { CGImageDestinationAddImage(d, cg, (__bridge CFDictionaryRef)opts); ok = CGImageDestinationFinalize(d); }
    if (d) CFRelease(d);
    CGImageRelease(cg); CGDataProviderRelease(dp); CGColorSpaceRelease(cs); free(rgba);
    if (!ok) return GpInvalidParameter;
    const uint8_t *bytes = data.bytes; NSUInteger left = data.length;
    while (left) {
        int32_t chunk = (int32_t)MIN(left, (NSUInteger)65536);
        int32_t n = putBytes(bytes, chunk);
        if (n <= 0) return GpInvalidParameter;
        bytes += n; left -= (NSUInteger)n;
    }
    return GpOk;
}
