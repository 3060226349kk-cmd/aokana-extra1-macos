// Native sprite-engine plugin implementation for PORT_PROFILE=aokana_sprite (linked into libunitymac.dylib).
// Implements aokanaproc exports (decodewebp, generation-counted refcount-draining opdec_* Ogg Opus streaming,
// InitAspect) and the system.dat Full-CG gallery flag import normalizer hook (AokanaEX1 GFLG[1..4], AokanaEX2 GFLG[10]).
#import "../../core/unity_mac_core.h"
#include <opusfile.h>
#include <pthread.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <webp/decode.h>

#pragma mark - aokanaproc: WebP

UMAC_EXPORT int32_t decodewebp(const uint8_t *raw, int32_t rawlen, uint8_t *out, int32_t outlen, int32_t stride) {
    if (!raw || rawlen <= 0) return 0;
    if (raw[0] != 'R') return 1;
    int w = 0, h = 0;
    WebPGetInfo(raw, (size_t)rawlen, &w, &h);
    if (!out) return (int32_t)(((uint32_t)w << 16) | ((uint32_t)h & 0xFFFFu));
    return WebPDecodeRGBAInto(raw, (size_t)rawlen, out, (size_t)outlen, stride) ? 0 : 1;
}

#pragma mark - aokanaproc: Ogg Opus (thread-safe generation handle table with condvar drain)

#define OPDEC_MAX_SLOTS 4096

typedef struct {
    OggOpusFile *of;
    int channels;
    uint64_t gen;
    int32_t in_flight;
    int active;
    int draining;
    pthread_mutex_t io_mu;
    pthread_cond_t drained;
} OpDecSlot;

static pthread_mutex_t g_opdec_mu = PTHREAD_MUTEX_INITIALIZER;
static OpDecSlot *g_opdec_slots[OPDEC_MAX_SLOTS];
static uint32_t g_opdec_count = 0;
static uint64_t g_opdec_next_gen = 1;

static OpDecSlot *OpDecLookupLocked(void *d) {
    uintptr_t raw = (uintptr_t)d;
    uint32_t idx1 = (uint32_t)(raw & 0xFFFFu);
    uint64_t gen = (uint64_t)(raw >> 16);
    if (idx1 == 0 || idx1 > g_opdec_count || gen == 0) return NULL;
    OpDecSlot *slot = g_opdec_slots[idx1 - 1];
    if (!slot || !slot->active || slot->draining || slot->gen != gen || !slot->of) return NULL;
    return slot;
}

static OpDecSlot *OpDecAcquire(void *d) {
    if (!d) return NULL;
    pthread_mutex_lock(&g_opdec_mu);
    OpDecSlot *slot = OpDecLookupLocked(d);
    if (slot) slot->in_flight++;
    pthread_mutex_unlock(&g_opdec_mu);
    return slot;
}

static void OpDecRelease(OpDecSlot *slot) {
    if (!slot) return;
    pthread_mutex_lock(&g_opdec_mu);
    slot->in_flight--;
    if (!slot->active && slot->in_flight == 0) {
        pthread_cond_broadcast(&slot->drained);
    }
    pthread_mutex_unlock(&g_opdec_mu);
}

UMAC_EXPORT void *opdec_load(const uint8_t *data, int32_t len) {
    if (!data || len <= 0) return NULL;
    int err = 0;
    OggOpusFile *of = op_open_memory(data, (size_t)len, &err);
    if (!of) return NULL;
    int ch = op_channel_count(of, -1);
    if (ch <= 0 || ch > 8) {
        op_free(of);
        return NULL;
    }

    pthread_mutex_lock(&g_opdec_mu);
    uint32_t idx = UINT32_MAX;
    for (uint32_t i = 0; i < g_opdec_count; i++) {
        OpDecSlot *cand = g_opdec_slots[i];
        if (cand && !cand->active && !cand->draining && cand->in_flight == 0 && cand->of == NULL) {
            idx = i;
            break;
        }
    }
    if (idx == UINT32_MAX) {
        if (g_opdec_count >= OPDEC_MAX_SLOTS) {
            pthread_mutex_unlock(&g_opdec_mu);
            op_free(of);
            return NULL;
        }
        OpDecSlot *fresh = calloc(1, sizeof *fresh);
        if (!fresh) {
            pthread_mutex_unlock(&g_opdec_mu);
            op_free(of);
            return NULL;
        }
        pthread_mutex_init(&fresh->io_mu, NULL);
        pthread_cond_init(&fresh->drained, NULL);
        idx = g_opdec_count++;
        g_opdec_slots[idx] = fresh;
    }
    OpDecSlot *slot = g_opdec_slots[idx];
    uint64_t gen = g_opdec_next_gen++;
    if (gen == 0 || (gen >> 48) != 0) { g_opdec_next_gen = 1; gen = g_opdec_next_gen++; }
    slot->of = of;
    slot->channels = ch;
    slot->gen = gen;
    slot->in_flight = 0;
    slot->active = 1;
    slot->draining = 0;
    void *handle = (void *)(uintptr_t)((gen << 16) | (uint64_t)(idx + 1));
    pthread_mutex_unlock(&g_opdec_mu);
    return handle;
}

