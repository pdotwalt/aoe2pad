// High-speed parallel streaming .tar.gz downloader & extractor for AoE2Pad.
// Streams 4 concurrent shards directly from Tailscale HTTPS -> zlib inflate ->
// POSIX/GNU/PAX tar extractor -> Documents/AgeOfEmpires2Data with zero double
// disk usage, per-shard resume markers, and live MB/s + ETA progress updates.
#import "DataDownloader.h"
#import <UIKit/UIKit.h>
#include <errno.h>
#include <fcntl.h>
#include <stdatomic.h>
#include <stdint.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>
#include <zlib.h>
#include "AoeCompat.h"

static void AoeMkdirP(const char *path) {
    char tmp[PATH_MAX];
    size_t len = strlen(path);
    if (len == 0 || len >= sizeof(tmp)) return;
    memcpy(tmp, path, len + 1);
    for (char *p = tmp + 1; *p; p++) {
        if (*p == '/') {
            *p = '\0';
            mkdir(tmp, 0755);
            *p = '/';
        }
    }
    mkdir(tmp, 0755);
}

static BOOL AoeSanitizeRelPath(const char *inPath, char *outPath, size_t outCap) {
    while (inPath[0] == '.' && inPath[1] == '/') inPath += 2;
    while (inPath[0] == '/') inPath++;
    if (!inPath[0]) return NO;
    size_t len = strlen(inPath);
    if (len >= outCap) return NO;
    // Reject any ".." segment.
    const char *seg = inPath;
    while (*seg) {
        const char *slash = strchr(seg, '/');
        size_t slen = slash ? (size_t)(slash - seg) : strlen(seg);
        if (slen == 2 && seg[0] == '.' && seg[1] == '.') return NO;
        if (!slash) break;
        seg = slash + 1;
    }
    memcpy(outPath, inPath, len + 1);
    return YES;
}

static uint64_t AoeParseTarSize(const uint8_t *field, size_t len) {
    if (field[0] & 0x80) {
        // GNU base-256 encoding for large files.
        uint64_t v = 0;
        for (size_t i = 1; i < len; i++) v = (v << 8) | field[i];
        return v;
    }
    uint64_t v = 0;
    for (size_t i = 0; i < len; i++) {
        if (field[i] >= '0' && field[i] <= '7') v = (v << 3) | (uint64_t)(field[i] - '0');
    }
    return v;
}

typedef enum {
    AoeTarHeader = 0,
    AoeTarFileData,
    AoeTarMetaData,
    AoeTarSkipData,
    AoeTarPadding,
} AoeTarState;

// Streaming gunzip + tar extractor for a single shard.
@interface AoeShardStream : NSObject {
    z_stream _zs;
    BOOL _zInit;
    BOOL _zDone;
    AoeTarState _state;
    uint8_t _hdr[512];
    size_t _hdrFill;
    uint64_t _remaining;
    uint64_t _padRemaining;
    int _fd;
    char _metaType;
    NSMutableData *_metaBuf;
    NSString *_pendingLongName;
    uint64_t _pendingPaxSize;
    BOOL _hasPaxSize;
    NSString *_destDir;
    uint8_t _outBuf[65536];
}
@property(nonatomic, copy) NSString *shardID;
@property(nonatomic, copy) NSString *shardURL;
@property(nonatomic) int64_t expectedBytes;
@property(nonatomic) int64_t receivedBytes;
@property(nonatomic) BOOL failed;
@property(nonatomic, copy) NSString *errorMessage;
- (instancetype)initWithDestDir:(NSString *)destDir;
- (BOOL)feedCompressedBytes:(const uint8_t *)bytes length:(size_t)len;
- (BOOL)finish;
@end

@implementation AoeShardStream

- (instancetype)initWithDestDir:(NSString *)destDir {
    if ((self = [super init])) {
        _destDir = [destDir copy];
        _fd = -1;
        _state = AoeTarHeader;
        memset(&_zs, 0, sizeof(_zs));
        if (inflateInit2(&_zs, 16 + MAX_WBITS) == Z_OK) {
            _zInit = YES;
        }
    }
    return self;
}

