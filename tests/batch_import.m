#import "../Media/GSBatchImport.h"
#import "../Media/GSExporter.h"
#import "../Media/GSBatchImport.h"
#import "../Media/GSRemote.h"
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
extern NSTimeInterval GSICloudRetryDelay;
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
    @synchronized(FetchRequests) {
        [FetchRequests addObject:request];
    }
    NSString *dest = request[@"dest"];
    assert([dest hasPrefix:NSTemporaryDirectory()] && [request[@"id"] length] == 36);
    LastMax = [request[@"max"] longLongValue];
    NSString *key = request[@"ref"] ?: request[@"url"] ?: request[@"path"];
    NSString *how = RemoteBehaviour[key] ?: @"ok";
    if ([how isEqual:@"slow"])
        [NSThread sleepForTimeInterval:1.2]; // Long enough for a progress poll.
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
        NSDictionary *sent = FetchRequests.lastObject;
        assert([sent[@"remote"][@"password"] isEqual:@"pw"] &&
               [sent[@"path"] isEqual:@"/Photos/b.jpg"] && !sent[@"url"]);
        RemoteBehaviour = @{@"/Photos/a.jpg" : @"unreachable"};
        result = RunFiles(@[ file(@"/Photos/a.jpg", 10) ]);
        assert([result[@"stopReason"] isEqual:@"remote_unavailable"]);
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
        sent = FetchRequests.lastObject;
        assert(Queued == before + 1 && [sent[@"ref"] isEqual:@"M1"] &&
               [sent[@"url"] isEqual:@"https://share.icloud.com/photos/0abcdefghijk"]);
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
        NSLog(@"PASS 2000 selections, bounded PhotoKit pages, missing IDs, individual export "
              @"failure, Live Photo resources, account switch, cancellation, queue/IPC failure, "
              @"retry, private batch diagnostics, iCloud download retry and progress, "
              @"re-upload, Files items and network downloads (links, servers, stop rules, "
              @"progress, cancel)");
    }
}