UMAC_EXPORT int32_t opdec_info(void *d, int32_t *l, int32_t *f, int32_t *c) {
    OpDecSlot *s = OpDecAcquire(d);
    if (!s) return 0;
    pthread_mutex_lock(&s->io_mu);
    ogg_int64_t total = op_pcm_total(s->of, -1);
    int ch = s->channels;
    pthread_mutex_unlock(&s->io_mu);
    OpDecRelease(s);
    if (l) *l = total < 0 ? 0 : (int32_t)total;
    if (f) *f = 48000;
    if (c) *c = ch;
    return 1;
}

UMAC_EXPORT int32_t opdec_read(void *d, float *pcm, int32_t n) {
    if (!pcm || n <= 0) return 0;
    OpDecSlot *s = OpDecAcquire(d);
    if (!s) {
        memset(pcm, 0, (size_t)n * sizeof(float));
        return 0;
    }
    int got = 0;
    int base_ch = s->channels;
    int holes = 0;
    pthread_mutex_lock(&s->io_mu);
    while (got < n) {
        int li = -1;
        int r = op_read_float(s->of, pcm + got, n - got, &li);
        if (r == OP_HOLE) {
            if (++holes > 64) break;
            continue;
        }
        holes = 0;
        if (r <= 0) break;
        int link_ch = (li >= 0) ? op_channel_count(s->of, li) : base_ch;
        if (link_ch <= 0) break;
        int step = r * link_ch;
        if (step <= 0 || step > n - got) {
            got = n;
            break;
        }
        got += step;
    }
    pthread_mutex_unlock(&s->io_mu);
    OpDecRelease(s);
    if (got < n) memset(pcm + got, 0, (size_t)(n - got) * sizeof(float));
    return base_ch > 0 ? got / base_ch : 0;
}

UMAC_EXPORT int32_t opdec_seek(void *d, int32_t p) {
    OpDecSlot *s = OpDecAcquire(d);
    if (!s) return -1;
    pthread_mutex_lock(&s->io_mu);
    int r = op_pcm_seek(s->of, p < 0 ? 0 : p);
    pthread_mutex_unlock(&s->io_mu);
    OpDecRelease(s);
    return r;
}

UMAC_EXPORT void opdec_free(void *d) {
    if (!d) return;
    pthread_mutex_lock(&g_opdec_mu);
    OpDecSlot *slot = OpDecLookupLocked(d);
    if (!slot) {
        pthread_mutex_unlock(&g_opdec_mu);
        return;
    }
    slot->active = 0;
    slot->gen = 0;
    slot->draining = 1;
    while (slot->in_flight > 0) {
        pthread_cond_wait(&slot->drained, &g_opdec_mu);
    }
    OggOpusFile *of = slot->of;
    slot->of = NULL;
    slot->channels = 0;
    slot->draining = 0;
    pthread_mutex_unlock(&g_opdec_mu);
    if (of) op_free(of);
}

#pragma mark - aokanaproc: InitAspect

// ABI-compatible on arm64 with both EXTRA1 InitAspect(IntPtr hwnd) and EXTRA2 InitAspect(ManagedParams)
// (24-byte struct passed indirectly via x0 under AAPCS64).
UMAC_EXPORT void InitAspect(void *arg) {
    (void)arg;
    if (umac_is_batch_mode()) return;
    umac_on_main(^{
        NSWindow *w = umac_game_window();
        if (w) {
            w.contentAspectRatio = NSMakeSize(16, 9);
            umac_clamp_window(1);
            dispatch_async(dispatch_get_main_queue(), ^{ umac_clamp_window(1); });
        }
    });
}

#pragma mark - Profile Save Import Hook: Full-CG system.dat gallery flag normalizer