- (void)dealloc {
    if (_fd >= 0) { close(_fd); _fd = -1; }
    if (_zInit) { inflateEnd(&_zs); _zInit = NO; }
}

- (void)parsePaxBuffer:(NSData *)data {
    const char *p = (const char *)data.bytes;
    const char *end = p + data.length;
    while (p < end) {
        char *sp = NULL;
        long recLen = strtol(p, &sp, 10);
        if (!sp || *sp != ' ' || recLen <= 0 || p + recLen > end) break;
        const char *kv = sp + 1;
        size_t kvLen = (size_t)((p + recLen) - kv);
        if (kvLen > 0 && kv[kvLen - 1] == '\n') kvLen--;
        if (kvLen > 5 && memcmp(kv, "path=", 5) == 0) {
            _pendingLongName = [[NSString alloc] initWithBytes:kv + 5 length:kvLen - 5 encoding:NSUTF8StringEncoding];
        } else if (kvLen > 5 && memcmp(kv, "size=", 5) == 0) {
            char tmp[32];
            size_t n = MIN(kvLen - 5, sizeof(tmp) - 1);
            memcpy(tmp, kv + 5, n);
            tmp[n] = '\0';
            _pendingPaxSize = strtoull(tmp, NULL, 10);
            _hasPaxSize = YES;
        }
        p += recLen;
    }
}

- (BOOL)handleHeader {
    BOOL allZero = YES;
    for (size_t i = 0; i < 512; i++) {
        if (_hdr[i] != 0) { allZero = NO; break; }
    }
    if (allZero) {
        _hdrFill = 0;
        return YES;
    }

    char typeflag = (char)_hdr[156];
    uint64_t sz = AoeParseTarSize(_hdr + 124, 12);
    if (_hasPaxSize && typeflag != 'x' && typeflag != 'L') {
        sz = _pendingPaxSize;
    }
    uint64_t pad = (512 - (sz % 512)) % 512;

    if (typeflag == 'L' || typeflag == 'x') {
        _metaType = typeflag;
        _metaBuf = [NSMutableData dataWithCapacity:(NSUInteger)MIN(sz, 65536)];
        _remaining = sz;
        _padRemaining = pad;
        _state = (sz > 0) ? AoeTarMetaData : (pad > 0 ? AoeTarPadding : AoeTarHeader);
        return YES;
    }

    NSString *entryName = _pendingLongName;
    _pendingLongName = nil;
    _hasPaxSize = NO;
    _pendingPaxSize = 0;

    if (!entryName) {
        char nameBuf[256];
        char pfxBuf[156];
        memcpy(nameBuf, _hdr, 100); nameBuf[100] = '\0';
        memcpy(pfxBuf, _hdr + 345, 155); pfxBuf[155] = '\0';
        if (pfxBuf[0] && memcmp(_hdr + 257, "ustar", 5) == 0) {
            entryName = [NSString stringWithFormat:@"%s/%s", pfxBuf, nameBuf];
        } else {
            entryName = [NSString stringWithUTF8String:nameBuf];
        }
    }

    char rel[PATH_MAX];
    BOOL valid = entryName && AoeSanitizeRelPath(entryName.UTF8String, rel, sizeof(rel));
    if (!valid || (typeflag != '0' && typeflag != '\0' && typeflag != '5')) {
        _remaining = sz;
        _padRemaining = pad;
        _state = (sz > 0) ? AoeTarSkipData : (pad > 0 ? AoeTarPadding : AoeTarHeader);
        return YES;
    }

    char full[PATH_MAX];
    int n = snprintf(full, sizeof(full), "%s/%s", _destDir.fileSystemRepresentation, rel);
    if (n <= 0 || (size_t)n >= sizeof(full)) {
        _errorMessage = @"Path too long";
        _failed = YES;
        return NO;
    }

    if (typeflag == '5') {
        AoeMkdirP(full);
        _remaining = sz;
        _padRemaining = pad;
        _state = (sz > 0) ? AoeTarSkipData : (pad > 0 ? AoeTarPadding : AoeTarHeader);
        return YES;
    }

    // Create parent directory if needed.
    char *lastSlash = strrchr(full, '/');
    if (lastSlash) {
        *lastSlash = '\0';
        AoeMkdirP(full);
        *lastSlash = '/';
    }

    _fd = open(full, O_WRONLY | O_CREAT | O_TRUNC, 0644);
    if (_fd < 0) {
        _errorMessage = [NSString stringWithFormat:@"open(%s) failed: %s", rel, strerror(errno)];
        _failed = YES;
        return NO;
    }

    if (sz == 0) {
        close(_fd);
        _fd = -1;
        _state = (pad > 0) ? AoeTarPadding : AoeTarHeader;
        _padRemaining = pad;
    } else {
        _remaining = sz;
        _padRemaining = pad;
        _state = AoeTarFileData;
    }
    return YES;
}

