// Generic native macOS launcher for Unity (Mono) visual novel ports.
// Mounts the original Windows game folder in place (narrowed symlinks, zero copies, read-only use),
// optionally redirects Mount/<FONT_BUNDLE_REL> to the bundled Metal-patched font AssetBundle,
// guards SaveData permissions before Unity boots, provides Simplified Chinese menus with rotating
// auto-backup & Windows save import (including global-only whitelist & profile normalization hooks),
// then hands off to UnityPlayer.dylib's PlayerMain.
#import <AppKit/AppKit.h>
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <stdint.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

#ifndef PORT_CFG_SUPPORT_DIR
#define PORT_CFG_SUPPORT_DIR "UnityGame"
#endif
#ifndef PORT_CFG_DATA_SUBDIR
#define PORT_CFG_DATA_SUBDIR "Game_Data"
#endif
#ifndef PORT_CFG_PROBE_FILE
#define PORT_CFG_PROBE_FILE "data.unity3d"
#endif
#ifndef PORT_CFG_DEFAULT_FOLDER
#define PORT_CFG_DEFAULT_FOLDER "~/Games/UnityGame"
#endif
#ifndef PORT_CFG_SAVE_SUBDIR
#define PORT_CFG_SAVE_SUBDIR "SaveData"
#endif
#ifndef PORT_CFG_GLOBAL_SAVE_FILES
#define PORT_CFG_GLOBAL_SAVE_FILES "system.dat"
#endif
#ifndef PORT_CFG_SLOT_SAVE_PREFIX
#define PORT_CFG_SLOT_SAVE_PREFIX ""
#endif
#ifndef PORT_CFG_CANONICAL_SLOT_PREFIX
#define PORT_CFG_CANONICAL_SLOT_PREFIX ""
#endif
#ifndef PORT_CFG_HOME_ENV
#define PORT_CFG_HOME_ENV "UNITY_PORT_HOME"
#endif
#ifndef PORT_CFG_FONT_BUNDLE_REL
#define PORT_CFG_FONT_BUNDLE_REL ""
#endif
#ifndef PORT_CFG_MOUNT_EXTRA_FILES
#define PORT_CFG_MOUNT_EXTRA_FILES ""
#endif
#ifndef PORT_CFG_TITLE_BGM
#define PORT_CFG_TITLE_BGM ""
#endif

// UnityPlayer.dylib exports it with C++ linkage: PlayerMain(int, char const**).
int PlayerMain(int argc, const char *argv[]) __asm__("__Z10PlayerMainiPPKc");

static NSString *const kSupportSubdir = @PORT_CFG_SUPPORT_DIR;
static NSString *const kDataDir = @PORT_CFG_DATA_SUBDIR;
static NSString *const kProbe = @PORT_CFG_PROBE_FILE;
static NSString *const kDefaultFolder = @PORT_CFG_DEFAULT_FOLDER;
static NSString *const kSaveSubdir = @PORT_CFG_SAVE_SUBDIR;
static NSString *const kGlobalSaveSpec = @PORT_CFG_GLOBAL_SAVE_FILES;
static NSString *const kSlotSavePrefix = @PORT_CFG_SLOT_SAVE_PREFIX;
static NSString *const kCanonicalSlotPrefix = @PORT_CFG_CANONICAL_SLOT_PREFIX;
static NSString *const kFontBundleRel = @PORT_CFG_FONT_BUNDLE_REL;
static NSString *const kMountExtraSpec = @PORT_CFG_MOUNT_EXTRA_FILES;
static NSString *const kTitleBgmName = @PORT_CFG_TITLE_BGM;
static NSString *const kFolderKey = @"GameFolder";
static NSString *const kLimitKey = @"LimitFrameRate";

static NSArray<NSString *> *SplitSpaceTokens(NSString *spec) {
    if (!spec.length) return @[];
    NSMutableArray<NSString *> *out = [NSMutableArray array];
    for (NSString *part in [spec componentsSeparatedByCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet]) {
        if (part.length > 0) [out addObject:part];
    }
    return out;
}

static NSArray<NSString *> *GlobalSaveFileList(void) {
    static NSArray<NSString *> *cached;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        cached = SplitSpaceTokens(kGlobalSaveSpec);
    });
    return cached;
}

static NSSet<NSString *> *MountExtraFileSet(void) {
    static NSSet<NSString *> *cached;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        cached = [NSSet setWithArray:SplitSpaceTokens(kMountExtraSpec)];
    });
    return cached;
}

static NSString *AppName(void) {
    return [NSBundle.mainBundle objectForInfoDictionaryKey:@"CFBundleDisplayName"]
        ?: [NSBundle.mainBundle objectForInfoDictionaryKey:@"CFBundleName"]
        ?: kSupportSubdir;
}

static BOOL IsBackgroundOrBatchLaunch(void) {
    const char *qa = getenv("UNITY_PORT_QA_MODE");
    if (qa && *qa && strcmp(qa, "0") != 0) return YES;
    id lsui = [NSBundle.mainBundle objectForInfoDictionaryKey:@"LSUIElement"];
    if ([lsui respondsToSelector:@selector(boolValue)] && [lsui boolValue]) return YES;
    for (NSString *arg in NSProcessInfo.processInfo.arguments) {
        if ([arg isEqualToString:@"-batchmode"] || [arg isEqualToString:@"-nographics"]) return YES;
    }
    return NO;
}

static NSString *SupportDir(void) {
    const char *home = getenv(PORT_CFG_HOME_ENV);
    if (!home || !*home) home = getenv("UNITY_PORT_HOME");
    if (home && *home) return @(home).stringByStandardizingPath;
    return [[NSSearchPathForDirectoriesInDomains(NSApplicationSupportDirectory, NSUserDomainMask, YES) firstObject]
            stringByAppendingPathComponent:kSupportSubdir];
}

static void *ResolvePortSymbol(const char *sym) {
    static void *sPortLib = NULL;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        NSString *fw = [NSBundle.mainBundle.privateFrameworksPath stringByAppendingPathComponent:@"libunitymac.dylib"];
        if (fw.length) sPortLib = dlopen(fw.fileSystemRepresentation, RTLD_LAZY | RTLD_GLOBAL);
    });
    void *p = dlsym(RTLD_DEFAULT, sym);
    if (!p && sPortLib) p = dlsym(sPortLib, sym);
    return p;
}

static void CallLibVoid(const char *sym) {
    void (*fn)(void) = (void (*)(void))ResolvePortSymbol(sym);
    if (fn) fn();
}

static void NotifySavesImported(int32_t flags) {
    void (*fn)(int32_t) = (void (*)(int32_t))ResolvePortSymbol("umac_notify_saves_imported");
    if (fn) fn(flags);
}

static int32_t RunProfileSaveNormalizer(NSString *canonName, NSString *dstPath) {
    int32_t (*fn)(const char *, const char *) =
        (int32_t (*)(const char *, const char *))ResolvePortSymbol("umac_profile_normalize_imported_save");
    if (!fn || !canonName.length || !dstPath.length) return 0;
    return fn(canonName.UTF8String, dstPath.fileSystemRepresentation);
}

static BOOL IsUnityTextInputFocused(void) {
    int32_t (*fn)(void) = (int32_t (*)(void))ResolvePortSymbol("umac_is_text_input_focused");
    return fn ? (fn() != 0) : NO;
}

static void QueueUnityTextEditAction(int32_t action) {
    void (*fn)(int32_t) = (void (*)(int32_t))ResolvePortSymbol("umac_queue_text_edit_action");
    if (fn) fn(action);
}

static void InstallChineseMenu(void);