static BOOL NormalizeFullCgSystemDatIfNeeded(NSString *sysDatPath) {
    NSData *raw = [NSData dataWithContentsOfFile:sysDatPath];
    if (!raw || raw.length < 112) return NO;
    const uint8_t *b = (const uint8_t *)raw.bytes;
    size_t len = raw.length;
    if (memcmp(b, "SaveData", 8) != 0) return NO;

    char gameId[25];
    memcpy(gameId, b + 20, 24);
    gameId[24] = '\0';
    BOOL isEx1 = (strcmp(gameId, "AokanaEX1") == 0);

    size_t pos = 100;
    NSString *gflgStr = nil;
    NSUInteger unlockedImgt = 0;
    while (pos < len) {
        if (pos + 12 > len) return NO;
        int32_t slen = 0, ulen = 0;
        memcpy(&slen, b + pos + 4, 4);
        memcpy(&ulen, b + pos + 8, 4);
        if (ulen < 0 || (size_t)ulen > len - (pos + 12)) return NO;
        const uint8_t *payload = b + pos + 12;
        if (memcmp(b + pos, "GFLG", 4) == 0) {
            gflgStr = [[NSString alloc] initWithBytes:payload length:(NSUInteger)ulen encoding:NSUTF8StringEncoding];
        } else if (memcmp(b + pos, "IMGT", 4) == 0) {
            NSString *imgt = [[NSString alloc] initWithBytes:payload length:(NSUInteger)ulen encoding:NSASCIIStringEncoding];
            NSArray<NSString *> *parts = [imgt componentsSeparatedByString:@"|"];
            for (NSUInteger i = 0; i + 1 < parts.count; i += 2) {
                if (parts[i].length > 0 && [parts[i + 1] isEqualToString:@"1"]) unlockedImgt++;
            }
        }
        pos += 12 + (size_t)ulen;
    }
    if (pos != len || unlockedImgt < 150 || !gflgStr) return NO;

    NSString *trimmed = [gflgStr stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    NSArray<NSString *> *tokens = [trimmed componentsSeparatedByString:@","];
    if (isEx1) {
        BOOL anyGalleryFlag = NO;
        for (NSUInteger i = 2; i <= 5 && i < tokens.count; i++) {
            if ([tokens[i] intValue] != 0) {
                anyGalleryFlag = YES;
                break;
            }
        }
        if (anyGalleryFlag) return NO;
    } else {
        if (tokens.count > 11 && [tokens[11] intValue] == 1) return NO;
    }

    NSUInteger targetIdx = isEx1 ? 2 : 11;
    NSMutableArray<NSString *> *newTokens = [NSMutableArray arrayWithArray:tokens];
    if (newTokens.count == 0 || ![newTokens[0] isEqualToString:@"gfl"]) {
        [newTokens removeAllObjects];
        [newTokens addObject:@"gfl"];
    }
    while (newTokens.count <= targetIdx) [newTokens addObject:@"0"];
    newTokens[targetIdx] = @"1";
    NSData *newGflg = [[[newTokens componentsJoinedByString:@","] stringByAppendingString:@"\n"]
                       dataUsingEncoding:NSASCIIStringEncoding];
    if (!newGflg) return NO;

    NSMutableData *rebuilt = [NSMutableData dataWithBytes:b length:100];
    pos = 100;
    while (pos < len) {
        int32_t slen = 0, ulen = 0;
        memcpy(&slen, b + pos + 4, 4);
        memcpy(&ulen, b + pos + 8, 4);
        if (memcmp(b + pos, "GFLG", 4) == 0) {
            int32_t nl = (int32_t)newGflg.length;
            [rebuilt appendBytes:"GFLG" length:4];
            [rebuilt appendBytes:&nl length:4];
            [rebuilt appendBytes:&nl length:4];
            [rebuilt appendData:newGflg];
        } else {
            [rebuilt appendBytes:b + pos length:12 + (size_t)ulen];
        }
        pos += 12 + (size_t)ulen;
    }
    if (rebuilt.length > (NSUInteger)INT32_MAX) return NO;
    return umac_atomic_write_file(sysDatPath.fileSystemRepresentation,
                                  (const uint8_t *)rebuilt.bytes,
                                  (int32_t)rebuilt.length) == 1;
}

UMAC_EXPORT int32_t umac_profile_normalize_imported_save(const char *canon_name, const char *dst_path) {
    if (!canon_name || !dst_path) return 0;
    if (strcasecmp(canon_name, "system.dat") != 0) return 0;
    NSString *nsPath = [NSFileManager.defaultManager stringWithFileSystemRepresentation:dst_path length:strlen(dst_path)];
    if (!nsPath.length) return 0;
    if (NormalizeFullCgSystemDatIfNeeded(nsPath)) {
        fprintf(stderr, "[AokanaSprite] normalized Full-CG gallery flag in %s\n", dst_path);
        return 1;
    }
    return 0;
}