- (BOOL)feedTarBytes:(const uint8_t *)bytes length:(size_t)len {
    size_t off = 0;
    while (off < len) {
        if (_state == AoeTarHeader) {
            size_t need = 512 - _hdrFill;
            size_t take = MIN(need, len - off);
            memcpy(_hdr + _hdrFill, bytes + off, take);
            _hdrFill += take;
            off += take;
            if (_hdrFill == 512) {
                _hdrFill = 0;
                if (![self handleHeader]) return NO;
            }
        } else if (_state == AoeTarFileData) {
            size_t take = (size_t)MIN((uint64_t)(len - off), _remaining);
            size_t written = 0;
            while (written < take) {
                ssize_t w = write(_fd, bytes + off + written, take - written);
                if (w < 0) {
                    if (errno == EINTR) continue;
                    _errorMessage = [NSString stringWithFormat:@"write failed: %s", strerror(errno)];
                    _failed = YES;
                    close(_fd); _fd = -1;
                    return NO;
                }
                written += (size_t)w;
            }
            off += take;
            _remaining -= take;
            if (_remaining == 0) {
                close(_fd); _fd = -1;
                _state = (_padRemaining > 0) ? AoeTarPadding : AoeTarHeader;
            }
        } else if (_state == AoeTarMetaData) {
            size_t take = (size_t)MIN((uint64_t)(len - off), _remaining);
            [_metaBuf appendBytes:bytes + off length:take];
            off += take;
            _remaining -= take;
            if (_remaining == 0) {
                if (_metaType == 'L') {
                    size_t mlen = _metaBuf.length;
                    const char *mb = (const char *)_metaBuf.bytes;
                    while (mlen > 0 && mb[mlen - 1] == '\0') mlen--;
                    _pendingLongName = [[NSString alloc] initWithBytes:mb length:mlen encoding:NSUTF8StringEncoding];
                } else if (_metaType == 'x') {
                    [self parsePaxBuffer:_metaBuf];
                }
                _metaBuf = nil;
                _state = (_padRemaining > 0) ? AoeTarPadding : AoeTarHeader;
            }
        } else if (_state == AoeTarSkipData) {
            size_t take = (size_t)MIN((uint64_t)(len - off), _remaining);
            off += take;
            _remaining -= take;
            if (_remaining == 0) {
                _state = (_padRemaining > 0) ? AoeTarPadding : AoeTarHeader;
            }
        } else if (_state == AoeTarPadding) {
            size_t take = (size_t)MIN((uint64_t)(len - off), _padRemaining);
            off += take;
            _padRemaining -= take;
            if (_padRemaining == 0) _state = AoeTarHeader;
        }
    }
    return YES;
}