static void EnsureAppForModal(void) {
    if (!NSApp) {
        Class appClass = NSClassFromString(@"PlayerApplication") ?: NSApplication.class;
        [appClass sharedApplication];
    }
    if (!IsBackgroundOrBatchLaunch()) {
        [NSApp setActivationPolicy:NSApplicationActivationPolicyRegular];
        InstallChineseMenu();
        [NSApp activateIgnoringOtherApps:YES];
    }
}

static NSString *ShellSingleQuote(NSString *s) {
    return [NSString stringWithFormat:@"'%@'", [s stringByReplacingOccurrencesOfString:@"'" withString:@"'\\''"]];
}

static NSString *PermissionFixCommand(NSString *dir) {
    NSString *q = ShellSingleQuote(dir);
    return [NSString stringWithFormat:@"sudo chown -R $(id -un):staff %@ && chmod -R u+rwX %@", q, q];
}

static BOOL IsGlobalSaveFileName(NSString *name, NSString **outCanonical, NSUInteger *outIndex) {
    NSString *low = name.lowercaseString;
    NSArray<NSString *> *globals = GlobalSaveFileList();
    for (NSUInteger i = 0; i < globals.count; i++) {
        if ([low isEqualToString:globals[i].lowercaseString]) {
            if (outCanonical) *outCanonical = globals[i];
            if (outIndex) *outIndex = i;
            return YES;
        }
    }
    return NO;
}

static BOOL IsKnownSaveFileName(NSString *name) {
    if ([IsGlobalSaveFileName(name, NULL, NULL) ? @YES : @NO boolValue]) return YES;
    NSString *low = name.lowercaseString;
    if (kSlotSavePrefix.length > 0) {
        return [low hasPrefix:kSlotSavePrefix.lowercaseString] && [low hasSuffix:@".dat"];
    }
    return [low hasSuffix:@".dat"] || [low hasSuffix:@".sav"];
}

static NSString *CanonicalSaveFileName(NSString *name) {
    NSString *canonGlobal = nil;
    if (IsGlobalSaveFileName(name, &canonGlobal, NULL) && canonGlobal.length > 0) {
        return canonGlobal;
    }
    NSString *low = name.lowercaseString;
    NSString *pfxLow = kSlotSavePrefix.lowercaseString;
    if (pfxLow.length > 0 && [low hasPrefix:pfxLow] && [low hasSuffix:@".dat"]) {
        NSString *suffix = [low substringFromIndex:pfxLow.length];
        NSString *canonPfx = kCanonicalSlotPrefix.length > 0 ? kCanonicalSlotPrefix : kSlotSavePrefix;
        return [canonPfx stringByAppendingString:suffix];
    }
    return name;
}

static BOOL IsQuickSaveSlot999(NSString *canonName) {
    NSString *low = canonName.lowercaseString;
    NSString *pfxLow = kSlotSavePrefix.lowercaseString;
    if (pfxLow.length > 0) {
        return [low isEqualToString:[NSString stringWithFormat:@"%@999.dat", pfxLow]];
    }
    return [low hasSuffix:@"999.dat"] || [low hasSuffix:@"999.sav"];
}

static NSString *ExpectedSavePatternDescription(void) {
    NSMutableArray<NSString *> *parts = [NSMutableArray arrayWithArray:GlobalSaveFileList()];
    if (kCanonicalSlotPrefix.length > 0) {
        [parts addObject:[NSString stringWithFormat:@"%@*.dat", kCanonicalSlotPrefix]];
    } else if (kSlotSavePrefix.length > 0) {
        [parts addObject:[NSString stringWithFormat:@"%@*.dat", kSlotSavePrefix]];
    } else {
        [parts addObject:@"*.dat / *.sav"];
    }
    return [parts componentsJoinedByString:@"、"];
}

static BOOL IsGameFolder(NSString *dir) {
    if (!dir.length) return NO;
    NSString *probe = [[dir stringByAppendingPathComponent:kDataDir] stringByAppendingPathComponent:kProbe];
    return access(probe.fileSystemRepresentation, R_OK) == 0;
}

static void Fail(NSString *message) {
    fprintf(stderr, "[UnityMac] FATAL: %s\n", message.UTF8String);
    if (IsBackgroundOrBatchLaunch()) {
        exit(1);
    }
    EnsureAppForModal();
    NSAlert *a = [NSAlert new];
    a.alertStyle = NSAlertStyleCritical;
    a.messageText = @"无法启动";
    a.informativeText = message;
    [a addButtonWithTitle:@"退出"];
    [a runModal];
    exit(1);
}

static NSArray<NSString *> *ScanInaccessibleSaveFiles(NSString *dir, BOOL includeAnyDat, BOOL requireWritable, BOOL *outDirUnreadable) {
    if (outDirUnreadable) *outDirUnreadable = NO;
    if (access(dir.fileSystemRepresentation, R_OK | X_OK) != 0) {
        if (outDirUnreadable) *outDirUnreadable = YES;
        return @[];
    }
    NSError *err = nil;
    NSArray<NSString *> *entries = [NSFileManager.defaultManager contentsOfDirectoryAtPath:dir error:&err];
    if (!entries) {
        if (outDirUnreadable) *outDirUnreadable = YES;
        return @[];
    }
    int mode = requireWritable ? (R_OK | W_OK) : R_OK;
    NSMutableArray<NSString *> *bad = [NSMutableArray array];
    for (NSString *name in [entries sortedArrayUsingSelector:@selector(localizedStandardCompare:)]) {
        if ([name hasPrefix:@"."]) continue;
        NSString *ext = name.pathExtension.lowercaseString;
        BOOL interesting = IsKnownSaveFileName(name) ||
                           (includeAnyDat && ([ext isEqualToString:@"dat"] || [ext isEqualToString:@"sav"]));
        if (!interesting) continue;
        NSString *full = [dir stringByAppendingPathComponent:name];
        struct stat st;
        if (stat(full.fileSystemRepresentation, &st) == 0 && S_ISDIR(st.st_mode)) continue;
        if (access(full.fileSystemRepresentation, mode) != 0) [bad addObject:name];
    }
    return bad;
}

static NSString *FormatFileList(NSArray<NSString *> *names) {
    const NSUInteger kMaxShow = 12;
    if (names.count <= kMaxShow) return [names componentsJoinedByString:@"、"];
    NSArray *head = [names subarrayWithRange:NSMakeRange(0, kMaxShow)];
    return [NSString stringWithFormat:@"%@ 等共 %lu 个文件",
            [head componentsJoinedByString:@"、"], (unsigned long)names.count];
}

static void CheckSaveDataPermissions(NSString *support) {
    NSString *saveDir = [support stringByAppendingPathComponent:kSaveSubdir];
    BOOL dirUnreadable = NO;
    NSArray<NSString *> *bad = ScanInaccessibleSaveFiles(saveDir, YES, YES, &dirUnreadable);
    BOOL dirWritable = !dirUnreadable && (access(saveDir.fileSystemRepresentation, W_OK) == 0);
    if (!dirUnreadable && dirWritable && bad.count == 0) return;

    NSString *cmd = PermissionFixCommand(saveDir);
    NSMutableString *msg = [NSMutableString string];
    if (dirUnreadable || !dirWritable) {
        [msg appendFormat:@"存档目录不可读或不可写：\n%@\n\n", saveDir];
    }
    if (bad.count > 0) {
        [msg appendFormat:@"检测到以下存档文件缺少读写权限（例如 000/444 或属主异常），直接启动会导致游戏崩溃或存读档异常：\n%@\n\n",
         FormatFileList(bad)];
    }
    [msg appendFormat:@"请在“终端”中执行以下命令修复权限后重新打开游戏：\n\n%@", cmd];

    fprintf(stderr, "[UnityMac] save permission error: %s\n", msg.UTF8String);
    if (IsBackgroundOrBatchLaunch()) {
        exit(1);
    }

    EnsureAppForModal();
    NSAlert *a = [NSAlert new];
    a.alertStyle = NSAlertStyleCritical;
    a.messageText = @"存档文件权限异常，无法安全启动";
    a.informativeText = msg;
    [a addButtonWithTitle:@"复制修复命令并退出"];
    [a addButtonWithTitle:@"在访达中打开存档文件夹"];
    [a addButtonWithTitle:@"退出"];
    NSModalResponse resp = [a runModal];
    if (resp == NSAlertFirstButtonReturn) {
        [NSPasteboard.generalPasteboard clearContents];
        [NSPasteboard.generalPasteboard setString:cmd forType:NSPasteboardTypeString];
    } else if (resp == NSAlertSecondButtonReturn) {
        [NSWorkspace.sharedWorkspace openURL:[NSURL fileURLWithPath:saveDir]];
    }
    exit(1);
}

