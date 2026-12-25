#import "GSBatchImport.h"
#import <CommonCrypto/CommonDigest.h>
#include <math.h>
#import "GSBatchPlan.h"
#import "GSExporter.h"
#import "GSRemote.h"
#import "../Native/GSNativeAccount.h"
#import "../Shared/IPCProtocol.h"

@interface GSImportBatch : NSObject
@property (atomic, copy) NSString *stopReason;
@property (nonatomic, copy) NSString *account;
@property (nonatomic, copy) NSString *identity;
// Downloads ahead of the queued item: the one being waited for reports its progress;
// abandoned cancels them all when the batch ends.
@property (atomic) NSInteger shownPrefetch;
@property (atomic) BOOL abandoned;
@end
@implementation GSImportBatch
@end
static GSImportBatch *GSCurrentBatch;
static NSDictionary *GSLastBatch;
static dispatch_queue_t GSBatchQueue;

NSDictionary *GSBatchImportSnapshot(void) {
    @synchronized(GSImportBatch.class) {
        return GSLastBatch ?: @{@"active" : @NO};
    }
}
void GSStopBatchImport(BOOL backgroundExpired) {
    @synchronized(GSImportBatch.class) {
        GSCurrentBatch.stopReason = backgroundExpired ? @"background_expired" : @"cancelled";
    }
}
static void GSRecordBatch(NSDictionary *snapshot) {
    @synchronized(GSImportBatch.class) {
        GSLastBatch = [snapshot copy];
    }
}
// Each queued original is a full copy in the queue folder until it is uploaded. A
// large batch would otherwise copy the whole library while uploads run one at a
// time, filling the device. Prepare more only while the backlog is small.
static const NSInteger GSBacklogItems = 40;
static const long long GSBacklogBytes = 1LL << 30; // 1 GB
static NSTimeInterval GSBacklogPoll = 2;
static BOOL GSBacklogFull(void) {
    NSDictionary *backlog = GSRequest(@{@"op" : @"backlog"}, nil);
    if (![backlog isKindOfClass:NSDictionary.class])
        return NO; // An older core without the request: do not block imports.
    return [backlog[@"items"] integerValue] >= GSBacklogItems ||
           [backlog[@"bytes"] longLongValue] >= GSBacklogBytes;
}
static NSString *GSCheckBatchAccount(GSImportBatch *batch) {
    if (batch.stopReason)
        return batch.stopReason;
    if (batch.identity) {
        __block BOOL valid = NO;
        dispatch_sync(dispatch_get_main_queue(), ^{
            valid = GSNativeIdentityMatches(batch.identity);
        });
        if (!valid)
            return @"account_changed";
    }
    NSDictionary *accounts = GSRequest(@{@"op" : @"accounts"}, nil);
    if (!accounts)
        return @"service_unavailable";
    return [accounts[@"selected"] isEqual:batch.account] ? nil : @"account_changed";
}
BOOL GSStartBatchImport(NSUInteger count, NSString *source, BOOL assets,
                        GSBatchItemProvider provider, NSString *account, NSString *identity,
                        GSBatchProgress progress, GSBatchProgress completion) {
    return GSStartBatchImportWithOptions(count, source, assets, provider, account, identity, nil,
                                         progress, completion);
}
// One item's iCloud download, reported while PhotoKit downloads it. Guarded by
// @synchronized(GSImportBatch.class): a late callback after the export returned must not
// overwrite newer batch state.
@interface GSDownloadTicket : NSObject
@property (nonatomic) BOOL active;
@property (nonatomic) BOOL seen;
@property (nonatomic) NSTimeInterval reported;
@end
@implementation GSDownloadTicket
@end
// Downloads one link or server file into directory through the core, reporting
// progress into the batch state while it runs and cancelling it when the batch stops.
// Returns the downloaded file, or nil with the core's reason word in *failure.
// shown (nil: always) says whether this download's progress is the batch's to report.
static NSArray<NSURL *> *GSFetchRemote(GSRemoteItem *item, NSURL *directory, GSImportBatch *batch,
                                       BOOL again, GSBatchProgress progress, BOOL (^shown)(void),
                                       NSDate **date, NSString **failure) {
    long long limit = GSRemoteDownloadLimit();
    if (limit == 0 || (limit > 0 && item.size > limit)) {
        *failure = @"no_space";
        return nil;
    }
    NSString *transfer = NSUUID.UUID.UUIDString;
    NSMutableDictionary *request = [@{
        @"op" : @"remote_fetch",
        @"id" : transfer,
        @"dest" : directory.path,
        @"max" : @(MAX(limit, 0LL))
    } mutableCopy];
    if (item.url.length) {
        request[@"url"] = item.url;
        if (item.ref.length)
            request[@"ref"] = item.ref;
    } else {
        request[@"remote"] = item.server ?: @{};
        request[@"path"] = item.path ?: @"";
    }
    dispatch_queue_t queue =
        dispatch_queue_create("dev.revancedphotos.remote-progress", DISPATCH_QUEUE_SERIAL);
    dispatch_source_t poll = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, queue);
    dispatch_source_set_timer(poll, dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC / 2),
                              NSEC_PER_SEC / 2, NSEC_PER_SEC / 10);
    dispatch_source_set_event_handler(poll, ^{
        if (batch.stopReason || batch.abandoned) {
            GSRequest(@{@"op" : @"remote_cancel", @"id" : transfer}, nil);
            return;
        }
        if (shown && !shown())
            return;
        NSDictionary *state = GSRequest(@{@"op" : @"remote_progress", @"id" : transfer}, nil);
        if (![state[@"active"] boolValue])
            return;
        long long done = [state[@"done"] longLongValue], total = [state[@"total"] longLongValue];
        NSDictionary *snapshot = nil;
        @synchronized(GSImportBatch.class) {
            if (GSCurrentBatch != batch)
                return;
            NSMutableDictionary *s = [GSLastBatch mutableCopy];
            s[@"stage"] = again ? @"retrying_download" : @"fetching";
            s[@"downloadBytes"] = @(MAX(done, 0LL));
            if (total > 0)
                s[@"download"] = @(fmin(1, fmax(0, (double)done / total)));
            else
                [s removeObjectForKey:@"download"];
            GSLastBatch = [s copy];
            snapshot = GSLastBatch;
        }
        if (progress)
            dispatch_async(dispatch_get_main_queue(), ^{
                progress(snapshot);
            });
    });
    dispatch_resume(poll);
    NSError *error = nil;
    NSDictionary *reply = GSRequest(request, &error);
    dispatch_sync(queue, ^{
        dispatch_source_cancel(poll);
    });
    NSString *name = reply[@"name"];
    if (![name isKindOfClass:NSString.class] || !name.length || [name containsString:@"/"]) {
        NSString *word = error.userInfo[@"GSCoreError"];
        *failure = [word isKindOfClass:NSString.class] ? word : @"server_error";
        return nil;
    }
    NSURL *file = [directory URLByAppendingPathComponent:name];
    long long mod = [reply[@"mod"] longLongValue];
    *date = item.date ?: (mod > 0 ? [NSDate dateWithTimeIntervalSince1970:mod] : NSDate.date);
    // A Live Photo from an iCloud Link comes with its video; they upload as one Live
    // Photo when the queue confirms they belong together, else the still alone.
    NSString *pair = reply[@"pair"];
    if ([pair isKindOfClass:NSString.class] && pair.length && ![pair containsString:@"/"] &&
        ![pair isEqual:name]) {
        NSURL *video = [directory URLByAppendingPathComponent:pair];
        NSDictionary *live = GSRequest(
            @{@"op" : @"live_pair",
              @"paths" : @[ file.path, video.path ]},
            nil);
        if ([live[@"live"] boolValue])
            return @[ file, video ];
        [NSFileManager.defaultManager removeItemAtURL:video error:nil];
    }
    return @[ file ];
}
// What a failed download means for the batch: a reason to stop (*stop), or the item's
// failure code. A server that refuses the sign-in or cannot be reached would fail every
// other item the same way, so the batch stops; a bad link fails only itself.
static NSString *GSRemoteOutcome(GSRemoteItem *item, NSString *failure, NSString **stop) {
    BOOL server = item.url.length == 0;
    if ([failure isEqual:@"no_space"]) {
        *stop = @"local_storage";
        return nil;
    }
    if ([failure isEqual:@"cancelled"]) {
        *stop = @"cancelled";
        return nil;
    }
    if (server &&
        ([failure isEqual:@"auth_failed"] || [failure isEqual:@"untrusted_certificate"])) {
        *stop = @"remote_auth";
        return nil;
    }
    if (server && ([failure isEqual:@"unreachable"] || [failure isEqual:@"connection_refused"])) {
        *stop = @"remote_unavailable";
        return nil;
    }
    if (!server && ([failure isEqual:@"not_media"] || [failure isEqual:@"unsupported_link"]))
        return failure;
    if ([failure isEqual:@"not_found"])
        return @"remote_not_found";
    if (!server && [failure isEqual:@"auth_failed"])
        return @"link_private";
    return @"download_failed";
}
// Items whose iCloud download failed are tried once more after the rest of the batch,
// a few seconds later, instead of failing at once.
NSTimeInterval GSICloudRetryDelay = 5;
// A server file whose download lost the connection is tried again GSRemoteRetries
// times, GSRemoteRetryDelay, then twice that, ... later, before the batch stops.
NSTimeInterval GSRemoteRetryDelay = 5;
NSUInteger GSRemoteRetries = 2;
static BOOL GSTransientFailure(NSString *failure) {
    return [failure isEqual:@"unreachable"] || [failure isEqual:@"connection_refused"] ||
           [failure isEqual:@"timeout"];
}
// Server files download GSRemoteParallel at a time (the one being queued and the next
// ones), each over its own connection, while the downloads waiting to be queued stay
// within GSPrefetchBytes and the room for downloads. Each file is still downloaded
// whole, checked against its size and queued as is.
NSUInteger GSRemoteParallel = 3;
static const long long GSPrefetchBytes = 1LL << 30; // 1 GB
static const NSUInteger GSPrefetchAhead = 16;       // Items looked at for the next downloads.
static const NSUInteger GSStateWindow = 100;        // Items checked with the queue at a time.
static NSURL *GSNewTemporaryFolder(void) {
    NSURL *directory =
        [NSURL fileURLWithPath:[NSTemporaryDirectory()
                                   stringByAppendingPathComponent:NSUUID.UUID.UUIDString]
                   isDirectory:YES];
    return [NSFileManager.defaultManager createDirectoryAtURL:directory
                                  withIntermediateDirectories:YES
                                                   attributes:@{
                                                       NSFilePosixPermissions : @0700
                                                   }
                                                        error:nil]
               ? directory
               : nil;
}
// The files an item is queued as (name, size, and the Unix time of the date it is
// queued with), or nil when they are not known before downloading.
// urls (Files items only) receives the file of each entry.
static NSArray<NSDictionary *> *GSItemFileList(id item, NSMutableArray<NSURL *> *urls);
static NSArray<NSDictionary *> *GSItemFiles(id item) {
    return GSItemFileList(item, nil);
}
static NSArray<NSDictionary *> *GSItemFileList(id item, NSMutableArray<NSURL *> *found) {
    if ([item isKindOfClass:GSRemoteItem.class]) {
        GSRemoteItem *remote = item;
        NSString *name = remote.path.lastPathComponent;
        if (remote.url.length || remote.size <= 0 || !remote.date || !name.length)
            return nil;
        return @[ @{
            @"n" : name,
            @"s" : @(remote.size),
            @"t" : @((long long)remote.date.timeIntervalSince1970)
        } ];
    }
    // As the batch queues a file: a GSFileItem's date, else the first file's date.
    GSFileItem *group = [item isKindOfClass:GSFileItem.class] ? item : nil;
    NSArray *urls = group ? group.files : ([item isKindOfClass:NSURL.class] ? @[ item ] : nil);
    if (!urls.count || urls.count > 2)
        return nil;
    NSDate *date = group.date;
    NSMutableArray *files = [NSMutableArray array];
    NSMutableArray<NSURL *> *kept = [NSMutableArray array];
    for (NSURL *url in urls) {
        if (![url isKindOfClass:NSURL.class])
            return nil;
        BOOL scoped = [url startAccessingSecurityScopedResource];
        NSDictionary *attr = [NSFileManager.defaultManager attributesOfItemAtPath:url.path
                                                                            error:nil];
        if (scoped)
            [url stopAccessingSecurityScopedResource];
        if (!attr)
            return nil;
        date = date ?: attr[NSFileModificationDate];
        long long size = [attr[NSFileSize] longLongValue];
        if (size > 0) { // Empty parts are left out when queued.
            [files addObject:@{@"n" : url.lastPathComponent ?: @"", @"s" : @(size)}];
            [kept addObject:url];
        }
    }
    if (!files.count || !date)
        return nil;
    [found addObjectsFromArray:kept];
    long long time = (long long)date.timeIntervalSince1970;
    NSMutableArray *dated = [NSMutableArray arrayWithCapacity:files.count];
    for (NSDictionary *file in files) {
        NSMutableDictionary *entry = [file mutableCopy];
        entry[@"t"] = @(time);
        [dated addObject:entry];
    }
    return dated;
}
static NSString *GSCombinedState(NSArray<NSString *> *states) {
    NSUInteger uploaded = 0, queued = 0, failed = 0;
    for (NSString *state in states) {
        uploaded += [state isEqual:@"uploaded"];
        queued += [state isEqual:@"queued"];
        failed += [state isEqual:@"failed"];
    }
    if (uploaded == states.count)
        return @"uploaded";
    if (uploaded + queued == states.count)
        return @"queued";
    return failed ? @"failed" : @"";
}
NSArray<NSString *> *GSFileStatesForItems(NSArray *items, NSString *account) {
    NSMutableArray<NSString *> *result = [NSMutableArray arrayWithCapacity:items.count];
    NSMutableArray<NSArray<NSDictionary *> *> *expected = [NSMutableArray array];
    NSMutableArray<NSMutableArray<NSString *> *> *found = [NSMutableArray array];
    for (NSUInteger i = 0; i < items.count; i++) {
        [result addObject:@"unknown"];
        [expected addObject:@[]];
        [found addObject:[NSMutableArray array]];
    }
    if (!account.length)
        return result;
    // Requests stay well under the core's message limit: at most 200 files, and names
    // counted at their longest JSON escaping.
    NSMutableArray *files = [NSMutableArray array], *owners = [NSMutableArray array];
    __block NSUInteger bytes = 0;
    void (^flush)(void) = ^{
        if (!files.count)
            return;
        NSDictionary *reply = GSRequest(
            @{@"op" : @"file_states", @"account" : account, @"files" : [files copy]}, nil);
        NSArray *states = [reply isKindOfClass:NSDictionary.class] ? reply[@"states"] : nil;
        if ([states isKindOfClass:NSArray.class] && states.count == files.count)
            for (NSUInteger i = 0; i < files.count; i++)
                [found [[owners [i] unsignedIntegerValue]]
                    addObject:[states[i] isKindOfClass:NSString.class] ? states[i] : @""];
        [files removeAllObjects];
        [owners removeAllObjects];
        bytes = 0;
    };
    for (NSUInteger i = 0; i < items.count; i++) {
        @autoreleasepool {
            NSArray<NSDictionary *> *refs = GSItemFiles(items[i]);
            if (!refs.count)
                continue;
            expected[i] = refs;
            NSUInteger cost = 0;
            for (NSDictionary *ref in refs)
                cost += 6 * [ref[@"n"] lengthOfBytesUsingEncoding:NSUTF8StringEncoding] + 64;
            if (files.count + refs.count > 200 || bytes + cost > 30000)
                flush();
            for (NSDictionary *ref in refs) {
                [files addObject:ref];
                [owners addObject:@(i)];
            }
            bytes += cost;
        }
    }
    flush();
    for (NSUInteger i = 0; i < items.count; i++)
        if (expected[i].count && found[i].count == expected[i].count)
            result[i] = GSCombinedState(found[i]);
    return result;
}
// The SHA-1 of a file on this iPhone (hex), read in pieces; nil when it cannot be read,
// is not size bytes long (it changed) or cancelled() says so.
static NSString *GSFileSHA1(NSURL *url, long long size, BOOL (^cancelled)(void)) {
    BOOL scoped = [url startAccessingSecurityScopedResource];
    NSFileHandle *file = [NSFileHandle fileHandleForReadingFromURL:url error:nil];
    CC_SHA1_CTX context;
    CC_SHA1_Init(&context);
    long long total = 0;
    BOOL ok = file != nil, more = ok;
    while (more) {
        @autoreleasepool {
            NSData *piece = cancelled() ? nil : [file readDataUpToLength:1 << 20 error:nil];
            if (!piece)
                ok = NO;
            else if (piece.length) {
                CC_SHA1_Update(&context, piece.bytes, (CC_LONG)piece.length);
                total += (long long)piece.length;
            }
            more = ok && piece.length > 0;
        }
    }
    [file closeAndReturnError:nil];
    if (scoped)
        [url stopAccessingSecurityScopedResource];
    if (!ok || total != size)
        return nil;
    unsigned char digest[CC_SHA1_DIGEST_LENGTH];
    CC_SHA1_Final(digest, &context);
    NSMutableString *hex = [NSMutableString stringWithCapacity:CC_SHA1_DIGEST_LENGTH * 2];
    for (int i = 0; i < CC_SHA1_DIGEST_LENGTH; i++)
        [hex appendFormat:@"%02x", digest[i]];
    return hex;
}
NSUInteger GSCheckFilesParallel = 3;
NSDictionary *GSCheckFilesWithGoogle(NSArray *items, NSString *account,
                                     void (^progress)(NSDictionary *counts),
                                     BOOL (^cancelled)(void)) {
    NSObject *lock = [NSObject new];
    __block NSUInteger next = 0, checked = 0, found = 0, failed = 0;
    __block NSString *stop = nil;
    NSMutableIndexSet *indexes = [NSMutableIndexSet indexSet];
    BOOL (^stopped)(void) = ^BOOL {
        @synchronized(lock) {
            if (!stop && cancelled())
                stop = @"cancelled";
            return stop != nil;
        }
    };
    dispatch_group_t group = dispatch_group_create();
    for (NSUInteger worker = 0; worker < MAX(GSCheckFilesParallel, (NSUInteger)1); worker++)
        dispatch_group_async(group, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            for (;;) {
                @autoreleasepool {
                    NSUInteger index;
                    @synchronized(lock) {
                        if (stop || next >= items.count)
                            return;
                        index = next++;
                    }
                    if (stopped())
                        return;
                    NSMutableArray<NSURL *> *urls = [NSMutableArray array];
                    NSArray<NSDictionary *> *refs =
                        account.length ? GSItemFileList(items[index], urls) : nil;
                    // Found only when Google has every file of the item (both parts of
                    // a Live Photo); each file found is recorded on its own.
                    NSUInteger have = 0;
                    BOOL readable = refs.count > 0 && urls.count == refs.count;
                    NSString *word = nil;
                    for (NSUInteger i = 0; readable && !word && i < refs.count; i++) {
                        NSString *hash =
                            GSFileSHA1(urls[i], [refs[i][@"s"] longLongValue], stopped);
                        if (!hash) {
                            readable = NO;
                            break;
                        }
                        NSError *error = nil;
                        NSDictionary *reply = GSRequest(
                            @{
                                @"op" : @"remote_hash",
                                @"hash" : hash,
                                @"account" : account,
                                @"files" : @[ refs[i] ]
                            },
                            &error);
                        if (!reply) {
                            word = error.userInfo[@"GSCoreError"];
                            word = [word isKindOfClass:NSString.class] ? word : @"operation_failed";
                        } else if ([reply[@"found"] boolValue])
                            have++;
                    }
                    NSDictionary *counts;
                    @synchronized(lock) {
                        if (stop && (!readable || word)) {
                            // Cut short by the stop: not counted.
                        } else if (!readable || word) {
                            failed++;
                            // Google refuses every file the same way.
                            if ([@[ @"operation_failed", @"invalid_request", @"auth_failed" ]
                                    containsObject:word ?: @""])
                                stop = word;
                        } else {
                            checked++;
                            if (have == refs.count) {
                                found++;
                                [indexes addIndex:index];
                            }
                        }
                        counts =
                            @{@"checked" : @(checked),
                              @"found" : @(found),
                              @"failed" : @(failed)};
                    }
                    if (progress)
                        progress(counts);
                }
            }
        });
    dispatch_group_wait(group, DISPATCH_TIME_FOREVER);
    NSMutableDictionary *result = [@{
        @"checked" : @(checked),
        @"found" : @(found),
        @"failed" : @(failed),
        @"indexes" : [indexes copy]
    } mutableCopy];
    if (stop)
        result[@"stop"] = stop;
    return result;
}
// A server file downloading ahead of the item being queued.
@interface GSPrefetch : NSObject
@property (nonatomic) long long bytes;
@property (nonatomic, strong) NSURL *directory;
@property (nonatomic, strong) dispatch_semaphore_t finished;
// Set by the download before finished is signalled.
@property (nonatomic, strong) NSArray<NSURL *> *files;
@property (nonatomic, strong) NSDate *date;
@property (nonatomic, copy) NSString *failure;
@end
@implementation GSPrefetch
@end
BOOL GSStartBatchImportWithOptions(NSUInteger count, NSString *source, BOOL assets,
                                   GSBatchItemProvider provider, NSString *account,
                                   NSString *identity, NSDictionary *importOptions,
                                   GSBatchProgress progress, GSBatchProgress completion) {
    NSCAssert(NSThread.isMainThread, @"Start import on main");
    if (!count || !provider || !account.length)
        return NO;
    GSImportBatch *batch = [GSImportBatch new];
    batch.account = [account copy];
    batch.identity = [identity copy];
    batch.shownPrefetch = -1;
    BOOL reupload = [importOptions[@"reupload"] boolValue];
    GSBatchPlan *plan =
        [importOptions[@"plan"] isKindOfClass:GSBatchPlan.class] ? importOptions[@"plan"] : nil;
    if (assets || plan.items.count != count)
        plan = nil;
    // Uploaded or queued files are skipped (a re-upload is meant to queue them again).
    BOOL checkStates = !assets && !reupload;
    source =
        source && [@[ @"picker", @"album", @"share" ] containsObject:source] ? source : @"share";
    NSMutableDictionary *state = [@{
        @"active" : @YES,
        @"source" : source,
        @"total" : @(count),
        @"processed" : @0,
        @"queued" : @0,
        @"failed" : @0,
        @"remaining" : @(count),
        @"stage" : @"starting"
    } mutableCopy];
    @synchronized(GSImportBatch.class) {
        if (GSCurrentBatch)
            return NO;
        GSCurrentBatch = batch;
        GSLastBatch = [state copy];
        if (!GSBatchQueue)
            GSBatchQueue =
                dispatch_queue_create("dev.tqmane.gunshot.batch-import", DISPATCH_QUEUE_SERIAL);
    }
    dispatch_async(GSBatchQueue, ^{
        @autoreleasepool {
            NSString *reason = GSCheckBatchAccount(batch);
            NSDictionary *options = reason ? nil : GSRequest(@{@"op" : @"options"}, nil);
            if (!reason && !options)
                reason = @"service_unavailable";
            // A batch that can resume saves its items first.
            GSBatchPlan *resumable = !reason && [plan beginForAccount:account] ? plan : nil;
            if (plan && !reason && !resumable)
                NSLog(@"[Pixel] Batch: could not save the items to resume later");
            if (resumable)
                state[@"resumable"] = @YES;
            NSString *quality = options[@"quality"] ?: @"original";
            NSString *leaseID = NSUUID.UUID.UUIDString;
            dispatch_queue_t leaseQueue =
                dispatch_queue_create("dev.tqmane.gunshot.album-import", DISPATCH_QUEUE_SERIAL);
            dispatch_source_t lease =
                dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, leaseQueue);
            NSDictionary *hold =
                @{@"op" : @"album_batch",
                  @"account" : account,
                  @"id" : leaseID,
                  @"confirm" : @YES};
            GSRequest(hold, nil);
            dispatch_source_set_timer(lease, dispatch_time(DISPATCH_TIME_NOW, 10 * NSEC_PER_SEC),
                                      10 * NSEC_PER_SEC, NSEC_PER_SEC);
            dispatch_source_set_event_handler(lease, ^{
                GSRequest(hold, nil);
            });
            dispatch_resume(lease);
            __block NSUInteger processed = 0, queued = 0, failed = 0, downloaded = 0, skipped = 0;
            NSMutableDictionary *failures = [NSMutableDictionary dictionary];
            __block NSTimeInterval lastUpdate = 0;
            void (^adjust)(NSString *, NSInteger) = ^(NSString *code, NSInteger delta) {
                NSInteger value = [failures[code] integerValue] + delta;
                if (value > 0)
                    failures[code] = @(value);
                else
                    [failures removeObjectForKey:code];
            };
            // A first attempt counts the item; a retry of an item already counted as an
            // iCloud failure only moves it to its final outcome.
            void (^settleFailed)(NSString *, BOOL) = ^(NSString *code, BOOL again) {
                if (again) {
                    if (![code isEqual:@"icloud_download"]) {
                        adjust(@"icloud_download", -1);
                        adjust(code, 1);
                    }
                    return;
                }
                processed++;
                failed++;
                adjust(code, 1);
            };
            void (^settleQueued)(BOOL) = ^(BOOL again) {
                if (again) {
                    failed--;
                    adjust(@"icloud_download", -1);
                } else
                    processed++;
                queued++;
            };
            void (^publish)(BOOL) = ^(BOOL force) {
                state[@"processed"] = @(processed);
                state[@"queued"] = @(queued);
                state[@"failed"] = @(failed);
                state[@"remaining"] = @(count - processed);
                state[@"failureCodes"] = [failures copy];
                if (downloaded)
                    state[@"downloaded"] = @(downloaded);
                if (skipped)
                    state[@"skipped"] = @(skipped);
                GSRecordBatch(state);
                NSTimeInterval now = NSProcessInfo.processInfo.systemUptime;
                if (progress && (force || now - lastUpdate >= 0.25)) {
                    lastUpdate = now;
                    NSDictionary *snapshot = [state copy];
                    dispatch_async(dispatch_get_main_queue(), ^{
                        progress(snapshot);
                    });
                }
            };
            NSMutableArray<NSNumber *> *retry = [NSMutableArray array];
            void (^notify)(void) = ^{
                if (progress) {
                    NSDictionary *snapshot = [state copy];
                    dispatch_async(dispatch_get_main_queue(), ^{
                        progress(snapshot);
                    });
                }
            };
            // Items the queue already has (uploaded or queued), checked ahead in windows;
            // unknown: items that cannot be checked before downloading (links).
            NSMutableIndexSet *have = [NSMutableIndexSet indexSet],
                              *unknown = [NSMutableIndexSet indexSet];
            __block NSUInteger checked = 0;
            void (^checkAhead)(NSUInteger) = ^(NSUInteger end) {
                end = MIN(end, count);
                while (checkStates && checked < end) {
                    @autoreleasepool {
                        NSUInteger last = MIN(count, checked + GSStateWindow);
                        NSMutableArray *window = [NSMutableArray array];
                        for (NSUInteger j = checked; j < last; j++)
                            [window addObject:provider(j) ?: NSNull.null];
                        NSArray<NSString *> *states = GSFileStatesForItems(window, batch.account);
                        for (NSUInteger j = checked; j < last; j++) {
                            NSString *s = states[j - checked];
                            if ([s isEqual:@"uploaded"] || [s isEqual:@"queued"])
                                [have addIndex:j];
                            else if ([s isEqual:@"unknown"])
                                [unknown addIndex:j];
                        }
                        checked = last;
                    }
                }
            };
            // Done before: the queue has it, or (when that cannot be checked) an earlier
            // run of this batch queued it.
            BOOL (^isDone)(NSUInteger) = ^BOOL(NSUInteger index) {
                return [have containsIndex:index] ||
                       ([unknown containsIndex:index] && [resumable wasDone:index]);
            };
            // Downloads of the next server files, by index.
            NSMutableDictionary<NSNumber *, GSPrefetch *> *prefetches =
                [NSMutableDictionary dictionary];
            __block long long reserved = 0;
            BOOL (^startPrefetch)(NSUInteger, GSRemoteItem *) =
                ^BOOL(NSUInteger index, GSRemoteItem *item) {
                    long long limit = GSRemoteDownloadLimit();
                    // Too large for the room, or unknown: downloaded when queued, alone.
                    if (limit == 0 || item.size <= 0 || (limit > 0 && item.size > limit))
                        return NO;
                    if (prefetches.count && (reserved + item.size > GSPrefetchBytes ||
                                             (limit > 0 && reserved + item.size > limit)))
                        return NO;
                    NSURL *directory = GSNewTemporaryFolder();
                    if (!directory)
                        return NO;
                    GSPrefetch *ahead = [GSPrefetch new];
                    ahead.bytes = item.size;
                    ahead.directory = directory;
                    ahead.finished = dispatch_semaphore_create(0);
                    prefetches[@(index)] = ahead;
                    reserved += item.size;
                    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
                        @autoreleasepool {
                            NSDate *date = nil;
                            NSString *failure = nil;
                            NSArray *files = GSFetchRemote(
                                item, directory, batch, NO, progress,
                                ^BOOL {
                                    return batch.shownPrefetch == (NSInteger)index;
                                },
                                &date, &failure);
                            ahead.files = files;
                            ahead.date = date;
                            ahead.failure = failure;
                        }
                        dispatch_semaphore_signal(ahead.finished);
                    });
                    return YES;
                };
            // Starts downloads of the server files from index on, up to GSRemoteParallel.
            void (^topUp)(NSUInteger) = ^(NSUInteger index) {
                if (GSRemoteParallel < 2)
                    return;
                for (NSUInteger j = index; j < MIN(count, index + GSPrefetchAhead) &&
                                           prefetches.count < GSRemoteParallel && !batch.stopReason;
                     j++) {
                    if (prefetches[@(j)] || isDone(j))
                        continue;
                    id candidate = provider(j);
                    if (![candidate isKindOfClass:GSRemoteItem.class] ||
                        ((GSRemoteItem *)candidate).url.length)
                        continue;
                    if (!startPrefetch(j, candidate))
                        break;
                }
            };
            GSPrefetch * (^take)(NSUInteger) = ^GSPrefetch *(NSUInteger index) {
                GSPrefetch *ahead = prefetches[@(index)];
                if (!ahead)
                    return nil;
                batch.shownPrefetch = (NSInteger)index;
                dispatch_semaphore_wait(ahead.finished, DISPATCH_TIME_FOREVER);
                [prefetches removeObjectForKey:@(index)];
                reserved -= ahead.bytes;
                return ahead;
            };
            // Prepares and queues one item. Returns a reason to stop the batch, or nil.
            NSString * (^runItem)(NSUInteger, BOOL) = ^NSString *(NSUInteger index, BOOL again) {
                NSString *stop = GSCheckBatchAccount(batch);
                if (stop)
                    return stop;
                if (!again) {
                    checkAhead(index + GSPrefetchAhead);
                    if (isDone(index)) {
                        processed++;
                        skipped++;
                        [resumable markDone:index];
                        return nil;
                    }
                }
                if (GSBacklogFull()) {
                    state[@"stage"] = @"waiting_for_uploads";
                    state[@"waiting"] = @YES;
                    GSRecordBatch(state);
                    if (progress) {
                        NSDictionary *snapshot = [state copy];
                        dispatch_async(dispatch_get_main_queue(), ^{
                            progress(snapshot);
                        });
                    }
                    while (!batch.stopReason && GSBacklogFull())
                        [NSThread sleepForTimeInterval:GSBacklogPoll];
                    [state removeObjectForKey:@"waiting"];
                    stop = GSCheckBatchAccount(batch);
                    if (stop)
                        return stop;
                }
                state[@"stage"] = again ? @"retrying_icloud" : @"exporting";
                GSRecordBatch(state);
                id item = provider(index);
                NSError *error = nil;
                if (!item) {
                    settleFailed(@"inaccessible", again);
                    return nil;
                }
                NSURL *directory = [NSURL
                    fileURLWithPath:[NSTemporaryDirectory()
                                        stringByAppendingPathComponent:NSUUID.UUID.UUIDString]
                        isDirectory:YES];
                if (![NSFileManager.defaultManager createDirectoryAtURL:directory
                                            withIntermediateDirectories:YES
                                                             attributes:@{
                                                                 NSFilePosixPermissions : @0700
                                                             }
                                                                  error:&error])
                    return @"local_storage";
                NSArray *files = nil;
                NSDate *date = nil;
                NSMutableArray<NSURL *> *scoped = [NSMutableArray array];
                GSRemoteItem *remoteItem = nil;
                NSString *remoteFailure = nil;
                if (assets) {
                    PHAsset *asset = item;
                    date = asset.creationDate;
                    GSDownloadTicket *ticket = [GSDownloadTicket new];
                    ticket.active = YES;
                    files = GSExportAssetWithProgress(
                        asset, directory,
                        ^(double fraction) {
                            NSDictionary *snapshot = nil;
                            @synchronized(GSImportBatch.class) {
                                if (!ticket.active || GSCurrentBatch != batch)
                                    return;
                                ticket.seen = YES;
                                NSTimeInterval now = NSProcessInfo.processInfo.systemUptime;
                                if (now - ticket.reported < 0.5 && fraction < 1)
                                    return;
                                ticket.reported = now;
                                NSMutableDictionary *s = [GSLastBatch mutableCopy];
                                s[@"stage"] = again ? @"retrying_icloud" : @"downloading";
                                s[@"download"] = @(fmin(1, fmax(0, fraction)));
                                GSLastBatch = [s copy];
                                snapshot = GSLastBatch;
                            }
                            if (progress && snapshot)
                                dispatch_async(dispatch_get_main_queue(), ^{
                                    progress(snapshot);
                                });
                        },
                        &error);
                    BOOL fetched;
                    @synchronized(GSImportBatch.class) {
                        ticket.active = NO;
                        fetched = ticket.seen;
                    }
                    if (files && fetched)
                        downloaded++;
                } else if ([item isKindOfClass:GSRemoteItem.class]) {
                    remoteItem = item;
                    BOOL serverFile = remoteItem.url.length == 0;
                    GSPrefetch *ready = nil;
                    if (serverFile && !again) {
                        topUp(index);
                        ready = take(index);
                    }
                    if (ready) {
                        [NSFileManager.defaultManager removeItemAtURL:directory error:nil];
                        directory = ready.directory;
                        files = ready.files;
                        date = ready.date;
                        remoteFailure = ready.failure;
                    } else
                        files = GSFetchRemote(remoteItem, directory, batch, again, progress, nil,
                                              &date, &remoteFailure);
                    // A dropped connection (Wi-Fi, the server restarting): try again a few
                    // times before the item fails or the batch stops.
                    for (NSUInteger attempt = 1;
                         !files && serverFile && GSTransientFailure(remoteFailure) &&
                         attempt <= GSRemoteRetries && !batch.stopReason;
                         attempt++) {
                        state[@"stage"] = @"retrying_network";
                        GSRecordBatch(state);
                        notify();
                        NSDate *resume = [NSDate
                            dateWithTimeIntervalSinceNow:GSRemoteRetryDelay * (1 << (attempt - 1))];
                        while (!batch.stopReason && resume.timeIntervalSinceNow > 0)
                            [NSThread sleepForTimeInterval:MIN(0.25, GSRemoteRetryDelay)];
                        if (batch.stopReason)
                            break;
                        [NSFileManager.defaultManager removeItemAtURL:directory error:nil];
                        if (![NSFileManager.defaultManager
                                       createDirectoryAtURL:directory
                                withIntermediateDirectories:YES
                                                 attributes:@{
                                                     NSFilePosixPermissions : @0700
                                                 }
                                                      error:nil])
                            break;
                        state[@"stage"] = @"exporting";
                        GSRecordBatch(state);
                        date = nil;
                        remoteFailure = nil;
                        files = GSFetchRemote(remoteItem, directory, batch, again, progress, nil,
                                              &date, &remoteFailure);
                    }
                } else {
                    // A file, or a still and its Live Photo video (GSFileItem).
                    GSFileItem *group = [item isKindOfClass:GSFileItem.class] ? item : nil;
                    NSArray<NSURL *> *urls =
                        group ? group.files : ([item isKindOfClass:NSURL.class] ? @[ item ] : @[]);
                    NSDictionary *first = nil;
                    for (NSURL *url in urls) {
                        if (![url isKindOfClass:NSURL.class])
                            continue;
                        if ([url startAccessingSecurityScopedResource])
                            [scoped addObject:url];
                        NSDictionary *attr =
                            [NSFileManager.defaultManager attributesOfItemAtPath:url.path
                                                                           error:&error];
                        if (!attr) {
                            first = nil;
                            break;
                        }
                        if (!first)
                            first = attr;
                    }
                    if (first && urls.count >= 1 && urls.count <= 2) {
                        files = urls;
                        date = group.date ?: first[NSFileModificationDate];
                    }
                }
                stop = GSCheckBatchAccount(batch); // Cloud export may outlive sign-in.
                if (!stop && !files && remoteItem) {
                    NSString *code = GSRemoteOutcome(remoteItem, remoteFailure, &stop);
                    if (code)
                        settleFailed(code, again);
                } else if (!stop && !files) {
                    if ([error.domain isEqual:NSCocoaErrorDomain] &&
                        error.code == NSFileWriteOutOfSpaceError)
                        stop = @"local_storage";
                    else if (assets && GSExportErrorNeedsICloud(error)) {
                        if (!again)
                            [retry addObject:@(index)];
                        settleFailed(@"icloud_download", again);
                    } else
                        settleFailed(@"export_failed", again);
                }
                if (!stop && files) {
                    state[@"stage"] = @"queueing";
                    GSRecordBatch(state);
                    NSString *assetID = assets ? [item localIdentifier] : nil;
                    NSString *job = reupload ? GSImportFilesWithOptions(
                                                   files, batch.account, quality, date, assetID,
                                                   @{@"reupload" : @YES}, &error)
                                             : GSImportFilesForAsset(files, batch.account, quality,
                                                                     date, assetID, &error);
                    NSString *refused = error.userInfo[@"GSCoreError"];
                    if (job) {
                        settleQueued(again);
                        [resumable markDone:index];
                    } else if ([refused isEqual:@"empty_file"] ||
                               [refused isEqual:@"invalid_request"])
                        // This item alone cannot be queued (an empty file, or one the
                        // queue refuses): count it and continue with the rest.
                        settleFailed(refused, again);
                    else {
                        // Record why (step and the core's reason word; no names).
                        if ([error.domain isEqual:GSImportErrorDomain])
                            state[@"rejectStep"] = @(error.code);
                        if ([refused isKindOfClass:NSString.class])
                            state[@"rejectReason"] = refused;
                        stop = [refused isEqual:@"no_space"] ? @"local_storage" : @"queue_rejected";
                    }
                }
                for (NSURL *url in scoped)
                    [url stopAccessingSecurityScopedResource];
                [NSFileManager.defaultManager removeItemAtURL:directory error:nil];
                return stop;
            };
            for (NSUInteger index = 0; index < count && !reason; index++) {
                @autoreleasepool {
                    reason = runItem(index, NO);
                    publish(NO);
                    [resumable saveProgress:NO];
                }
            }
            // Downloads ahead of a stop are cancelled and their files removed.
            batch.abandoned = YES;
            for (GSPrefetch *ahead in prefetches.allValues) {
                dispatch_semaphore_wait(ahead.finished, DISPATCH_TIME_FOREVER);
                [NSFileManager.defaultManager removeItemAtURL:ahead.directory error:nil];
            }
            [prefetches removeAllObjects];
            batch.abandoned = NO;
            if (!reason && retry.count) {
                state[@"retrying"] = @(retry.count);
                state[@"stage"] = @"retrying_icloud";
                publish(YES);
                NSDate *resume = [NSDate dateWithTimeIntervalSinceNow:GSICloudRetryDelay];
                while (!batch.stopReason && resume.timeIntervalSinceNow > 0)
                    [NSThread sleepForTimeInterval:MIN(0.25, GSICloudRetryDelay)];
                for (NSNumber *index in retry) {
                    @autoreleasepool {
                        reason = runItem(index.unsignedIntegerValue, YES);
                        state[@"retrying"] = @([state[@"retrying"] unsignedIntegerValue] - 1);
                        publish(NO);
                        if (reason)
                            break;
                    }
                }
                [state removeObjectForKey:@"retrying"];
            }
            dispatch_sync(leaseQueue, ^{
                dispatch_source_cancel(lease);
                GSRequest(
                    @{
                        @"op" : @"album_batch",
                        @"account" : account,
                        @"id" : leaseID,
                        @"confirm" : @NO
                    },
                    nil);
            });
            publish(YES);
            // Nothing is left to resume once every item is queued, uploaded or skipped.
            [resumable finish:!reason && !failed];
            state[@"active"] = @NO;
            state[@"stage"] = reason ? @"stopped" : @"finished";
            if (reason)
                state[@"stopReason"] = reason;
            NSDictionary *final = [state copy];
            // Release the reservation before notifying UI, allowing an explicit retry.
            @synchronized(GSImportBatch.class) {
                GSLastBatch = final;
                GSCurrentBatch = nil;
            }
            if (completion)
                dispatch_async(dispatch_get_main_queue(), ^{
                    completion(final);
                });
        }
    });
    return YES;
}
GSBatchItemProvider GSPhotoIdentifierProvider(NSArray *identifiers) {
    NSArray *selection = [identifiers copy];
    __block NSUInteger pageStart = NSNotFound;
    __block NSDictionary *page;
    return ^id(NSUInteger index) {
        NSCAssert(!NSThread.isMainThread, @"Resolve selected photos off main");
        if (index >= selection.count)
            return nil;
        NSUInteger start = index / 64 * 64;
        if (start != pageStart) {
            NSMutableArray *ids = [NSMutableArray array];
            for (id value in [selection
                     subarrayWithRange:NSMakeRange(start,
                                                   MIN((NSUInteger)64, selection.count - start))])
                if ([value isKindOfClass:NSString.class] && [value length])
                    [ids addObject:value];
            NSMutableDictionary *resolved = [NSMutableDictionary dictionary];
            PHFetchResult *found = [PHAsset fetchAssetsWithLocalIdentifiers:ids options:nil];
            [found enumerateObjectsUsingBlock:^(PHAsset *asset, NSUInteger i, BOOL *stop) {
                resolved[asset.localIdentifier] = asset;
            }];
            page = [resolved copy];
            pageStart = start;
        }
        id key = selection[index];
        return [key isKindOfClass:NSString.class] ? page[key] : nil;
    };
}