- (BOOL)feedCompressedBytes:(const uint8_t *)bytes length:(size_t)len {
    if (!_zInit || _failed) return NO;
    _zs.next_in = (Bytef *)bytes;
    _zs.avail_in = (uInt)len;
    while (_zs.avail_in > 0) {
        if (_zDone) {
            // Support concatenated gzip members (e.g. pigz).
            if (inflateReset(&_zs) != Z_OK) {
                _errorMessage = @"zlib reset failed";
                _failed = YES;
                return NO;
            }
            _zDone = NO;
        }
        _zs.next_out = _outBuf;
        _zs.avail_out = sizeof(_outBuf);
        int rc = inflate(&_zs, Z_NO_FLUSH);
        size_t produced = sizeof(_outBuf) - _zs.avail_out;
        if (produced > 0 && ![self feedTarBytes:_outBuf length:produced]) {
            return NO;
        }
        if (rc == Z_STREAM_END) {
            _zDone = YES;
        } else if (rc != Z_OK && rc != Z_BUF_ERROR) {
            _errorMessage = [NSString stringWithFormat:@"zlib inflate error %d", rc];
            _failed = YES;
            return NO;
        }
    }
    return YES;
}

- (BOOL)finish {
    if (_fd >= 0) { close(_fd); _fd = -1; }
    if (_failed) return NO;
    if (!_zDone) {
        _errorMessage = @"Truncated gzip stream";
        _failed = YES;
        return NO;
    }
    return YES;
}

@end

// --- Parallel Shard Coordinator ---

@interface AoeDataDownloader () <NSURLSessionDataDelegate> {
    _Atomic int64_t _receivedBytes;
    _Atomic int64_t _doneShards;
    _Atomic int _cancelled;
}
@property(nonatomic, strong) NSURLSession *session;
@property(nonatomic, strong) NSMutableDictionary<NSNumber *, AoeShardStream *> *activeStreams;
@property(nonatomic, strong) NSMutableDictionary<NSNumber *, dispatch_semaphore_t> *taskSems;
@property(nonatomic, copy) NSString *destDir;
@property(nonatomic, copy) NSString *markersDir;
@property(nonatomic, copy) AoeDownloadProgressBlock progressBlock;
@property(nonatomic, copy) AoeDownloadCompletionBlock completionBlock;
@property(nonatomic) int64_t totalBytes;
@property(nonatomic) int64_t baseCompletedBytes;
@property(nonatomic) NSInteger totalShards;
@property(nonatomic) NSTimeInterval startTime;
@property(nonatomic) NSTimeInterval lastUIUpdate;
@property(nonatomic, strong) NSLock *lock;
@end

@implementation AoeDataDownloader

+ (NSString *)defaultManifestURL {
    NSString *override = [NSUserDefaults.standardUserDefaults stringForKey:@"Aoe2PadAssetManifestURL"];
    if (override.length > 0) return override;
    NSString *plist = [NSBundle.mainBundle.infoDictionary objectForKey:@"Aoe2PadAssetManifestURL"];
    if ([plist isKindOfClass:NSString.class] && plist.length > 0) return plist;
    NSString *base = AoeDiagBaseURL();
    return base.length ? [base stringByAppendingString:@"/manifest.json"] : @"";
}

- (instancetype)init {
    if ((self = [super init])) {
        _activeStreams = [NSMutableDictionary dictionary];
        _taskSems = [NSMutableDictionary dictionary];
        _lock = [NSLock new];
    }
    return self;
}

- (void)cancel {
    atomic_store(&_cancelled, 1);
    [self.session invalidateAndCancel];
    self.session = nil;
    dispatch_async(dispatch_get_main_queue(), ^{
        UIApplication.sharedApplication.idleTimerDisabled = NO;
    });
}

- (void)emitProgress:(NSString *)detail force:(BOOL)force {
    NSTimeInterval now = NSProcessInfo.processInfo.systemUptime;
    if (!force && now - self.lastUIUpdate < 0.25) return;
    self.lastUIUpdate = now;
    int64_t done = self.baseCompletedBytes + atomic_load(&_receivedBytes);
    int64_t total = MAX(self.totalBytes, done);
    NSInteger shardsDone = (NSInteger)atomic_load(&_doneShards);
    NSInteger shardsTotal = self.totalShards;
    double elapsed = MAX(0.25, now - self.startTime);
    double bps = (double)atomic_load(&_receivedBytes) / elapsed;
    AoeDownloadProgressBlock cb = self.progressBlock;
    if (!cb) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        cb(done, total, shardsDone, shardsTotal, bps, detail);
    });
}

