#import "../Media/GSBatchImport.h"
#import "../Media/GSBatchPlan.h"
#import "../Media/GSExporter.h"
#import "../Media/GSRemote.h"
#import <CommonCrypto/CommonDigest.h>
#include <assert.h>
#include <stdatomic.h>

static NSString *Identity = @"identity-A", *Account = @"a@example.com";
static NSUInteger Queued, Exports, Fetches, MaxFetch, LiveAssets, PeakAssets;
static BOOL FailExport, FailQueue, SwitchDuringExport, CancelDuringExport, Offline;
static NSString *LastDirectory;
// Backlog: report a full queue for this many requests, then an empty one.
static NSUInteger FullBacklogReplies, BacklogRequests;
static BOOL AlbumBatchHeld;
// iCloud: identifier -> how many more exports fail as a stalled download.
static NSMutableDictionary<NSString *, NSNumber *> *ICloudFailures;
static BOOL LastReupload;
static NSArray *LastFiles;
static NSDate *LastDate;
static NSTimeInterval ExpectedDate = 123;
extern NSTimeInterval GSICloudRetryDelay, GSRemoteRetryDelay;
extern NSUInteger GSRemoteRetries, GSRemoteParallel;
// The queue's file states ("name|size|time" -> "uploaded" / "queued"); with RecordQueued,
// each queued file is added as "queued".
static NSMutableDictionary<NSString *, NSString *> *KnownFiles;
static BOOL RecordQueued;
static NSMutableArray<NSString *> *ImportedNames; // First file of each queued item.
static NSUInteger FileStateRequests;
// Downloads running at once, and the most seen; requests per path or link.
static atomic_int ActiveFetches, PeakFetches;
static NSMutableDictionary<NSString *, NSNumber *> *FetchCounts;
// Check with Google for Files: SHA-1s Google has, file keys recorded as uploaded, and a
// reason word every lookup fails with.
static NSSet<NSString *> *GoogleHashes;
static NSMutableSet<NSString *> *RecordedByHash;
static NSString *HashFailure;
static atomic_int HashRequests;
extern NSUInteger GSCheckFilesParallel;
static NSString *SHA1Hex(NSString *text) {
    NSData *data = [text dataUsingEncoding:NSUTF8StringEncoding];
    unsigned char digest[CC_SHA1_DIGEST_LENGTH];
    CC_SHA1(data.bytes, (CC_LONG)data.length, digest);
    NSMutableString *hex = [NSMutableString string];
    for (int i = 0; i < CC_SHA1_DIGEST_LENGTH; i++)
        [hex appendFormat:@"%02x", digest[i]];
    return hex;
}
// Network downloads: url or path -> reply word ("ok", "slow", "hold", or a failure word).
static NSDictionary<NSString *, NSString *> *RemoteBehaviour;
static long long DownloadLimit = -1, LastMax = -2;
static NSMutableArray *FetchRequests;
static atomic_bool CancelRequested;
long long GSRemoteDownloadLimit(void) {
    return DownloadLimit;
}
static NSDictionary *RemoteReply(NSDictionary *request, NSError **error) {
    NSString *op = request[@"op"];
    if ([op isEqual:@"remote_progress"])
        return @{@"active" : @YES, @"done" : @500, @"total" : @1000};
    if ([op isEqual:@"remote_cancel"]) {
        atomic_store(&CancelRequested, YES);
        return @{};
    }
    NSString *dest = request[@"dest"];
    assert([dest hasPrefix:NSTemporaryDirectory()] && [request[@"id"] length] == 36);
    LastMax = [request[@"max"] longLongValue];
    NSString *key = request[@"ref"] ?: request[@"url"] ?: request[@"path"];
    NSUInteger attempt;
    @synchronized(FetchRequests) {
        [FetchRequests addObject:request];
        attempt = [FetchCounts[key] unsignedIntegerValue];
        FetchCounts[key] = @(attempt + 1);
    }
    NSString *how = RemoteBehaviour[key] ?: @"ok";
    if ([how isEqual:@"flaky"]) // The connection drops once.
        how = attempt ? @"ok" : @"unreachable";
    int active = atomic_fetch_add(&ActiveFetches, 1) + 1, peak = atomic_load(&PeakFetches);
    while (active > peak && !atomic_compare_exchange_weak(&PeakFetches, &peak, active))
        ;
    if ([how isEqual:@"slow"])
        [NSThread sleepForTimeInterval:1.2]; // Long enough for a progress poll.
    if ([how isEqual:@"par"]) {
        [NSThread sleepForTimeInterval:0.2];
        how = @"ok";
    }
    atomic_fetch_sub(&ActiveFetches, 1);
    if ([how isEqual:@"hold"]) {
        while (!atomic_load(&CancelRequested))
            [NSThread sleepForTimeInterval:0.02];
        how = @"cancelled";
    }
    if ([how isEqual:@"ok"] || [how isEqual:@"slow"]) {
        NSString *name = [key lastPathComponent];
        assert([@"remote" writeToFile:[dest stringByAppendingPathComponent:name]
                           atomically:YES
                             encoding:NSUTF8StringEncoding
                                error:nil]);
        return @{@"name" : name, @"size" : @6, @"mod" : @456};
    }
    if ([how isEqual:@"live"] || [how isEqual:@"notlive"]) { // A still and its video.
        NSString *name = [key.lastPathComponent stringByAppendingPathExtension:@"HEIC"];
        NSString *video = [how stringByAppendingPathExtension:@"MOV"];
        for (NSString *file in @[ name, video ])
            assert([@"remote" writeToFile:[dest stringByAppendingPathComponent:file]
                               atomically:YES
                                 encoding:NSUTF8StringEncoding
                                    error:nil]);
        return @{@"name" : name, @"size" : @12, @"mod" : @456, @"pair" : video};
    }
    if (error)
        *error = [NSError errorWithDomain:@"Gunshot" code:1 userInfo:@{@"GSCoreError" : how}];
    return nil;
}
@interface PHFetchResult ()
@property (nonatomic, strong) NSArray *items;
@end
@implementation PHFetchResult
- (void)enumerateObjectsUsingBlock:(void (^)(PHAsset *, NSUInteger, BOOL *))block {
    BOOL stop = NO;
    NSUInteger i = 0;
    for (PHAsset *asset in self.items) {
        block(asset, i++, &stop);
        if (stop)
            break;
    }
}
@end
@implementation PHAsset
- (instancetype)init {
    if ((self = [super init])) {
        LiveAssets++;
        PeakAssets = MAX(PeakAssets, LiveAssets);
    }
    return self;
}
- (void)dealloc {
    LiveAssets--;
}
+ (PHFetchResult *)fetchAssetsWithLocalIdentifiers:(NSArray *)ids options:(id)options {
    assert(!NSThread.isMainThread);
    Fetches++;
    MaxFetch = MAX(MaxFetch, ids.count);
    NSMutableArray *items = [NSMutableArray array];
    // PhotoKit need not preserve requested order and may omit inaccessible IDs.
    for (NSString *identifier in ids.reverseObjectEnumerator) {
        if ([identifier isEqual:@"missing"])
            continue;
        PHAsset *asset = [PHAsset new];
        asset.localIdentifier = identifier;
        asset.creationDate = [NSDate dateWithTimeIntervalSince1970:123];
        [items addObject:asset];
    }
    PHFetchResult *result = [PHFetchResult new];
    result.items = items;
    return result;
}
@end
BOOL GSNativeIdentityMatches(NSString *identifier) {
    assert(NSThread.isMainThread);
    return [identifier isEqual:Identity];
}
NSDictionary *GSRequest(NSDictionary *request, NSError **error) {
    assert(!NSThread.isMainThread);
    if (Offline)
        return nil;
    if ([request[@"op"] isEqual:@"accounts"])
        return @{@"selected" : Account};
    if ([request[@"op"] isEqual:@"options"])
        return @{@"quality" : @"original"};
    if ([request[@"op"] isEqual:@"backlog"]) {
        BacklogRequests++;
        if (FullBacklogReplies) {
            FullBacklogReplies--;
            return @{@"items" : @40, @"bytes" : @0};
        }
        return @{@"items" : @0, @"bytes" : @0};
    }
    if ([request[@"op"] isEqual:@"file_states"]) {
        FileStateRequests++;
        NSArray *files = request[@"files"];
        assert([request[@"account"] isEqual:Account] && files.count && files.count <= 200);
        NSMutableArray *states = [NSMutableArray array];
        for (NSDictionary *f in files) {
            assert([f[@"n"] length] && [f[@"s"] longLongValue] > 0 && f[@"t"]);
            NSString *key = [NSString stringWithFormat:@"%@|%@|%@", f[@"n"], f[@"s"], f[@"t"]];
            [states addObject:KnownFiles[key] ?: @""];
        }
        return @{@"states" : states};
    }
    if ([request[@"op"] isEqual:@"remote_hash"]) {
        NSArray *files = request[@"files"];
        assert([request[@"account"] isEqual:Account] && [request[@"hash"] length] == 40 &&
               files.count == 1 && [files[0][@"n"] length] && [files[0][@"s"] longLongValue] > 0 &&
               files[0][@"t"]);
        atomic_fetch_add(&HashRequests, 1);
        if (HashFailure) {
            if (error)
                *error = [NSError errorWithDomain:@"Gunshot"
                                             code:1
                                         userInfo:@{@"GSCoreError" : HashFailure}];
            return nil;
        }
        BOOL found = [GoogleHashes containsObject:request[@"hash"]];
        if (found)
            @synchronized(RecordedByHash) {
                [RecordedByHash
                    addObject:[NSString stringWithFormat:@"%@|%@|%@", files[0][@"n"],
                                                         files[0][@"s"], files[0][@"t"]]];
            }
        return @{@"found" : @(found)};
    }
    if ([request[@"op"] isEqual:@"album_batch"]) {
        AlbumBatchHeld = [request[@"confirm"] boolValue];
        return @{};
    }
    if ([request[@"op"] hasPrefix:@"remote_"])
        return RemoteReply(request, error);
    if ([request[@"op"] isEqual:@"live_pair"]) {
        NSArray *paths = request[@"paths"];
        assert(paths.count == 2);
        for (NSString *p in paths)
            assert([NSFileManager.defaultManager fileExistsAtPath:p]);
        return @{@"live" : @([[paths[1] lastPathComponent] isEqual:@"live.MOV"])};
    }
    assert(NO);
    return nil;
}
BOOL GSExportErrorNeedsICloud(NSError *error) {
    return [error.domain isEqual:NSURLErrorDomain];
}
NSArray *GSExportAssetWithProgress(PHAsset *asset, NSURL *directory, void (^progress)(double),
                                   NSError **error) {
    assert(!NSThread.isMainThread);
    Exports++;
    if ([asset.localIdentifier isEqual:@"dl"] || ICloudFailures[asset.localIdentifier]) {
        assert(progress);
        progress(0.5); // Downloading from iCloud.
    }
    NSInteger left = [ICloudFailures[asset.localIdentifier] integerValue];
    if (left > 0) {
        ICloudFailures[asset.localIdentifier] = @(left - 1);
        if (error)
            *error = [NSError errorWithDomain:NSURLErrorDomain
                                         code:NSURLErrorTimedOut
                                     userInfo:nil];
        return nil;
    }
    LastDirectory = directory.path;
    NSURL *photo = [directory URLByAppendingPathComponent:@"original.heic"];
    [@"original" writeToURL:photo atomically:YES encoding:NSUTF8StringEncoding error:nil];
    if (SwitchDuringExport)
        dispatch_sync(dispatch_get_main_queue(), ^{
            Identity = @"identity-B";
        });
    if (CancelDuringExport)
        dispatch_sync(dispatch_get_main_queue(), ^{
            GSStopBatchImport(YES);
        });
    if (FailExport && [asset.localIdentifier isEqual:@"500"]) {
        if (error)
            *error = [NSError errorWithDomain:@"private filename/token must not escape"
                                         code:7
                                     userInfo:nil];
        return nil;
    }
    if ([asset.localIdentifier isEqual:@"1000"]) {
        NSURL *movie = [directory URLByAppendingPathComponent:@"paired.mov"];
        [@"paired" writeToURL:movie atomically:YES encoding:NSUTF8StringEncoding error:nil];
        return @[ photo, movie ];
    }
    return @[ photo ];
}
NSString *const GSImportErrorDomain = @"Gunshot.Import";
static BOOL NoSpace;
static NSUInteger RefuseCall = NSNotFound, ImportCalls; // Refuse one item by its own reason.
static NSString *RefuseReason;
NSString *GSImportFiles(NSArray *files, NSString *account, NSString *quality, NSDate *date,
                        NSError **error) {
    assert(AlbumBatchHeld);
    if (ImportCalls++ == RefuseCall) {
        if (error)
            *error = [NSError errorWithDomain:GSImportErrorDomain
                                         code:GSImportStepFileInfo
                                     userInfo:@{@"GSCoreError" : RefuseReason}];
        return nil;
    }
    if (NoSpace) {
        if (error)
            *error = [NSError errorWithDomain:GSImportErrorDomain
                                         code:GSImportStepAppend
                                     userInfo:@{@"GSCoreError" : @"no_space"}];
        return nil;
    }
    assert(!NSThread.isMainThread && [account isEqual:@"a@example.com"] &&
           [quality isEqual:@"original"]);
    assert(date.timeIntervalSince1970 == ExpectedDate);
    LastFiles = [files copy];
    LastDate = date;
    if (FailQueue)
        return nil;
    Queued++;
    [ImportedNames addObject:[files[0] lastPathComponent]];
    if (RecordQueued)
        for (NSURL *file in files) {
            NSNumber *size = [NSFileManager.defaultManager attributesOfItemAtPath:file.path
                                                                            error:nil][NSFileSize];
            KnownFiles[[NSString stringWithFormat:@"%@|%@|%lld", file.lastPathComponent, size,
                                                  (long long)date.timeIntervalSince1970]] =
                @"queued";
        }
    for (NSURL *file in files)
        assert([NSFileManager.defaultManager fileExistsAtPath:file.path]);
    return @"job";
}
NSString *GSImportFilesForAsset(NSArray *files, NSString *account, NSString *quality, NSDate *date,
                                NSString *asset, NSError **error) {
    LastReupload = NO;
    return GSImportFiles(files, account, quality, date, error);
}
NSString *GSImportFilesWithOptions(NSArray *files, NSString *account, NSString *quality,
                                   NSDate *date, NSString *asset, NSDictionary *options,
                                   NSError **error) {
    assert([options[@"reupload"] boolValue]);
    NSString *job = GSImportFiles(files, account, quality, date, error);
    LastReupload = YES;
    return job;
}
static NSMutableArray<NSDictionary *> *Snapshots;
static NSDictionary *RunWith(NSArray *ids, NSDictionary *options) {
    __block NSDictionary *done = nil;
    BOOL started = GSStartBatchImportWithOptions(
        ids.count, @"picker", YES, GSPhotoIdentifierProvider(ids), @"a@example.com", @"identity-A",
        options,
        ^(NSDictionary *state) {
            assert(NSThread.isMainThread);
            [Snapshots addObject:state];
        },
        ^(NSDictionary *state) {
            assert(NSThread.isMainThread);
            done = state;
        });
    assert(started);
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:30];
    while (!done && deadline.timeIntervalSinceNow > 0)
        [NSRunLoop.currentRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.001]];
    assert(done && ![done[@"active"] boolValue]);
    return done;
}
static NSDictionary *RunFiles(NSArray *items) {
    __block NSDictionary *done = nil;
    assert(GSStartBatchImport(
        items.count, @"picker", NO,
        ^id(NSUInteger i) {
            return items[i];
        },
        @"a@example.com", @"identity-A", nil,
        ^(NSDictionary *state) {
            done = state;
        }));
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:30];
    while (!done && deadline.timeIntervalSinceNow > 0)
        [NSRunLoop.currentRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.001]];
    assert(done && ![done[@"active"] boolValue]);
    return done;
}
static NSDictionary *RunItems(NSArray *items, NSDictionary *options) {
    __block NSDictionary *done = nil;
    assert(GSStartBatchImportWithOptions(
        items.count, @"share", NO,
        ^id(NSUInteger i) {
            return items[i];
        },
        @"a@example.com", @"identity-A", options, nil,
        ^(NSDictionary *state) {
            done = state;
        }));
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:30];
    while (!done && deadline.timeIntervalSinceNow > 0)
        [NSRunLoop.currentRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.001]];
    assert(done && ![done[@"active"] boolValue]);
    return done;
}
// Starts a batch, stops it once fetches have reached count, and waits for it to end.
static NSDictionary *RunAndStop(NSArray *items, NSDictionary *options, NSUInteger fetches) {
    __block NSDictionary *done = nil;
    assert(GSStartBatchImportWithOptions(
        items.count, @"share", NO,
        ^id(NSUInteger i) {
            return items[i];
        },
        @"a@example.com", @"identity-A", options, nil,
        ^(NSDictionary *state) {
            done = state;
        }));
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:30];
    while (FetchRequests.count < fetches && deadline.timeIntervalSinceNow > 0)
        [NSRunLoop.currentRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.001]];
    GSStopBatchImport(NO);
    while (!done && deadline.timeIntervalSinceNow > 0)
        [NSRunLoop.currentRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.001]];
    assert(done && ![done[@"active"] boolValue]);
    return done;
}
static NSDictionary *Run(NSArray *ids) {
    __block NSDictionary *done = nil;
    BOOL started = GSStartBatchImport(ids.count, @"picker", YES, GSPhotoIdentifierProvider(ids),
                                      @"a@example.com", @"identity-A", nil, ^(NSDictionary *state) {
                                          assert(NSThread.isMainThread);
                                          done = state;
                                      });
    assert(started);
    assert(!GSStartBatchImport(
        1, @"picker", YES,
        ^id(NSUInteger i) {
            return nil;
        },
        @"a@example.com", nil, nil, nil));
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:30];
    while (!done && deadline.timeIntervalSinceNow > 0)
        [NSRunLoop.currentRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.001]];
    assert(done && ![done[@"active"] boolValue] && !AlbumBatchHeld);
    if (LastDirectory)
        assert(![NSFileManager.defaultManager fileExistsAtPath:LastDirectory]);
    return done;
}
int main(void) {
    @autoreleasepool {
        KnownFiles = [NSMutableDictionary dictionary];
        ImportedNames = [NSMutableArray array];
        FetchCounts = [NSMutableDictionary dictionary];
        NSURL *planFolder =
            [NSURL fileURLWithPath:[NSTemporaryDirectory()
                                       stringByAppendingPathComponent:NSUUID.UUID.UUIDString]];
        [NSFileManager.defaultManager createDirectoryAtURL:planFolder
                               withIntermediateDirectories:YES
                                                attributes:nil
                                                     error:nil];
        GSBatchPlanUseFolder(planFolder);
        GSRemoteUseTestStorage([planFolder URLByAppendingPathComponent:@"servers.plist"]);
        GSRemoteRetryDelay = 0.01;
        NSMutableArray *ids = [NSMutableArray array];
        for (NSUInteger i = 0; i < 2000; i++)
            [ids addObject:[NSString stringWithFormat:@"%lu", (unsigned long)i]];
        ids[99] = @"missing";
        ids[777] = NSNull.null;
        FailExport = YES;
        NSDictionary *result = Run(ids);
        assert(Queued == 1997 && [result[@"queued"] unsignedIntegerValue] == 1997 &&
               [result[@"failed"] unsignedIntegerValue] == 3 &&
               [result[@"remaining"] unsignedIntegerValue] == 0);
        assert(Fetches == 32 && MaxFetch <= 64 && PeakAssets <= 128);
        assert([result[@"stage"] isEqual:@"finished"] && ![result[@"stopReason"] length]);
        NSString *json = [[NSString alloc]
            initWithData:[NSJSONSerialization dataWithJSONObject:result options:0 error:nil]
                encoding:NSUTF8StringEncoding];
        assert(![json containsString:@"identity-A"] && ![json containsString:@"example.com"] &&
               ![json containsString:@"original.heic"] &&
               ![json containsString:@"private filename"]);
        FailExport = NO;
        FailQueue = YES;
        NSUInteger before = Queued;
        result = Run(@[ @"0", @"1" ]);
        assert(Queued == before && [result[@"stopReason"] isEqual:@"queue_rejected"] &&
               [result[@"remaining"] intValue] == 2);
        FailQueue = NO;
        // A full disk stops the batch as a storage problem, with the failed step.
        NoSpace = YES;
        result = Run(@[ @"0", @"1" ]);
        assert(Queued == before && [result[@"stopReason"] isEqual:@"local_storage"] &&
               [result[@"rejectStep"] integerValue] == GSImportStepAppend &&
               [result[@"rejectReason"] isEqual:@"no_space"]);
        NoSpace = NO;
        // An empty file or an item the queue refuses fails alone; the rest still queue.
        for (NSString *why in @[ @"empty_file", @"invalid_request" ]) {
            RefuseReason = why;
            ImportCalls = 0;
            RefuseCall = 1;
            result = Run(@[ @"0", @"1", @"2" ]);
            assert(Queued == before + 2 && [result[@"stage"] isEqual:@"finished"] &&
                   ![result[@"stopReason"] length] && [result[@"queued"] intValue] == 2 &&
                   [result[@"failed"] intValue] == 1 && [result[@"remaining"] intValue] == 0 &&
                   [result[@"failureCodes"][why] intValue] == 1 && !result[@"rejectStep"]);
            before = Queued;
        }
        RefuseCall = NSNotFound;
        SwitchDuringExport = YES;
        result = Run(@[ @"0", @"1" ]);
        assert(Queued == before && [result[@"stopReason"] isEqual:@"account_changed"]);
        SwitchDuringExport = NO;
        Identity = @"identity-A";
        CancelDuringExport = YES;
        result = Run(@[ @"0", @"1" ]);
        assert(Queued == before && [result[@"stopReason"] isEqual:@"background_expired"]);
        CancelDuringExport = NO;
        Offline = YES;
        result = Run(@[ @"0" ]);
        assert([result[@"stopReason"] isEqual:@"service_unavailable"]);
        Offline = NO;
        result = Run(@[ @"0", @"1" ]);
        assert(Queued == before + 2 && [result[@"queued"] intValue] == 2);
        // A full queue makes the batch wait instead of copying more originals.
        FullBacklogReplies = 2;
        BacklogRequests = 0;
        NSDate *started = NSDate.date;
        result = Run(@[ @"0" ]);
        assert(Queued == before + 3 && BacklogRequests >= 3 && -started.timeIntervalSinceNow >= 2 &&
               ![result[@"waiting"] boolValue]);
        before = Queued;
        // iCloud: a download that fails is tried again after the rest of the batch.
        GSICloudRetryDelay = 0.1;
        Snapshots = [NSMutableArray array];
        ICloudFailures = [@{@"1" : @1} mutableCopy];
        NSUInteger exports = Exports;
        result = RunWith(@[ @"0", @"1", @"2" ], nil);
        assert(Queued == before + 3 && Exports == exports + 4);
        assert([result[@"queued"] intValue] == 3 && [result[@"failed"] intValue] == 0 &&
               ![result[@"failureCodes"][@"icloud_download"] intValue] &&
               [result[@"remaining"] intValue] == 0 && [result[@"stage"] isEqual:@"finished"] &&
               !result[@"retrying"] && [result[@"downloaded"] intValue] == 1);
        BOOL sawDownload = NO, sawRetry = NO;
        for (NSDictionary *snapshot in Snapshots) {
            sawDownload |= [snapshot[@"stage"] isEqual:@"downloading"] &&
                           [snapshot[@"download"] doubleValue] == 0.5;
            sawRetry |= [snapshot[@"retrying"] intValue] == 1;
        }
        assert(sawDownload && sawRetry);
        before = Queued;
        // Still failing on the retry: one failed item, counted once, as an iCloud failure.
        ICloudFailures = [@{@"1" : @2} mutableCopy];
        result = RunWith(@[ @"0", @"1", @"2" ], nil);
        assert(Queued == before + 2 && [result[@"queued"] intValue] == 2 &&
               [result[@"failed"] intValue] == 1 && [result[@"processed"] intValue] == 3 &&
               [result[@"failureCodes"][@"icloud_download"] intValue] == 1 &&
               [result[@"failureCodes"] count] == 1 && [result[@"stage"] isEqual:@"finished"]);
        // Other export failures are not retried.
        ICloudFailures = nil;
        FailExport = YES;
        exports = Exports;
        result = RunWith(@[ @"499", @"500" ], nil);
        assert(Exports == exports + 2 && [result[@"failureCodes"][@"export_failed"] intValue] == 1);
        FailExport = NO;
        // Re-upload asks the queue not to treat a completed upload as a duplicate.
        RunWith(@[ @"0" ], @{@"reupload" : @YES});
        assert(LastReupload);
        Run(@[ @"0" ]);
        assert(!LastReupload);
        // Files: a Live Photo pair travels as one item with its sidecar date.
        NSString *root =
            [NSTemporaryDirectory() stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
        [NSFileManager.defaultManager createDirectoryAtPath:root
                                withIntermediateDirectories:YES
                                                 attributes:nil
                                                      error:nil];
        NSURL *still = [NSURL fileURLWithPath:[root stringByAppendingPathComponent:@"IMG_1.HEIC"]],
              *video = [NSURL fileURLWithPath:[root stringByAppendingPathComponent:@"IMG_1.MOV"]],
              *single = [NSURL fileURLWithPath:[root stringByAppendingPathComponent:@"clip.mp4"]];
        for (NSURL *url in @[ still, video, single ])
            assert([@"x" writeToURL:url atomically:YES encoding:NSUTF8StringEncoding error:nil]);
        NSDate *stamp = [NSDate dateWithTimeIntervalSince1970:123];
        [NSFileManager.defaultManager setAttributes:@{NSFileModificationDate : stamp}
                                       ofItemAtPath:single.path
                                              error:nil];
        GSFileItem *pair = [GSFileItem new];
        pair.files = @[ still, video ];
        pair.date = [NSDate dateWithTimeIntervalSince1970:456];
        before = Queued;
        ExpectedDate = 456;
        result = RunFiles(@[ pair ]);
        assert(Queued == before + 1 && [LastFiles isEqual:(@[ still, video ])] &&
               LastDate.timeIntervalSince1970 == 456);
        // A plain file (as before) uses its modification date.
        ExpectedDate = 123;
        result = RunFiles(@[ single ]);
        assert(Queued == before + 2 && [LastFiles isEqual:@[ single ]]);
        // A missing part fails that item only.
        GSFileItem *broken = [GSFileItem new];
        broken.files =
            @[ single, [NSURL fileURLWithPath:[root stringByAppendingPathComponent:@"gone.MOV"]] ];
        result = RunFiles(@[ broken, single ]);
        assert(Queued == before + 3 && [result[@"failureCodes"][@"export_failed"] intValue] == 1 &&
               [result[@"queued"] intValue] == 1);
        [NSFileManager.defaultManager removeItemAtPath:root error:nil];
        // Links and server files: downloaded by the core, queued like files.
        FetchRequests = [NSMutableArray array];
        GSRemoteItem * (^link)(NSString *) = ^GSRemoteItem *(NSString *url) {
            GSRemoteItem *item = [GSRemoteItem new];
            item.url = url;
            return item;
        };
        GSRemoteItem * (^file)(NSString *, long long) =
            ^GSRemoteItem *(NSString *path, long long size) {
                GSRemoteItem *item = [GSRemoteItem new];
                item.server = @{@"kind" : @"smb", @"host" : @"nas", @"password" : @"pw"};
                item.path = path;
                item.size = size;
                item.date = [NSDate dateWithTimeIntervalSince1970:123];
                return item;
            };
        RemoteBehaviour = @{
            @"https://a/page" : @"not_media",
            @"https://a/folder" : @"unsupported_link",
            @"https://a/private.jpg" : @"auth_failed",
            @"https://a/gone.jpg" : @"not_found",
            @"https://a/broken.jpg" : @"timeout",
            @"https://a/slow.mov" : @"slow"
        };
        before = Queued;
        ExpectedDate = 456; // From the download's Last-Modified.
        Snapshots = [NSMutableArray array];
        __block NSDictionary *done = nil;
        NSArray *links = @[
            link(@"https://a/1.jpg"), link(@"https://a/page"), link(@"https://a/folder"),
            link(@"https://a/private.jpg"), link(@"https://a/gone.jpg"),
            link(@"https://a/broken.jpg"), link(@"https://a/slow.mov")
        ];
        assert(GSStartBatchImport(
            links.count, @"share", NO,
            ^id(NSUInteger i) {
                return links[i];
            },
            @"a@example.com", @"identity-A",
            ^(NSDictionary *state) {
                [Snapshots addObject:state];
            },
            ^(NSDictionary *state) {
                done = state;
            }));
        NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:30];
        while (!done && deadline.timeIntervalSinceNow > 0)
            [NSRunLoop.currentRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.01]];
        result = done;
        // A bad link fails alone; the rest keep going.
        assert(Queued == before + 2 && [result[@"queued"] intValue] == 2 &&
               [result[@"failed"] intValue] == 5 && [result[@"stage"] isEqual:@"finished"]);
        NSDictionary *codes = result[@"failureCodes"];
        assert([codes isEqual:(@{
                          @"not_media" : @1,
                          @"unsupported_link" : @1,
                          @"link_private" : @1,
                          @"remote_not_found" : @1,
                          @"download_failed" : @1
                      })]);
        assert([[LastFiles[0] lastPathComponent] isEqual:@"slow.mov"] && LastMax == 0);
        BOOL sawFetch = NO;
        for (NSDictionary *snapshot in Snapshots)
            sawFetch |= [snapshot[@"stage"] isEqual:@"fetching"] &&
                        [snapshot[@"download"] doubleValue] == 0.5 &&
                        [snapshot[@"downloadBytes"] intValue] == 500;
        assert(sawFetch);
        // Server files use the listing's date; a refused sign-in stops the batch at once.
        RemoteBehaviour = @{@"/Photos/b.jpg" : @"auth_failed"};
        ExpectedDate = 123;
        before = Queued;
        DownloadLimit = 1000;
        result = RunFiles(@[
            file(@"/Photos/a.jpg", 10), file(@"/Photos/b.jpg", 10), file(@"/Photos/c.jpg", 10)
        ]);
        assert(Queued == before + 1 && [result[@"stopReason"] isEqual:@"remote_auth"] &&
               [result[@"remaining"] intValue] == 2 && LastMax == 1000);
        NSDictionary *sent = nil;
        for (NSDictionary *request in FetchRequests)
            if ([request[@"path"] isEqual:@"/Photos/b.jpg"])
                sent = request;
        assert([sent[@"remote"][@"password"] isEqual:@"pw"] && !sent[@"url"]);
        // A lost connection is tried again before the batch stops.
        RemoteBehaviour = @{@"/Photos/a.jpg" : @"unreachable"};
        [FetchCounts removeAllObjects];
        result = RunFiles(@[ file(@"/Photos/a.jpg", 10) ]);
        assert([result[@"stopReason"] isEqual:@"remote_unavailable"] &&
               [FetchCounts[@"/Photos/a.jpg"] unsignedIntegerValue] == 1 + GSRemoteRetries);
        RemoteBehaviour = @{@"/Photos/a.jpg" : @"flaky"};
        [FetchCounts removeAllObjects];
        before = Queued;
        result = RunFiles(@[ file(@"/Photos/a.jpg", 10) ]);
        assert(Queued == before + 1 && [result[@"queued"] intValue] == 1 &&
               ![result[@"failed"] intValue] && [FetchCounts[@"/Photos/a.jpg"] intValue] == 2);
        RemoteBehaviour = @{@"/Photos/a.jpg" : @"connection_refused"};
        result = RunFiles(@[ file(@"/Photos/a.jpg", 10), file(@"/Photos/b.jpg", 10) ]);
        assert([result[@"stopReason"] isEqual:@"remote_unavailable"] &&
               [result[@"remaining"] intValue] == 2);
        // Album items: the link and each item's ref. A Live Photo's video joins its still
        // only when the queue confirms they belong together.
        GSRemoteItem * (^albumItem)(NSString *) = ^GSRemoteItem *(NSString *ref) {
            GSRemoteItem *item = [GSRemoteItem new];
            item.url = @"https://share.icloud.com/photos/0abcdefghijk";
            item.ref = ref;
            item.date = [NSDate dateWithTimeIntervalSince1970:789];
            return item;
        };
        RemoteBehaviour = @{@"M1" : @"live", @"M2" : @"notlive"};
        ExpectedDate = 789; // From the album's listing.
        before = Queued;
        result = RunFiles(@[ albumItem(@"M1") ]);
        NSDictionary *albumSent = FetchRequests.lastObject;
        assert(Queued == before + 1 && [albumSent[@"ref"] isEqual:@"M1"] &&
               [albumSent[@"url"] isEqual:@"https://share.icloud.com/photos/0abcdefghijk"]);
        assert(LastFiles.count == 2 && [[LastFiles[0] lastPathComponent] isEqual:@"M1.HEIC"] &&
               [[LastFiles[1] lastPathComponent] isEqual:@"live.MOV"]);
        result = RunFiles(@[ albumItem(@"M2"), albumItem(@"M3") ]);
        assert(Queued == before + 3 && [[LastFiles[0] lastPathComponent] isEqual:@"M3"]);
        result = RunFiles(@[ albumItem(@"M2") ]);
        assert(Queued == before + 4 && LastFiles.count == 1 &&
               [[LastFiles[0] lastPathComponent] isEqual:@"M2.HEIC"]);
        ExpectedDate = 123;
        // No room: the batch stops before downloading (a file larger than the room, or none).
        NSUInteger fetches = FetchRequests.count;
        result = RunFiles(@[ file(@"/Photos/big.mov", 5000) ]);
        assert([result[@"stopReason"] isEqual:@"local_storage"] && FetchRequests.count == fetches);
        DownloadLimit = 0;
        result = RunFiles(@[ link(@"https://a/1.jpg") ]);
        assert([result[@"stopReason"] isEqual:@"local_storage"] && FetchRequests.count == fetches);
        DownloadLimit = -1;
        // Stopping the batch cancels a running download.
        RemoteBehaviour = @{@"https://a/hold.mov" : @"hold"};
        done = nil;
        assert(GSStartBatchImport(
            1, @"share", NO,
            ^id(NSUInteger i) {
                return link(@"https://a/hold.mov");
            },
            @"a@example.com", @"identity-A", nil,
            ^(NSDictionary *state) {
                done = state;
            }));
        [NSRunLoop.currentRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.3]];
        GSStopBatchImport(NO);
        deadline = [NSDate dateWithTimeIntervalSinceNow:10];
        while (!done && deadline.timeIntervalSinceNow > 0)
            [NSRunLoop.currentRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.01]];
        assert(done && atomic_load(&CancelRequested) && [done[@"stopReason"] isEqual:@"cancelled"]);
        atomic_store(&CancelRequested, NO);
        // Files the queue already has (uploaded or queued) are skipped before downloading.
        // Server files say their name, size and listing date; Files items their name,
        // size and the date they are queued with.
        GSRemoteItem * (^server)(NSString *) = ^GSRemoteItem *(NSString *path) {
            GSRemoteItem *item = file(path, 6); // The fake download is 6 bytes.
            item.serverID = @"server-1";
            return item;
        };
        RemoteBehaviour = @{};
        [FetchCounts removeAllObjects];
        KnownFiles[@"b.jpg|6|123"] = @"uploaded";
        KnownFiles[@"c.jpg|6|123"] = @"queued";
        KnownFiles[@"d.jpg|6|123"] = @"failed"; // In Problems: downloaded again (a retry).
        before = Queued;
        result = RunItems(
            @[ server(@"/P/a.jpg"), server(@"/P/b.jpg"), server(@"/P/c.jpg"), server(@"/P/d.jpg") ],
            nil);
        assert(Queued == before + 2 && [result[@"queued"] intValue] == 2 &&
               [result[@"skipped"] intValue] == 2 && [result[@"remaining"] intValue] == 0 &&
               !FetchCounts[@"/P/b.jpg"] && !FetchCounts[@"/P/c.jpg"] &&
               [FetchCounts[@"/P/d.jpg"] intValue] == 1);
        NSArray * (^statesOf)(NSArray *) = ^NSArray *(NSArray *items) {
            __block NSArray *found = nil;
            dispatch_semaphore_t done = dispatch_semaphore_create(0);
            dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
                found = GSFileStatesForItems(items, Account);
                dispatch_semaphore_signal(done);
            });
            dispatch_semaphore_wait(done, DISPATCH_TIME_FOREVER);
            return found;
        };
        NSArray *states = statesOf(@[
            server(@"/P/a.jpg"), server(@"/P/b.jpg"), server(@"/P/d.jpg"), link(@"https://a/x")
        ]);
        assert([states isEqual:(@[ @"", @"uploaded", @"failed", @"unknown" ])]);
        GSRemoteItem *undated = server(@"/P/b.jpg");
        undated.date = nil; // Not known without the listing's date: downloaded.
        assert([statesOf(@[ undated ]) isEqual:@[ @"unknown" ]]);
        // Many files: requests stay at 200 files or fewer (asserted by the fake).
        NSMutableArray *lots = [NSMutableArray array];
        for (int i = 0; i < 450; i++)
            [lots addObject:server([NSString stringWithFormat:@"/P/%@%d.jpg",
                                                              [@"" stringByPaddingToLength:200
                                                                                withString:@"n"
                                                                           startingAtIndex:0],
                                                              i])];
        FileStateRequests = 0;
        assert(statesOf(lots).count == 450 && FileStateRequests >= 3);
        NSString *folder =
            [NSTemporaryDirectory() stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
        [NSFileManager.defaultManager
                  createDirectoryAtPath:[folder stringByAppendingPathComponent:@"sub"]
            withIntermediateDirectories:YES
                             attributes:nil
                                  error:nil];
        NSMutableArray<GSFileItem *> *drive = [NSMutableArray array];
        for (NSString *name in @[ @"sub/one.jpg", @"two.jpg", @"three.jpg" ]) {
            NSURL *url = [NSURL fileURLWithPath:[folder stringByAppendingPathComponent:name]];
            assert([@"drive" writeToURL:url
                             atomically:YES
                               encoding:NSUTF8StringEncoding
                                  error:nil]);
            [NSFileManager.defaultManager
                setAttributes:@{NSFileModificationDate : [NSDate dateWithTimeIntervalSince1970:123]}
                 ofItemAtPath:url.path
                        error:nil];
            GSFileItem *item = [GSFileItem new];
            item.files = @[ url ];
            [drive addObject:item];
        }
        KnownFiles[@"two.jpg|5|123"] = @"uploaded";
        before = Queued;
        result = RunItems(drive, nil);
        assert(Queued == before + 2 && [result[@"skipped"] intValue] == 1 &&
               [[LastFiles[0] lastPathComponent] isEqual:@"three.jpg"]);
        // Server files download a few at a time, and are queued in order.
        NSMutableArray *many = [NSMutableArray array], *order = [NSMutableArray array];
        NSMutableDictionary *behaviour = [NSMutableDictionary dictionary];
        for (int i = 0; i < 8; i++) {
            NSString *path = [NSString stringWithFormat:@"/P/par%d.jpg", i];
            [many addObject:server(path)];
            [order addObject:path.lastPathComponent];
            behaviour[path] = @"par"; // Each download takes 0.2 s.
        }
        RemoteBehaviour = behaviour;
        atomic_store(&PeakFetches, 0);
        [ImportedNames removeAllObjects];
        result = RunItems(many, nil);
        assert([result[@"queued"] intValue] == 8 && [ImportedNames isEqual:order] &&
               atomic_load(&PeakFetches) >= 2 &&
               atomic_load(&PeakFetches) <= (int)GSRemoteParallel);
        // Downloads waiting to be queued stay within the room for downloads: 25 bytes
        // leave room for two 10-byte files at a time.
        [many removeAllObjects];
        for (int i = 0; i < 6; i++) {
            GSRemoteItem *item = server([NSString stringWithFormat:@"/P/par%d.jpg", i]);
            item.size = 10;
            [many addObject:item];
        }
        DownloadLimit = 25;
        atomic_store(&PeakFetches, 0);
        result = RunItems(many, nil);
        assert([result[@"queued"] intValue] == 6 && atomic_load(&PeakFetches) == 2 &&
               LastMax == 25);
        DownloadLimit = -1;
        // One at a time when asked.
        GSRemoteParallel = 1;
        atomic_store(&PeakFetches, 0);
        result = RunItems(@[ server(@"/P/par0.jpg"), server(@"/P/par1.jpg") ], nil);
        assert([result[@"queued"] intValue] == 2 && atomic_load(&PeakFetches) == 1);
        GSRemoteParallel = 3;
        // Stopping cancels the downloads ahead and removes their files.
        RemoteBehaviour = @{@"/P/h1.jpg" : @"hold", @"/P/h2.jpg" : @"hold"};
        NSUInteger requestsBefore = FetchRequests.count;
        result = RunAndStop(@[ server(@"/P/h0.jpg"), server(@"/P/h1.jpg"), server(@"/P/h2.jpg") ],
                            nil, requestsBefore + 3);
        atomic_store(&CancelRequested, NO);
        assert([result[@"stopReason"] isEqual:@"cancelled"]);
        for (NSUInteger i = requestsBefore; i < FetchRequests.count; i++)
            assert(![NSFileManager.defaultManager fileExistsAtPath:FetchRequests[i][@"dest"]]);
        // A stopped batch resumes where it stopped. Server files: the queue knows the
        // queued ones; links: the saved progress does.
        NSString *serverID =
            GSSaveServer(@{@"kind" : @"smb", @"host" : @"nas", @"name" : @"NAS"}, @"pw");
        assert(serverID.length && !GSStoppedBatch());
        NSMutableArray *planned = [NSMutableArray array];
        for (int i = 0; i < 5; i++) {
            GSRemoteItem *item = server([NSString stringWithFormat:@"/R/r%d.jpg", i]);
            item.serverID = serverID;
            [planned addObject:item];
        }
        for (int i = 0; i < 3; i++) {
            GSRemoteItem *item = link([NSString stringWithFormat:@"https://a/l%d.jpg", i]);
            item.date = [NSDate dateWithTimeIntervalSince1970:123];
            [planned addObject:item];
        }
        RecordQueued = YES;
        RemoteBehaviour = @{@"https://a/l1.jpg" : @"hold"};
        GSBatchPlan *plan = [GSBatchPlan planWithItems:planned title:@"NAS · /R" roots:nil];
        assert(plan);
        // Stopped while the second link downloads: 5 server files and a link are queued.
        result = RunAndStop(planned, @{@"plan" : plan}, FetchRequests.count + 7);
        atomic_store(&CancelRequested, NO);
        assert([result[@"stopReason"] isEqual:@"cancelled"] && [result[@"queued"] intValue] == 6);
        NSDictionary *stopped = GSStoppedBatch();
        assert([stopped[@"title"] isEqual:@"NAS · /R"] && [stopped[@"account"] isEqual:Account] &&
               [stopped[@"total"] intValue] == 8 && [stopped[@"left"] intValue] == 2);
        NSString *why = nil;
        GSBatchPlan *loaded = GSLoadStoppedBatch(&why);
        assert(loaded && !why && loaded.items.count == 8 && [loaded.title isEqual:@"NAS · /R"]);
        GSRemoteItem *first = loaded.items[0], *lastLink = loaded.items[7];
        assert([first.path isEqual:@"/R/r0.jpg"] && [first.server[@"password"] isEqual:@"pw"] &&
               [first.serverID isEqual:serverID] && first.size == 6 &&
               first.date.timeIntervalSince1970 == 123 && !first.url &&
               [lastLink.url isEqual:@"https://a/l2.jpg"] &&
               lastLink.date.timeIntervalSince1970 == 123);
        RemoteBehaviour = @{};
        [FetchCounts removeAllObjects];
        result = RunItems(loaded.items, @{@"plan" : loaded});
        assert(![result[@"stopReason"] length] && [result[@"skipped"] intValue] == 6 &&
               [result[@"queued"] intValue] == 2 && FetchCounts.count == 2 &&
               [FetchCounts[@"https://a/l1.jpg"] intValue] == 1 &&
               [FetchCounts[@"https://a/l2.jpg"] intValue] == 1);
        assert(!GSStoppedBatch()); // Finished: nothing left to resume.
        RecordQueued = NO;
        // A batch with failures stays resumable; a removed server cannot resume.
        RemoteBehaviour = @{@"https://a/gone.jpg" : @"not_found"};
        GSRemoteItem *gone = link(@"https://a/gone.jpg");
        plan = [GSBatchPlan planWithItems:@[ planned[0], gone ] title:@"NAS · /R" roots:nil];
        result = RunItems(plan.items, @{@"plan" : plan});
        assert([result[@"failed"] intValue] == 1 && [result[@"skipped"] intValue] == 1 &&
               [GSStoppedBatch()[@"left"] intValue] == 1);
        GSDeleteServer(serverID);
        why = nil;
        assert(!GSLoadStoppedBatch(&why) && [why isEqual:@"server_removed"]);
        GSDiscardStoppedBatch();
        assert(!GSStoppedBatch());
        // A server file without its saved server cannot be saved.
        assert(![GSBatchPlan planWithItems:@[ file(@"/P/x.jpg", 6) ] title:@"" roots:nil]);
        // Files: the picked folder is saved as a bookmark, with the files inside it.
        // The app closing right after the batch starts leaves all three to do.
        NSURL *picked = [NSURL fileURLWithPath:folder];
        plan = [GSBatchPlan planWithItems:drive title:@"Files" roots:@[ picked ]];
        assert(plan && [plan beginForAccount:Account]);
        assert([GSStoppedBatch()[@"left"] intValue] == 3);
        loaded = GSLoadStoppedBatch(&why);
        assert(loaded.items.count == 3);
        for (NSUInteger i = 0; i < 3; i++) {
            NSURL *want = [drive[i] files][0], *got = [loaded.items[i] files][0];
            assert([got.URLByResolvingSymlinksInPath.path
                isEqual:want.URLByResolvingSymlinksInPath.path]);
        }
        KnownFiles[@"three.jpg|5|123"] = @"uploaded";
        [ImportedNames removeAllObjects];
        result = RunItems(loaded.items, @{@"plan" : loaded});
        for (NSURL *root in loaded.roots)
            [root stopAccessingSecurityScopedResource];
        assert([ImportedNames isEqual:@[ @"one.jpg" ]] && [result[@"skipped"] intValue] == 2 &&
               !GSStoppedBatch());
        // A folder that is gone: the items still to upload cannot be opened.
        plan = [GSBatchPlan planWithItems:drive title:@"Files" roots:@[ picked ]];
        assert([plan beginForAccount:Account]);
        [NSFileManager.defaultManager removeItemAtPath:folder error:nil];
        why = nil;
        assert(!GSLoadStoppedBatch(&why) && [why isEqual:@"files_unavailable"]);
        GSDiscardStoppedBatch();
        // A file outside the picked folders cannot be saved.
        assert(![GSBatchPlan planWithItems:drive title:@"Files" roots:@[]]);
        // Check with Google for Files: each file is read here and looked up by its SHA-1;
        // an item is found when Google has all its files, and each file found is recorded.
        NSString *checkFolder =
            [NSTemporaryDirectory() stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
        [NSFileManager.defaultManager createDirectoryAtPath:checkFolder
                                withIntermediateDirectories:YES
                                                 attributes:nil
                                                      error:nil];
        NSURL * (^write)(NSString *, NSString *) = ^NSURL *(NSString *name, NSString *text) {
            NSURL *url = [NSURL fileURLWithPath:[checkFolder stringByAppendingPathComponent:name]];
            assert([text writeToURL:url atomically:YES encoding:NSUTF8StringEncoding error:nil]);
            [NSFileManager.defaultManager
                setAttributes:@{NSFileModificationDate : [NSDate dateWithTimeIntervalSince1970:300]}
                 ofItemAtPath:url.path
                        error:nil];
            return url;
        };
        GSFileItem * (^fileItem)(NSArray *, NSDate *) = ^GSFileItem *(NSArray *urls, NSDate *date) {
            GSFileItem *item = [GSFileItem new];
            item.files = urls;
            item.date = date;
            return item;
        };
        NSArray *checkItems = @[
            fileItem(@[ write(@"a.jpg", @"alpha") ], nil),
            fileItem(@[ write(@"b.jpg", @"bravo") ], nil),
            fileItem(@[ write(@"c.HEIC", @"c1"), write(@"c.MOV", @"c2") ],
                     [NSDate dateWithTimeIntervalSince1970:500.6]),
            fileItem(@[ write(@"d.HEIC", @"d1"), write(@"d.MOV", @"d2") ], nil),
            fileItem(@[ write(@"e.jpg", @"") ], nil), // Empty: nothing to check.
            fileItem(@[ [NSURL fileURLWithPath:[checkFolder
                                                   stringByAppendingPathComponent:@"gone.jpg"]] ],
                     nil)
        ];
        GoogleHashes = [NSSet setWithArray:@[
            SHA1Hex(@"alpha"), SHA1Hex(@"c1"), SHA1Hex(@"c2"), SHA1Hex(@"d1") // Not d2.
        ]];
        RecordedByHash = [NSMutableSet set];
        NSDictionary * (^checkFiles)(NSArray *, BOOL (^)(void)) =
            ^NSDictionary *(NSArray *items, BOOL (^cancelled)(void)) {
                __block NSDictionary *found = nil;
                __block NSUInteger reports = 0;
                dispatch_semaphore_t finished = dispatch_semaphore_create(0);
                dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
                    found = GSCheckFilesWithGoogle(
                        items, Account,
                        ^(NSDictionary *counts) {
                            @synchronized(RecordedByHash) {
                                reports++;
                            }
                        },
                        cancelled ?: ^BOOL {
                            return NO;
                        });
                    dispatch_semaphore_signal(finished);
                });
                assert(!dispatch_semaphore_wait(
                    finished, dispatch_time(DISPATCH_TIME_NOW, 20 * NSEC_PER_SEC)));
                assert(reports <= items.count);
                return found;
            };
        result = checkFiles(checkItems, nil);
        NSIndexSet *foundItems = result[@"indexes"];
        assert([result[@"checked"] intValue] == 4 && [result[@"found"] intValue] == 2 &&
               [result[@"failed"] intValue] == 2 && !result[@"stop"] && foundItems.count == 2 &&
               [foundItems containsIndex:0] && [foundItems containsIndex:2]);
        // Recorded with the name, size and date a batch queues them with (the item's date,
        // else the first file's), and only the files Google has.
        assert([RecordedByHash isEqual:([NSSet setWithArray:@[
                                   @"a.jpg|5|300", @"c.HEIC|2|500", @"c.MOV|2|500", @"d.HEIC|2|300"
                               ]])]);
        // Google refusing every lookup stops the check early.
        HashFailure = @"operation_failed";
        NSMutableArray *repeated = [NSMutableArray array];
        for (int i = 0; i < 30; i++)
            [repeated addObject:checkItems[0]];
        atomic_store(&HashRequests, 0);
        result = checkFiles(repeated, nil);
        assert([result[@"stop"] isEqual:@"operation_failed"] &&
               atomic_load(&HashRequests) <= (int)GSCheckFilesParallel &&
               [result[@"failed"] intValue] >= 1 && ![result[@"checked"] intValue]);
        HashFailure = nil;
        // Cancelled: stops without counting what it cut short.
        atomic_store(&HashRequests, 0);
        result = checkFiles(repeated, ^BOOL {
            return YES;
        });
        assert([result[@"stop"] isEqual:@"cancelled"] && ![result[@"checked"] intValue] &&
               ![result[@"failed"] intValue] && atomic_load(&HashRequests) == 0);
        // No account: nothing can be checked.
        result = GSCheckFilesWithGoogle(@[], Account, nil, ^BOOL {
            return NO;
        });
        assert(![result[@"checked"] intValue] && !result[@"stop"]);
        [NSFileManager.defaultManager removeItemAtPath:checkFolder error:nil];
        [NSFileManager.defaultManager removeItemAtURL:planFolder error:nil];
        NSLog(@"PASS 2000 selections, bounded PhotoKit pages, missing IDs, individual export "
              @"failure, Live Photo resources, account switch, cancellation, queue/IPC failure, "
              @"retry, private batch diagnostics, iCloud download retry and progress, "
              @"re-upload, Files items and network downloads (links, servers, stop rules, "
              @"progress, cancel, connection retries, parallel server downloads within the "
              @"room), skipping uploaded or queued files, resuming stopped batches (servers, "
              @"links, Files), Check with Google for Files");
    }
}