static BOOL CreateSaveBackupZip(NSString *support, NSString *tag, NSString **outZipPath, NSString **outErr) {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *saveDir = [support stringByAppendingPathComponent:kSaveSubdir];
    NSString *backupDir = [support stringByAppendingPathComponent:@"Backups"];
    NSError *err = nil;
    if (![fm createDirectoryAtPath:backupDir withIntermediateDirectories:YES attributes:nil error:&err]) {
        if (outErr) *outErr = err.localizedDescription ?: @"无法创建 Backups 目录";
        return NO;
    }
    NSDateFormatter *df = [NSDateFormatter new];
    df.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
    df.dateFormat = @"yyyyMMdd-HHmmss";
    NSString *ts = [df stringFromDate:NSDate.date];
    NSString *zipPath = [backupDir stringByAppendingPathComponent:[NSString stringWithFormat:@"SaveData-%@-%@.zip", tag, ts]];
    for (int seq = 1; [fm fileExistsAtPath:zipPath] && seq < 100; seq++) {
        zipPath = [backupDir stringByAppendingPathComponent:[NSString stringWithFormat:@"SaveData-%@-%@-%d.zip", tag, ts, seq]];
    }

    NSTask *task = [NSTask new];
    task.executableURL = [NSURL fileURLWithPath:@"/usr/bin/ditto"];
    task.arguments = @[ @"-c", @"-k", @"--keepParent", saveDir, zipPath ];
    NSPipe *errPipe = [NSPipe pipe];
    task.standardError = errPipe;
    task.standardOutput = NSFileHandle.fileHandleWithNullDevice;
    if (![task launchAndReturnError:&err]) {
        if (outErr) *outErr = err.localizedDescription ?: @"无法启动 ditto";
        return NO;
    }
    NSData *errData = [errPipe.fileHandleForReading readDataToEndOfFile];
    [task waitUntilExit];
    NSString *errText = [[NSString alloc] initWithData:errData encoding:NSUTF8StringEncoding];
    NSDictionary *zipAttr = [fm attributesOfItemAtPath:zipPath error:nil];
    unsigned long long zipSize = [zipAttr[NSFileSize] unsignedLongLongValue];
    if (task.terminationStatus != 0 || zipSize == 0) {
        [fm removeItemAtPath:zipPath error:nil];
        if (outErr) {
            NSString *trimmed = [errText stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
            *outErr = trimmed.length
                ? [NSString stringWithFormat:@"ditto 退出码 %d：%@", task.terminationStatus, trimmed]
                : [NSString stringWithFormat:@"ditto 打包失败（退出码 %d）", task.terminationStatus];
        }
        return NO;
    }
    if (outZipPath) *outZipPath = zipPath;
    return YES;
}

static NSString *ComputeSaveDataManifest(NSString *saveDir, NSDate **outLatestSave) {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSArray<NSString *> *names = [[fm contentsOfDirectoryAtPath:saveDir error:nil]
                                  sortedArrayUsingSelector:@selector(compare:)];
    if (!names.count) return @"";
    NSMutableString *manifest = [NSMutableString string];
    NSDate *latestSave = nil;
    for (NSString *name in names) {
        if ([name hasPrefix:@"."]) continue;
        NSString *ext = name.pathExtension.lowercaseString;
        if (!IsKnownSaveFileName(name) && ![ext isEqualToString:@"dat"] && ![ext isEqualToString:@"sav"]) continue;
        NSString *full = [saveDir stringByAppendingPathComponent:name];
        struct stat st;
        if (stat(full.fileSystemRepresentation, &st) != 0 || S_ISDIR(st.st_mode)) continue;
        [manifest appendFormat:@"%@|%lld|%ld|%ld\n",
         name, (long long)st.st_size, (long)st.st_mtimespec.tv_sec, (long)st.st_mtimespec.tv_nsec];
        NSDate *m = [NSDate dateWithTimeIntervalSince1970:(double)st.st_mtimespec.tv_sec + (double)st.st_mtimespec.tv_nsec * 1e-9];
        if (!latestSave || [m compare:latestSave] == NSOrderedDescending) latestSave = m;
    }
    if (outLatestSave) *outLatestSave = latestSave;
    return manifest;
}

static void PruneOldLaunchBackups(NSString *backupDir, NSUInteger keepMax) {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSMutableArray<NSString *> *launchZips = [NSMutableArray array];
    for (NSString *name in [fm contentsOfDirectoryAtPath:backupDir error:nil]) {
        if ([name hasPrefix:@"SaveData-launch-"] && [name hasSuffix:@".zip"]) {
            [launchZips addObject:name];
        }
    }
    if (launchZips.count <= keepMax) return;
    NSArray<NSString *> *sorted = [launchZips sortedArrayUsingSelector:@selector(compare:)];
    NSUInteger toRemove = sorted.count - keepMax;
    for (NSUInteger i = 0; i < toRemove; i++) {
        [fm removeItemAtPath:[backupDir stringByAppendingPathComponent:sorted[i]] error:nil];
    }
}

static void AutoLaunchBackupIfChanged(NSString *support) {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *saveDir = [support stringByAppendingPathComponent:kSaveSubdir];
    NSString *backupDir = [support stringByAppendingPathComponent:@"Backups"];
    NSDate *latestSave = nil;
    NSString *manifest = ComputeSaveDataManifest(saveDir, &latestSave);
    if (!manifest.length || !latestSave) return;

    NSString *manifestPath = [backupDir stringByAppendingPathComponent:@".launch_manifest"];
    NSString *prevManifest = [NSString stringWithContentsOfFile:manifestPath encoding:NSUTF8StringEncoding error:nil];
    if (prevManifest != nil) {
        if ([prevManifest isEqualToString:manifest]) return;
    } else {
        NSDate *latestBackup = nil;
        for (NSString *name in [fm contentsOfDirectoryAtPath:backupDir error:nil]) {
            if (![name hasPrefix:@"SaveData-"] || ![name hasSuffix:@".zip"]) continue;
            NSDictionary *attr = [fm attributesOfItemAtPath:[backupDir stringByAppendingPathComponent:name] error:nil];
            NSDate *m = attr[NSFileModificationDate];
            if (m && (!latestBackup || [m compare:latestBackup] == NSOrderedDescending)) latestBackup = m;
        }
        if (latestBackup && [latestBackup timeIntervalSinceDate:latestSave] >= -1.0) {
            [manifest writeToFile:manifestPath atomically:YES encoding:NSUTF8StringEncoding error:nil];
            return;
        }
    }

    NSString *zipPath = nil, *errMsg = nil;
    if (CreateSaveBackupZip(support, @"launch", &zipPath, &errMsg)) {
        [manifest writeToFile:manifestPath atomically:YES encoding:NSUTF8StringEncoding error:nil];
        PruneOldLaunchBackups(backupDir, 20);
        fprintf(stderr, "[UnityMac] auto-backup saved: %s\n", zipPath.UTF8String);
    } else {
        fprintf(stderr, "[UnityMac] auto-backup skipped: %s\n", (errMsg ?: @"unknown").UTF8String);
    }
}

static BOOL AtomicCopyFile(NSString *src, NSString *dst, NSString **outErr) {
    int inFd = open(src.fileSystemRepresentation, O_RDONLY);
    if (inFd < 0) {
        if (outErr) *outErr = [NSString stringWithFormat:@"读取失败：%s", strerror(errno)];
        return NO;
    }
    static uint32_t gTmpSeq = 0;
    NSString *tmp = [dst.stringByDeletingLastPathComponent stringByAppendingPathComponent:
                     [NSString stringWithFormat:@".%@.tmp.%d.%u", dst.lastPathComponent, (int)getpid(), ++gTmpSeq]];
    int outFd = open(tmp.fileSystemRepresentation, O_WRONLY | O_CREAT | O_TRUNC, 0644);
    if (outFd < 0) {
        int e = errno;
        close(inFd);
        if (outErr) *outErr = [NSString stringWithFormat:@"创建临时文件失败：%s", strerror(e)];
        return NO;
    }
    uint8_t buf[65536];
    BOOL ok = YES;
    int savedErrno = 0;
    for (;;) {
        ssize_t n = read(inFd, buf, sizeof buf);
        if (n < 0) {
            if (errno == EINTR) continue;
            ok = NO; savedErrno = errno; break;
        }
        if (n == 0) break;
        ssize_t off = 0;
        while (off < n) {
            ssize_t w = write(outFd, buf + off, (size_t)(n - off));
            if (w < 0) {
                if (errno == EINTR) continue;
                ok = NO; savedErrno = errno; break;
            }
            off += w;
        }
        if (!ok) break;
    }
    if (ok && fsync(outFd) != 0) { ok = NO; savedErrno = errno; }
    if (close(outFd) != 0 && ok) { ok = NO; savedErrno = errno; }
    close(inFd);
    if (!ok) {
        unlink(tmp.fileSystemRepresentation);
        if (outErr) *outErr = [NSString stringWithFormat:@"写入失败：%s", strerror(savedErrno)];
        return NO;
    }
    if (rename(tmp.fileSystemRepresentation, dst.fileSystemRepresentation) != 0) {
        savedErrno = errno;
        unlink(tmp.fileSystemRepresentation);
        if (outErr) *outErr = [NSString stringWithFormat:@"原子替换失败：%s", strerror(savedErrno)];
        return NO;
    }
    NSString *dstDir = dst.stringByDeletingLastPathComponent;
    if (dstDir.length) {
        int dfd = open(dstDir.fileSystemRepresentation, O_RDONLY | O_DIRECTORY);
        if (dfd >= 0) {
            (void)fsync(dfd);
            close(dfd);
        }
    }
    return YES;
}

static NSString *ResolveGameFolder(void) {
    const char *envDir = getenv("UNITY_PORT_GAME_DIR");
    if (envDir && *envDir) {
        NSString *ed = @(envDir).stringByStandardizingPath;
        if (IsGameFolder(ed)) return ed;
    }
    NSUserDefaults *d = NSUserDefaults.standardUserDefaults;
    NSString *dir = [d stringForKey:kFolderKey] ?: kDefaultFolder.stringByExpandingTildeInPath;
    if (IsGameFolder(dir)) {
        if (!IsBackgroundOrBatchLaunch()) [d setObject:dir forKey:kFolderKey];
        return dir;
    }
    if (IsBackgroundOrBatchLaunch()) {
        Fail([NSString stringWithFormat:@"未找到游戏数据目录：%@/%@", dir, kDataDir]);
    }

    EnsureAppForModal();
    for (;;) {
        NSOpenPanel *p = NSOpenPanel.openPanel;
        p.canChooseDirectories = YES; p.canChooseFiles = NO; p.allowsMultipleSelection = NO;
        p.prompt = @"选择";
        p.message = [NSString stringWithFormat:@"请选择《%@》的游戏文件夹（里面有 %@ 文件夹）。游戏文件只读挂载，不会被修改。", AppName(), kDataDir];
        if ([p runModal] != NSModalResponseOK || !p.URL) exit(0);
        NSString *picked = p.URL.path;
        if (!IsGameFolder(picked) && IsGameFolder(picked.stringByDeletingLastPathComponent))
            picked = picked.stringByDeletingLastPathComponent;
        if (IsGameFolder(picked)) { [d setObject:picked forKey:kFolderKey]; return picked; }
        NSAlert *a = [NSAlert new];
        a.messageText = @"不是游戏文件夹";
        a.informativeText = [NSString stringWithFormat:@"所选文件夹里没有 %@/%@。", kDataDir, kProbe];
        [a addButtonWithTitle:@"重新选择"]; [a runModal];
    }
}

static BOOL IsBundledPlayerDataName(NSString *name) {
    if ([name isEqualToString:@"data.unity3d"] ||
        [name isEqualToString:@"boot.config"] ||
        [name isEqualToString:@"app.info"] ||
        [name isEqualToString:@"ScriptingAssemblies.json"] ||
        [name isEqualToString:@"RuntimeInitializeOnLoads.json"]) {
        return YES;
    }
    if ([name hasPrefix:@"globalgamemanagers"] ||
        [name hasPrefix:@"sharedassets"] ||
        [name hasPrefix:@"resources.assets"] ||
        [name hasPrefix:@"level"]) {
        return YES;
    }
    return NO;
}

static BOOL IsAllowedMountEntry(NSString *name, NSString *fullPath, BOOL *outIsDir) {
    if (outIsDir) *outIsDir = NO;
    if ([name hasPrefix:@"."]) return NO;
    struct stat st;
    if (stat(fullPath.fileSystemRepresentation, &st) != 0) return NO;
    if (S_ISDIR(st.st_mode)) {
        if ([name isEqualToString:@"StreamingAssets"]) {
            if (outIsDir) *outIsDir = YES;
            return YES;
        }
        return NO;
    }
    if (IsBundledPlayerDataName(name)) return NO;
    if (kFontBundleRel.length > 0 && [name isEqualToString:kFontBundleRel]) return YES;
    if ([MountExtraFileSet() containsObject:name]) return YES;
    NSString *ext = name.pathExtension.lowercaseString;
    return [ext isEqualToString:@"dat"] ||
           [ext isEqualToString:@"bundle"] ||
           [ext isEqualToString:@"ab"] ||
           [ext isEqualToString:@"assetbundle"] ||
           [ext isEqualToString:@"pak"] ||
           [ext isEqualToString:@"arc"] ||
           [ext isEqualToString:@"pck"];
}

// Narrowed Mount/: only runtime data archives/bundles are symlinked, excluding Windows Managed/, Plugins/,
// Resources/, data.unity3d, and backup folders. When PORT_CFG_FONT_BUNDLE_REL is configured and bundled under
// Contents/Resources/Data/<FONT_BUNDLE_REL>, Mount/<FONT_BUNDLE_REL> points to the Metal-patched copy.
static NSString *BuildMount(NSString *support, NSString *gameFolder) {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *mount = [support stringByAppendingPathComponent:@"Mount"];
    NSString *src = [gameFolder stringByAppendingPathComponent:kDataDir];
    NSError *err = nil;
    if (![fm createDirectoryAtPath:mount withIntermediateDirectories:YES attributes:nil error:&err])
        Fail([NSString stringWithFormat:@"无法创建挂载目录：%@", err.localizedDescription]);
    NSArray<NSString *> *entries = [fm contentsOfDirectoryAtPath:src error:&err];
    if (!entries) Fail([NSString stringWithFormat:@"无法读取游戏文件夹：%@", err.localizedDescription]);

    NSString *bundledFont = nil;
    BOOL hasBundledFont = NO;
    if (kFontBundleRel.length > 0 && NSBundle.mainBundle.resourcePath.length > 0) {
        bundledFont = [[NSBundle.mainBundle.resourcePath stringByAppendingPathComponent:@"Data"]
                       stringByAppendingPathComponent:kFontBundleRel];
        hasBundledFont = access(bundledFont.fileSystemRepresentation, R_OK) == 0;
    }

    NSMutableDictionary<NSString *, NSString *> *wanted = [NSMutableDictionary dictionary];
    NSMutableArray<NSString *> *unreadableData = [NSMutableArray array];
    for (NSString *name in [entries sortedArrayUsingSelector:@selector(localizedStandardCompare:)]) {
        NSString *full = [src stringByAppendingPathComponent:name];
        BOOL isDir = NO;
        if (!IsAllowedMountEntry(name, full, &isDir)) continue;
        BOOL useBundledFont = (kFontBundleRel.length > 0 && [name isEqualToString:kFontBundleRel] && hasBundledFont);
        wanted[name] = useBundledFont ? bundledFont : full;
        int mode = isDir ? (R_OK | X_OK) : R_OK;
        if (access(wanted[name].fileSystemRepresentation, mode) != 0) {
            [unreadableData addObject:name];
        }
    }
    if (hasBundledFont && !wanted[kFontBundleRel]) wanted[kFontBundleRel] = bundledFont;

    if (unreadableData.count > 0) {
        NSString *cmd = PermissionFixCommand(src);
        fprintf(stderr, "[UnityMac] unreadable game data files: %s\n", FormatFileList(unreadableData).UTF8String);
        if (IsBackgroundOrBatchLaunch()) {
            exit(1);
        }
        EnsureAppForModal();
        NSAlert *a = [NSAlert new];
        a.alertStyle = NSAlertStyleCritical;
        a.messageText = @"游戏资源文件缺少读取权限，无法安全启动";
        a.informativeText = [NSString stringWithFormat:
                             @"检测到以下资源封包不可读（如 000/600 权限异常），继续启动会导致画面缺失或无声：\n%@\n\n请在“终端”执行以下命令修复权限后重新打开游戏：\n\n%@",
                             FormatFileList(unreadableData), cmd];
        [a addButtonWithTitle:@"复制修复命令并退出"];
        [a addButtonWithTitle:@"在访达中打开游戏数据目录"];
        [a addButtonWithTitle:@"退出"];
        NSModalResponse resp = [a runModal];
        if (resp == NSAlertFirstButtonReturn) {
            [NSPasteboard.generalPasteboard clearContents];
            [NSPasteboard.generalPasteboard setString:cmd forType:NSPasteboardTypeString];
        } else if (resp == NSAlertSecondButtonReturn) {
            [NSWorkspace.sharedWorkspace openURL:[NSURL fileURLWithPath:src]];
        }
        exit(1);
    }

    for (NSString *name in [fm contentsOfDirectoryAtPath:mount error:nil]) {
        NSString *path = [mount stringByAppendingPathComponent:name];
        NSDictionary *attr = [fm attributesOfItemAtPath:path error:nil];
        if (![attr.fileType isEqualToString:NSFileTypeSymbolicLink]) continue;
        NSString *target = [fm destinationOfSymbolicLinkAtPath:path error:nil];
        NSString *expect = wanted[name];
        if (!expect || ![target isEqualToString:expect]) [fm removeItemAtPath:path error:nil];
    }
    for (NSString *name in wanted) {
        NSString *link = [mount stringByAppendingPathComponent:name];
        if ([fm attributesOfItemAtPath:link error:nil]) continue;
        if (![fm createSymbolicLinkAtPath:link withDestinationPath:wanted[name] error:&err])
            Fail([NSString stringWithFormat:@"无法挂载 %@：%@", name, err.localizedDescription]);
    }
    return mount;
}

static NSMenuItem *Item(NSString *title, SEL action, NSString *key, NSEventModifierFlags mods) {
    NSMenuItem *i = [[NSMenuItem alloc] initWithTitle:title action:action keyEquivalent:key ?: @""];
    if (key.length) i.keyEquivalentModifierMask = mods;
    return i;
}

static NSMenuItem *TopMenu(NSString *title, NSArray<NSMenuItem *> *items) {
    NSMenuItem *top = [[NSMenuItem alloc] initWithTitle:title action:nil keyEquivalent:@""];
    NSMenu *m = [[NSMenu alloc] initWithTitle:title];
    for (NSMenuItem *i in items) [m addItem:i];
    top.submenu = m;
    return top;
}

@interface UnityPortMenu : NSObject <NSMenuItemValidation, NSMenuDelegate>
@end

@implementation UnityPortMenu
- (void)toggleFrameLimit:(id)sender {
    (void)sender;
    NSUserDefaults *d = NSUserDefaults.standardUserDefaults;
    [d setBool:![d boolForKey:kLimitKey] forKey:kLimitKey];
}

- (void)forwardOrQueueEditAction:(SEL)nativeSel code:(int32_t)code sender:(id)sender {
    NSResponder *fr = NSApp.keyWindow.firstResponder;
    if (fr && [fr respondsToSelector:nativeSel]) {
        [NSApp sendAction:nativeSel to:nil from:sender];
        return;
    }
    if (IsUnityTextInputFocused()) {
        QueueUnityTextEditAction(code);
    }
}

- (void)editCut:(id)sender       { [self forwardOrQueueEditAction:@selector(cut:) code:1 sender:sender]; }
- (void)editCopy:(id)sender      { [self forwardOrQueueEditAction:@selector(copy:) code:2 sender:sender]; }
- (void)editPaste:(id)sender     { [self forwardOrQueueEditAction:@selector(paste:) code:3 sender:sender]; }
- (void)editSelectAll:(id)sender { [self forwardOrQueueEditAction:@selector(selectAll:) code:4 sender:sender]; }

- (void)openSaveFolder:(id)sender {
    (void)sender;
    NSString *dir = [SupportDir() stringByAppendingPathComponent:kSaveSubdir];
    [NSFileManager.defaultManager createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
    [NSWorkspace.sharedWorkspace openURL:[NSURL fileURLWithPath:dir]];
}

- (void)openBackupFolder:(id)sender {
    (void)sender;
    NSString *dir = [SupportDir() stringByAppendingPathComponent:@"Backups"];
    [NSFileManager.defaultManager createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
    [NSWorkspace.sharedWorkspace openURL:[NSURL fileURLWithPath:dir]];
}

- (void)backupSavesNow:(id)sender {
    (void)sender;
    CallLibVoid("umac_prepare_for_modal_panel");
    NSString *support = SupportDir();
    NSString *saveDir = [support stringByAppendingPathComponent:kSaveSubdir];
    BOOL dirUnreadable = NO;
    NSArray<NSString *> *bad = ScanInaccessibleSaveFiles(saveDir, YES, NO, &dirUnreadable);
    if (dirUnreadable || bad.count > 0) {
        NSString *cmd = PermissionFixCommand(saveDir);
        NSAlert *a = [NSAlert new];
        a.alertStyle = NSAlertStyleWarning;
        a.messageText = @"无法备份：存在不可读的存档文件";
        a.informativeText = [NSString stringWithFormat:@"以下文件缺少读取权限：%@\n\n请先在“终端”执行以下命令修复权限：\n\n%@",
                             bad.count ? FormatFileList(bad) : saveDir, cmd];
        [a addButtonWithTitle:@"复制修复命令"];
        [a addButtonWithTitle:@"关闭"];
        if ([a runModal] == NSAlertFirstButtonReturn) {
            [NSPasteboard.generalPasteboard clearContents];
            [NSPasteboard.generalPasteboard setString:cmd forType:NSPasteboardTypeString];
        }
        CallLibVoid("umac_finish_modal_panel");
        return;
    }
    NSString *zipPath = nil, *errMsg = nil;
    if (!CreateSaveBackupZip(support, @"manual", &zipPath, &errMsg)) {
        NSAlert *a = [NSAlert new];
        a.alertStyle = NSAlertStyleWarning;
        a.messageText = @"存档备份失败";
        a.informativeText = errMsg ?: @"未知错误";
        [a addButtonWithTitle:@"确定"];
        [a runModal];
        CallLibVoid("umac_finish_modal_panel");
        return;
    }
    NSAlert *a = [NSAlert new];
    a.alertStyle = NSAlertStyleInformational;
    a.messageText = @"存档备份完成";
    a.informativeText = [NSString stringWithFormat:@"已将全部存档打包备份至：\n%@", zipPath];
    [a addButtonWithTitle:@"好"];
    [a addButtonWithTitle:@"在访达中显示"];
    if ([a runModal] == NSAlertSecondButtonReturn) {
        [NSWorkspace.sharedWorkspace activateFileViewerSelectingURLs:@[ [NSURL fileURLWithPath:zipPath] ]];
    }
    CallLibVoid("umac_finish_modal_panel");
}

- (void)importWindowsSaves:(id)sender {
    (void)sender;
    CallLibVoid("umac_prepare_for_modal_panel");
    NSOpenPanel *panel = NSOpenPanel.openPanel;
    panel.canChooseDirectories = YES;
    panel.canChooseFiles = NO;
    panel.allowsMultipleSelection = NO;
    panel.prompt = @"导入";
    panel.message = [NSString stringWithFormat:@"请选择 Windows 版的 %@ 存档文件夹（或包含 %@ 的游戏目录）。导入前会自动备份当前存档到 Backups/。",
                     kSaveSubdir, kSaveSubdir];
    if ([panel runModal] != NSModalResponseOK || !panel.URL) {
        CallLibVoid("umac_finish_modal_panel");
        return;
    }

    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *srcDir = panel.URL.path;
    NSString *subSave = [srcDir stringByAppendingPathComponent:kSaveSubdir];
    BOOL subIsDir = NO;
    if ([fm fileExistsAtPath:subSave isDirectory:&subIsDir] && subIsDir) {
        BOOL hasDirect = NO;
        for (NSString *n in [fm contentsOfDirectoryAtPath:srcDir error:nil]) {
            if (IsKnownSaveFileName(n)) { hasDirect = YES; break; }
        }
        if (!hasDirect) srcDir = subSave;
    }

    if (access(srcDir.fileSystemRepresentation, R_OK | X_OK) != 0) {
        NSString *cmd = PermissionFixCommand(srcDir);
        NSAlert *a = [NSAlert new];
        a.alertStyle = NSAlertStyleWarning;
        a.messageText = @"所选目录不可读取";
        a.informativeText = [NSString stringWithFormat:@"没有权限读取：\n%@\n\n可在“终端”执行以下命令修复权限后重试：\n\n%@", srcDir, cmd];
        [a addButtonWithTitle:@"复制修复命令"];
        [a addButtonWithTitle:@"关闭"];
        if ([a runModal] == NSAlertFirstButtonReturn) {
            [NSPasteboard.generalPasteboard clearContents];
            [NSPasteboard.generalPasteboard setString:cmd forType:NSPasteboardTypeString];
        }
        CallLibVoid("umac_finish_modal_panel");
        return;
    }

    NSError *err = nil;
    NSArray<NSString *> *entries = [fm contentsOfDirectoryAtPath:srcDir error:&err];
    if (!entries) {
        NSAlert *a = [NSAlert new];
        a.alertStyle = NSAlertStyleWarning;
        a.messageText = @"无法读取所选目录";
        a.informativeText = err.localizedDescription ?: srcDir;
        [a addButtonWithTitle:@"关闭"];
        [a runModal];
        CallLibVoid("umac_finish_modal_panel");
        return;
    }

    NSMutableArray<NSString *> *readable = [NSMutableArray array];
    NSMutableArray<NSString *> *unreadable = [NSMutableArray array];
    for (NSString *name in [entries sortedArrayUsingSelector:@selector(localizedStandardCompare:)]) {
        if (!IsKnownSaveFileName(name)) continue;
        NSString *full = [srcDir stringByAppendingPathComponent:name];
        struct stat st;
        if (stat(full.fileSystemRepresentation, &st) == 0 && S_ISDIR(st.st_mode)) continue;
        if (access(full.fileSystemRepresentation, R_OK) == 0) [readable addObject:name];
        else [unreadable addObject:name];
    }

    if (readable.count == 0) {
        NSAlert *a = [NSAlert new];
        a.alertStyle = NSAlertStyleWarning;
        if (unreadable.count > 0) {
            NSString *cmd = PermissionFixCommand(srcDir);
            a.messageText = @"所有存档文件均无读取权限，已取消导入";
            a.informativeText = [NSString stringWithFormat:@"检测到以下不可读文件（如 000/600）：\n%@\n\n请在“终端”执行以下命令修复权限后重新导入：\n\n%@",
                                 FormatFileList(unreadable), cmd];
            [a addButtonWithTitle:@"复制修复命令"];
            [a addButtonWithTitle:@"关闭"];
            if ([a runModal] == NSAlertFirstButtonReturn) {
                [NSPasteboard.generalPasteboard clearContents];
                [NSPasteboard.generalPasteboard setString:cmd forType:NSPasteboardTypeString];
            }
        } else {
            a.messageText = @"未找到可导入的存档文件";
            a.informativeText = [NSString stringWithFormat:@"所选文件夹内没有 %@ 文件。", ExpectedSavePatternDescription()];
            [a addButtonWithTitle:@"确定"];
            [a runModal];
        }
        CallLibVoid("umac_finish_modal_panel");
        return;
    }

    NSString *support = SupportDir();
    NSString *dstDir = [support stringByAppendingPathComponent:kSaveSubdir];
    if ([srcDir.stringByStandardizingPath isEqualToString:dstDir.stringByStandardizingPath]) {
        NSAlert *a = [NSAlert new];
        a.messageText = @"所选目录已是当前存档目录";
        a.informativeText = @"无需重复导入。";
        [a addButtonWithTitle:@"确定"];
        [a runModal];
        CallLibVoid("umac_finish_modal_panel");
        return;
    }

    // Whitelist split: when the folder contains BOTH the primary global progress file (e.g. system.dat)
    // and slot/bookmark files, let the player import global unlocks without overwriting progress slots.
    NSArray<NSString *> *globals = GlobalSaveFileList();
    NSString *primaryGlobalSpec = globals.firstObject;
    NSString *primaryEntryName = nil;
    NSUInteger slotOrBookmarkCount = 0;
    if (primaryGlobalSpec.length > 0) {
        for (NSString *name in readable) {
            if ([name.lowercaseString isEqualToString:primaryGlobalSpec.lowercaseString]) primaryEntryName = name;
            else slotOrBookmarkCount++;
        }
    }
    if (primaryEntryName && slotOrBookmarkCount > 0) {
        NSAlert *modeAlert = [NSAlert new];
        modeAlert.alertStyle = NSAlertStyleInformational;
        modeAlert.messageText = @"选择导入范围";
        modeAlert.informativeText = [NSString stringWithFormat:
                                     @"所选目录同时包含全局进度（%@，如全 CG/回想解锁与设置）以及 %lu 个进度存档槽/附属文件。\n\n请选择导入方式（导入前均会自动备份当前存档到 Backups/）：",
                                     primaryGlobalSpec, (unsigned long)slotOrBookmarkCount];
        [modeAlert addButtonWithTitle:@"仅导入全局进度（保留现有存档槽）"];
        [modeAlert addButtonWithTitle:@"全部导入（覆盖同名存档槽）"];
        [modeAlert addButtonWithTitle:@"取消"];
        NSModalResponse modeResp = [modeAlert runModal];
        if (modeResp == NSAlertFirstButtonReturn) {
            readable = [NSMutableArray arrayWithObject:primaryEntryName];
        } else if (modeResp != NSAlertSecondButtonReturn) {
            CallLibVoid("umac_finish_modal_panel");
            return;
        }
    }

    NSString *backupZip = nil, *backupErr = nil;
    if (!CreateSaveBackupZip(support, @"pre-import", &backupZip, &backupErr)) {
        NSAlert *a = [NSAlert new];
        a.alertStyle = NSAlertStyleCritical;
        a.messageText = @"导入前自动备份失败，已中止导入";
        a.informativeText = [NSString stringWithFormat:@"为保护现有存档安全，未写入任何文件。\n原因：%@", backupErr ?: @"未知错误"];
        [a addButtonWithTitle:@"确定"];
        [a runModal];
        CallLibVoid("umac_finish_modal_panel");
        return;
    }

    NSUInteger imported = 0;
    int32_t importedFlags = 0;
    BOOL unlockedFullCgGallery = NO;
    NSMutableArray<NSString *> *failed = [NSMutableArray array];
    for (NSString *name in readable) {
        NSString *srcFile = [srcDir stringByAppendingPathComponent:name];
        NSString *canon = CanonicalSaveFileName(name);
        NSString *dstFile = [dstDir stringByAppendingPathComponent:canon];
        NSString *copyErr = nil;
        if (AtomicCopyFile(srcFile, dstFile, &copyErr)) {
            imported++;
            NSUInteger globalIdx = NSNotFound;
            if (IsGlobalSaveFileName(canon, NULL, &globalIdx)) {
                if (globalIdx == 0) {
                    importedFlags |= 1;
                } else {
                    importedFlags |= 2;
                }
            } else if (IsQuickSaveSlot999(canon)) {
                importedFlags |= 4;
            } else {
                importedFlags |= 8;
            }
            if (RunProfileSaveNormalizer(canon, dstFile) > 0) {
                unlockedFullCgGallery = YES;
            }
        } else {
            [failed addObject:[NSString stringWithFormat:@"%@（%@）", name, copyErr ?: @"写入失败"]];
        }
    }

    if (importedFlags != 0) {
        NSString *manifest = ComputeSaveDataManifest(dstDir, NULL);
        if (manifest.length) {
            NSString *manifestPath = [[support stringByAppendingPathComponent:@"Backups"] stringByAppendingPathComponent:@".launch_manifest"];
            [manifest writeToFile:manifestPath atomically:YES encoding:NSUTF8StringEncoding error:nil];
        }
        NotifySavesImported(importedFlags);
    }

    NSMutableString *summary = [NSMutableString stringWithFormat:
                                @"已成功导入 %lu 个存档文件，并已同步刷新至当前运行内存（退出游戏时不会被旧状态覆盖）。\n导入前原存档已自动备份至：\n%@",
                                (unsigned long)imported, backupZip];
    if (unlockedFullCgGallery) {
        [summary appendString:@"\n\n已检测到全 CG 全局存档并自动激活鉴赏入口。"];
    }
    NSString *fixCmd = nil;
    if (unreadable.count > 0) {
        fixCmd = PermissionFixCommand(srcDir);
        [summary appendFormat:@"\n\n已跳过 %lu 个无读取权限的文件：\n%@\n修复命令：\n%@",
         (unsigned long)unreadable.count, FormatFileList(unreadable), fixCmd];
    }
    if (failed.count > 0) {
        [summary appendFormat:@"\n\n以下文件写入失败：\n%@", [failed componentsJoinedByString:@"\n"]];
    }

    NSAlert *done = [NSAlert new];
    done.alertStyle = (failed.count > 0 || unreadable.count > 0) ? NSAlertStyleWarning : NSAlertStyleInformational;
    done.messageText = imported > 0 ? @"Windows 存档导入完成" : @"存档导入未写入文件";
    done.informativeText = summary;
    [done addButtonWithTitle:@"好"];
    if (fixCmd) [done addButtonWithTitle:@"复制修复命令"];
    if ([done runModal] == NSAlertSecondButtonReturn && fixCmd) {
        [NSPasteboard.generalPasteboard clearContents];
        [NSPasteboard.generalPasteboard setString:fixCmd forType:NSPasteboardTypeString];
    }
    CallLibVoid("umac_finish_modal_panel");
}

// Strip any AppKit-injected duplicate fullscreen/tiling item so 显示 → 进入/退出全屏幕 remains the sole fullscreen entry.
- (void)menuNeedsUpdate:(NSMenu *)menu {
    SEL sysToggle = @selector(toggleFullScreen:);
    for (NSInteger i = menu.numberOfItems - 1; i >= 0; i--) {
        NSMenuItem *item = [menu itemAtIndex:i];
        if (item.action == sysToggle) {
            [menu removeItemAtIndex:i];
        }
    }
}

- (BOOL)validateMenuItem:(NSMenuItem *)item {
    if (item.action == @selector(toggleFrameLimit:)) {
        item.state = [NSUserDefaults.standardUserDefaults boolForKey:kLimitKey] ? NSControlStateValueOn : NSControlStateValueOff;
        return YES;
    }
    if (item.action == @selector(editCut:)) {
        NSResponder *fr = NSApp.keyWindow.firstResponder;
        return (fr && [fr respondsToSelector:@selector(cut:)]) || IsUnityTextInputFocused();
    }
    if (item.action == @selector(editCopy:)) {
        NSResponder *fr = NSApp.keyWindow.firstResponder;
        return (fr && [fr respondsToSelector:@selector(copy:)]) || IsUnityTextInputFocused();
    }
    if (item.action == @selector(editPaste:)) {
        NSResponder *fr = NSApp.keyWindow.firstResponder;
        return (fr && [fr respondsToSelector:@selector(paste:)]) || IsUnityTextInputFocused();
    }
    if (item.action == @selector(editSelectAll:)) {
        NSResponder *fr = NSApp.keyWindow.firstResponder;
        return (fr && [fr respondsToSelector:@selector(selectAll:)]) || IsUnityTextInputFocused();
    }
    return YES;
}
@end

static UnityPortMenu *gMenuTarget;

static void InstallChineseMenu(void) {
    NSString *n = AppName();
    if (!gMenuTarget) gMenuTarget = [UnityPortMenu new];
    NSMenu *bar = [[NSMenu alloc] initWithTitle:@"主菜单"];
    [bar addItem:TopMenu(n, @[
        Item([NSString stringWithFormat:@"关于 %@", n], @selector(orderFrontStandardAboutPanel:), nil, 0),
        NSMenuItem.separatorItem,
        Item([NSString stringWithFormat:@"隐藏 %@", n], @selector(hide:), @"h", NSEventModifierFlagCommand),
        Item(@"隐藏其他", @selector(hideOtherApplications:), @"h", NSEventModifierFlagCommand | NSEventModifierFlagOption),
        Item(@"全部显示", @selector(unhideAllApplications:), nil, 0),
        NSMenuItem.separatorItem,
        Item([NSString stringWithFormat:@"退出 %@", n], @selector(terminate:), @"q", NSEventModifierFlagCommand),
    ])];

    NSMenuItem *cutItem = Item(@"剪切", @selector(editCut:), @"x", NSEventModifierFlagCommand);
    cutItem.target = gMenuTarget;
    NSMenuItem *copyItem = Item(@"拷贝", @selector(editCopy:), @"c", NSEventModifierFlagCommand);
    copyItem.target = gMenuTarget;
    NSMenuItem *pasteItem = Item(@"粘贴", @selector(editPaste:), @"v", NSEventModifierFlagCommand);
    pasteItem.target = gMenuTarget;
    NSMenuItem *selectAllItem = Item(@"全选", @selector(editSelectAll:), @"a", NSEventModifierFlagCommand);
    selectAllItem.target = gMenuTarget;
    [bar addItem:TopMenu(@"编辑", @[
        Item(@"撤销", @selector(undo:), @"z", NSEventModifierFlagCommand),
        Item(@"重做", @selector(redo:), @"z", NSEventModifierFlagCommand | NSEventModifierFlagShift),
        NSMenuItem.separatorItem,
        cutItem,
        copyItem,
        pasteItem,
        selectAllItem,
    ])];

    NSMenuItem *limit = Item(@"限 60 帧（省电）", @selector(toggleFrameLimit:), nil, 0);
    limit.target = gMenuTarget;
    NSMenuItem *viewMenu = TopMenu(@"显示", @[
        Item(@"进入/退出全屏幕", NSSelectorFromString(@"ToggleFullscreen:"), @"f", NSEventModifierFlagCommand | NSEventModifierFlagControl),
        NSMenuItem.separatorItem,
        limit,
    ]);
    viewMenu.submenu.delegate = gMenuTarget;
    [bar addItem:viewMenu];

    NSMenuItem *window = TopMenu(@"窗口", @[
        Item(@"最小化", @selector(performMiniaturize:), @"m", NSEventModifierFlagCommand),
        Item(@"缩放", @selector(performZoom:), nil, 0),
    ]);
    window.submenu.delegate = gMenuTarget;
    [bar addItem:window];

    NSMenuItem *openSaves = Item(@"在访达中打开存档文件夹", @selector(openSaveFolder:), nil, 0);
    openSaves.target = gMenuTarget;
    NSMenuItem *openBackups = Item(@"在访达中打开备份文件夹", @selector(openBackupFolder:), nil, 0);
    openBackups.target = gMenuTarget;
    NSMenuItem *backupNow = Item(@"立即备份全部存档", @selector(backupSavesNow:), nil, 0);
    backupNow.target = gMenuTarget;
    NSMenuItem *importWin = Item(@"从 Windows 存档文件夹导入…", @selector(importWindowsSaves:), nil, 0);
    importWin.target = gMenuTarget;
    [bar addItem:TopMenu(@"存档与帮助", @[
        openSaves,
        openBackups,
        NSMenuItem.separatorItem,
        backupNow,
        importWin,
    ])];

    NSApp.mainMenu = bar;
}

#ifdef UNITY_PORT_ENABLE_TEST_ACTIONS
static void ScheduleTestActions(void) {
    const char *home = getenv(PORT_CFG_HOME_ENV);
    if (!home || !*home) home = getenv("UNITY_PORT_HOME");
    const char *spec = getenv("UNITY_PORT_TEST_ACTIONS");
    if (!home || !*home || !spec || !*spec) return;
    for (NSString *step in [@(spec) componentsSeparatedByString:@";"]) {
        NSRange r = [step rangeOfString:@":"];
        if (r.location == NSNotFound) continue;
        double t = [step substringToIndex:r.location].doubleValue;
        SEL sel = NSSelectorFromString([step substringFromIndex:NSMaxRange(r)]);
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(t * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            id target = [gMenuTarget respondsToSelector:sel] ? gMenuTarget : nil;
            BOOL sent = [NSApp sendAction:sel to:target from:nil];
            fprintf(stderr, "[UnityMac] test action %s: %s\n", sel_getName(sel), sent ? "sent" : "no target");
        });
    }
}
#endif

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        [NSUserDefaults.standardUserDefaults registerDefaults:@{ @"NSFullScreenMenuItemEverywhere": @NO, kLimitKey: @YES }];
        NSWindow.allowsAutomaticWindowTabbing = NO;
        NSString *support = SupportDir();
        NSFileManager *fm = NSFileManager.defaultManager;
        for (NSString *sub in @[ kSaveSubdir, @"Logs", @"Backups" ]) {
            NSError *err = nil;
            if (![fm createDirectoryAtPath:[support stringByAppendingPathComponent:sub]
               withIntermediateDirectories:YES attributes:nil error:&err]) {
                Fail([NSString stringWithFormat:@"无法创建数据目录 %@：%@", sub, err.localizedDescription]);
            }
        }
        CheckSaveDataPermissions(support);
        AutoLaunchBackupIfChanged(support);
        NSString *mount = BuildMount(support, ResolveGameFolder());
        setenv("UNITY_PORT_DATA_PATH", mount.fileSystemRepresentation, 1);
        setenv("UNITY_PORT_SAVE_SUBDIR", kSaveSubdir.UTF8String, 1);
        if (kCanonicalSlotPrefix.length > 0) {
            setenv("UNITY_PORT_CANONICAL_SLOT_PREFIX", kCanonicalSlotPrefix.UTF8String, 1);
        }
        if (kTitleBgmName.length > 0) {
            setenv("UNITY_PORT_TITLE_BGM", kTitleBgmName.UTF8String, 1);
        }

        NSMutableArray<NSString *> *args = [NSMutableArray array];
        BOOL hasLog = NO;
        for (int i = 0; i < argc; i++) {
            NSString *a = @(argv[i]);
            if (i > 0 && [a hasPrefix:@"-psn_"]) continue;
            if ([a isEqualToString:@"-logFile"]) hasLog = YES;
            [args addObject:a];
        }
        if (!hasLog) {
            NSString *log = [support stringByAppendingPathComponent:@"Logs/Player.log"];
            NSString *prev = [support stringByAppendingPathComponent:@"Logs/Player-prev.log"];
            [fm removeItemAtPath:prev error:nil];
            [fm moveItemAtPath:log toPath:prev error:nil];
            [args addObjectsFromArray:@[ @"-logFile", log ]];
        }

        [NSNotificationCenter.defaultCenter addObserverForName:NSApplicationWillFinishLaunchingNotification object:nil
                                                         queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *note) {
            (void)note;
            InstallChineseMenu();
        }];
        [NSNotificationCenter.defaultCenter addObserverForName:NSApplicationDidFinishLaunchingNotification object:nil
                                                         queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *note) {
            (void)note;
            if (![NSApp.mainMenu.title isEqualToString:@"主菜单"]) InstallChineseMenu();
#ifdef UNITY_PORT_ENABLE_TEST_ACTIONS
            ScheduleTestActions();
#endif
        }];

        const char **cargv = calloc(args.count + 1, sizeof(char *));
        if (!cargv) return 1;
        for (NSUInteger i = 0; i < args.count; i++) cargv[i] = strdup(args[i].UTF8String);
        return PlayerMain((int)args.count, cargv);
    }
}