- (void)startWithManifestURL:(NSString *)manifestURL
                     destDir:(NSString *)destDir
                    progress:(AoeDownloadProgressBlock)progress
                  completion:(AoeDownloadCompletionBlock)completion {
    self.destDir = destDir;
    self.markersDir = [destDir.stringByDeletingLastPathComponent stringByAppendingPathComponent:@".aoe2pad_shards"];
    self.progressBlock = progress;
    self.completionBlock = completion;
    atomic_store(&_cancelled, 0);
    atomic_store(&_receivedBytes, 0);
    atomic_store(&_doneShards, 0);
    self.baseCompletedBytes = 0;
    self.startTime = NSProcessInfo.processInfo.systemUptime;

    dispatch_async(dispatch_get_main_queue(), ^{
        UIApplication.sharedApplication.idleTimerDisabled = YES;
    });

    NSFileManager *fm = NSFileManager.defaultManager;
    [fm createDirectoryAtPath:destDir withIntermediateDirectories:YES attributes:nil error:nil];
    [fm createDirectoryAtPath:self.markersDir withIntermediateDirectories:YES attributes:nil error:nil];
    // Mark in-progress so partial downloads are always detected and resumed.
    NSString *inProg = [destDir stringByAppendingPathComponent:@".aoe2pad_downloading"];
    [@"1" writeToFile:inProg atomically:YES encoding:NSUTF8StringEncoding error:nil];

    NSURLSessionConfiguration *cfg = [NSURLSessionConfiguration ephemeralSessionConfiguration];
    cfg.HTTPMaximumConnectionsPerHost = 6;
    cfg.timeoutIntervalForRequest = 60;
    cfg.timeoutIntervalForResource = 3600;
    cfg.waitsForConnectivity = YES;
    NSOperationQueue *delegateQ = [NSOperationQueue new];
    delegateQ.maxConcurrentOperationCount = 4;
    self.session = [NSURLSession sessionWithConfiguration:cfg delegate:self delegateQueue:delegateQ];

    NSURL *mURL = [NSURL URLWithString:manifestURL];
    if (!mURL) {
        [self finishWithError:[NSError errorWithDomain:@"AoE2Pad" code:1 userInfo:@{NSLocalizedDescriptionKey: @"Invalid manifest URL"}]];
        return;
    }

    [self emitProgress:@"Connecting to asset mirror…" force:YES];

    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        __block NSData *mData = nil;
        __block NSError *mErr = nil;
        dispatch_semaphore_t sem = dispatch_semaphore_create(0);
        NSURLSession *plain = [NSURLSession sessionWithConfiguration:NSURLSessionConfiguration.ephemeralSessionConfiguration];
        [[plain dataTaskWithURL:mURL completionHandler:^(NSData *d, NSURLResponse *r, NSError *e) {
            NSHTTPURLResponse *hr = [r isKindOfClass:NSHTTPURLResponse.class] ? (NSHTTPURLResponse *)r : nil;
            if (!e && hr && hr.statusCode >= 400) {
                e = [NSError errorWithDomain:@"AoE2Pad" code:hr.statusCode
                                    userInfo:@{NSLocalizedDescriptionKey: [NSString stringWithFormat:@"HTTP %ld fetching manifest", (long)hr.statusCode]}];
            }
            mData = d;
            mErr = e;
            dispatch_semaphore_signal(sem);
        }] resume];
        dispatch_semaphore_wait(sem, DISPATCH_TIME_FOREVER);
        [plain finishTasksAndInvalidate];

        if (mErr || !mData) {
            [self finishWithError:mErr ?: [NSError errorWithDomain:@"AoE2Pad" code:2 userInfo:@{NSLocalizedDescriptionKey: @"Empty manifest"}]];
            return;
        }
        NSDictionary *manifest = [NSJSONSerialization JSONObjectWithData:mData options:0 error:&mErr];
        NSArray<NSDictionary *> *shards = [manifest isKindOfClass:NSDictionary.class] ? manifest[@"shards"] : nil;
        if (mErr || !shards.count) {
            [self finishWithError:mErr ?: [NSError errorWithDomain:@"AoE2Pad" code:3 userInfo:@{NSLocalizedDescriptionKey: @"Manifest has no shards"}]];
            return;
        }

        int64_t total = 0;
        NSMutableArray<NSDictionary *> *pending = [NSMutableArray array];
        for (NSDictionary *s in shards) {
            int64_t cb = [s[@"compressed_bytes"] longLongValue];
            total += cb;
            NSString *sid = s[@"id"];
            NSString *marker = [self.markersDir stringByAppendingPathComponent:[sid stringByAppendingString:@".done"]];
            if ([fm fileExistsAtPath:marker]) {
                self.baseCompletedBytes += cb;
                atomic_fetch_add(&_doneShards, 1);
            } else {
                [pending addObject:s];
            }
        }
        self.totalBytes = total;
        self.totalShards = (NSInteger)shards.count;
        self.startTime = NSProcessInfo.processInfo.systemUptime;
        [self emitProgress:[NSString stringWithFormat:@"Streaming %lu shards (4 parallel streams)…", (unsigned long)pending.count] force:YES];

        dispatch_semaphore_t concurrency = dispatch_semaphore_create(4);
        dispatch_group_t group = dispatch_group_create();
        __block NSError *firstErr = nil;

        for (NSDictionary *s in pending) {
            if (atomic_load(&_cancelled)) break;
            dispatch_semaphore_wait(concurrency, DISPATCH_TIME_FOREVER);
            if (atomic_load(&_cancelled) || firstErr) {
                dispatch_semaphore_signal(concurrency);
                break;
            }
            dispatch_group_enter(group);
            dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
                NSString *sid = s[@"id"];
                NSString *relURL = s[@"url"];
                int64_t expBytes = [s[@"compressed_bytes"] longLongValue];
                NSURL *fullURL = [NSURL URLWithString:relURL relativeToURL:mURL].absoluteURL;
                NSError *shardErr = nil;

                for (int attempt = 1; attempt <= 3 && !atomic_load(&_cancelled); attempt++) {
                    AoeShardStream *stream = [[AoeShardStream alloc] initWithDestDir:self.destDir];
                    stream.shardID = sid;
                    stream.shardURL = fullURL.absoluteString;
                    stream.expectedBytes = expBytes;

                    dispatch_semaphore_t doneSem = dispatch_semaphore_create(0);
                    NSURLSessionDataTask *task = [self.session dataTaskWithURL:fullURL];
                    NSNumber *tid = @(task.taskIdentifier);

                    [self.lock lock];
                    self.activeStreams[tid] = stream;
                    self.taskSems[tid] = doneSem;
                    [self.lock unlock];

                    [task resume];
                    dispatch_semaphore_wait(doneSem, DISPATCH_TIME_FOREVER);

                    if (!stream.failed && [stream finish]) {
                        NSString *marker = [self.markersDir stringByAppendingPathComponent:[sid stringByAppendingString:@".done"]];
                        [@"ok" writeToFile:marker atomically:YES encoding:NSUTF8StringEncoding error:nil];
                        atomic_fetch_add(&_doneShards, 1);
                        [self emitProgress:[NSString stringWithFormat:@"Extracted %@ (%ld/%ld)",
                                            sid, (long)atomic_load(&_doneShards), (long)self.totalShards]
                                     force:YES];
                        shardErr = nil;
                        break;
                    } else {
                        // Roll back received byte count for retry.
                        atomic_fetch_sub(&_receivedBytes, stream.receivedBytes);
                        shardErr = [NSError errorWithDomain:@"AoE2Pad" code:10
                                                   userInfo:@{NSLocalizedDescriptionKey: stream.errorMessage ?: @"Stream error"}];
                        AOE_LOG("Shard %s attempt %d failed: %s", sid.UTF8String, attempt, shardErr.localizedDescription.UTF8String);
                        if (attempt < 3) sleep(2);
                    }
                }

                if (shardErr) {
                    [self.lock lock];
                    if (!firstErr) firstErr = shardErr;
                    [self.lock unlock];
                }
                dispatch_semaphore_signal(concurrency);
                dispatch_group_leave(group);
            });
        }

        dispatch_group_wait(group, DISPATCH_TIME_FOREVER);
        if (atomic_load(&_cancelled)) return;
        if (firstErr) {
            [self finishWithError:firstErr];
        } else {
            [fm removeItemAtPath:inProg error:nil];
            [fm removeItemAtPath:self.markersDir error:nil];
            [self emitProgress:@"All game files verified & extracted!" force:YES];
            [self finishWithError:nil];
        }
    });
}

- (void)finishWithError:(NSError *)err {
    [self.session finishTasksAndInvalidate];
    self.session = nil;
    AoeDownloadCompletionBlock cb = self.completionBlock;
    self.completionBlock = nil;
    dispatch_async(dispatch_get_main_queue(), ^{
        UIApplication.sharedApplication.idleTimerDisabled = NO;
        if (cb) cb(err);
    });
}

#pragma mark - NSURLSessionDataDelegate

- (void)URLSession:(NSURLSession *)session
          dataTask:(NSURLSessionDataTask *)dataTask
didReceiveResponse:(NSURLResponse *)response
 completionHandler:(void (^)(NSURLSessionResponseDisposition))completionHandler {
    (void)session;
    NSHTTPURLResponse *hr = [response isKindOfClass:NSHTTPURLResponse.class] ? (NSHTTPURLResponse *)response : nil;
    if (hr && hr.statusCode >= 400) {
        [self.lock lock];
        AoeShardStream *st = self.activeStreams[@(dataTask.taskIdentifier)];
        [self.lock unlock];
        st.failed = YES;
        st.errorMessage = [NSString stringWithFormat:@"HTTP %ld on %@", (long)hr.statusCode, st.shardID];
        completionHandler(NSURLSessionResponseCancel);
        return;
    }
    completionHandler(NSURLSessionResponseAllow);
}

- (void)URLSession:(NSURLSession *)session
          dataTask:(NSURLSessionDataTask *)dataTask
    didReceiveData:(NSData *)data {
    (void)session;
    [self.lock lock];
    AoeShardStream *st = self.activeStreams[@(dataTask.taskIdentifier)];
    [self.lock unlock];
    if (!st || st.failed) return;

    __block BOOL ok = YES;
    [data enumerateByteRangesUsingBlock:^(const void *bytes, NSRange byteRange, BOOL *stop) {
        if (![st feedCompressedBytes:(const uint8_t *)bytes length:byteRange.length]) {
            ok = NO;
            *stop = YES;
        }
    }];
    if (!ok) {
        [dataTask cancel];
        return;
    }
    int64_t n = (int64_t)data.length;
    st.receivedBytes += n;
    atomic_fetch_add(&_receivedBytes, n);
    [self emitProgress:[NSString stringWithFormat:@"Streaming & extracting (%ld/%ld shards)…",
                        (long)atomic_load(&_doneShards), (long)self.totalShards]
                 force:NO];
}

- (void)URLSession:(NSURLSession *)session
              task:(NSURLSessionTask *)task
didCompleteWithError:(NSError *)error {
    (void)session;
    NSNumber *tid = @(task.taskIdentifier);
    [self.lock lock];
    AoeShardStream *st = self.activeStreams[tid];
    dispatch_semaphore_t sem = self.taskSems[tid];
    [self.activeStreams removeObjectForKey:tid];
    [self.taskSems removeObjectForKey:tid];
    [self.lock unlock];

    if (error && st && !st.failed) {
        st.failed = YES;
        st.errorMessage = error.localizedDescription;
    }
    if (sem) dispatch_semaphore_signal(sem);
}

@end
