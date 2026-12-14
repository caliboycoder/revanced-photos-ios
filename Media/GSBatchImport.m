#import "GSBatchImport.h"
#import "GSExporter.h"
#import "../Native/GSNativeAccount.h"
#import "../Shared/IPCProtocol.h"

@interface GSImportBatch : NSObject
@property (atomic, copy) NSString *stopReason;
@property (nonatomic, copy) NSString *account;
@property (nonatomic, copy) NSString *identity;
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
    NSCAssert(NSThread.isMainThread, @"Start import on main");
    if (!count || !provider || !account.length)
        return NO;
    GSImportBatch *batch = [GSImportBatch new];
    batch.account = [account copy];
    batch.identity = [identity copy];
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
            NSUInteger processed = 0, queued = 0, failed = 0;
            NSMutableDictionary *failures = [NSMutableDictionary dictionary];
            NSTimeInterval lastUpdate = 0;
            for (NSUInteger index = 0; index < count && !reason; index++) {
                @autoreleasepool {
                    reason = GSCheckBatchAccount(batch);
                    if (reason)
                        break;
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
                        reason = GSCheckBatchAccount(batch);
                        if (reason)
                            break;
                    }
                    state[@"stage"] = @"exporting";
                    GSRecordBatch(state);
                    id item = provider(index);
                    NSError *error = nil;
                    if (!item) {
                        processed++;
                        failed++;
                        failures[@"inaccessible"] =
                            @([failures[@"inaccessible"] unsignedIntegerValue] + 1);
                    } else {
                        NSURL *directory = [NSURL
                            fileURLWithPath:[NSTemporaryDirectory()
                                                stringByAppendingPathComponent:NSUUID.UUID
                                                                                   .UUIDString]
                                isDirectory:YES];
                        BOOL created = [NSFileManager.defaultManager
                                   createDirectoryAtURL:directory
                            withIntermediateDirectories:YES
                                             attributes:@{
                                                 NSFilePosixPermissions : @0700
                                             }
                                                  error:&error];
                        NSArray *files = nil;
                        NSDate *date = nil;
                        BOOL scoped = NO;
                        if (!created)
                            reason = @"local_storage";
                        else if (assets) {
                            PHAsset *asset = item;
                            date = asset.creationDate;
                            files = GSExportAsset(asset, directory, &error);
                        } else {
                            NSURL *url = item;
                            scoped = [url startAccessingSecurityScopedResource];
                            NSDictionary *attr =
                                [NSFileManager.defaultManager attributesOfItemAtPath:url.path
                                                                               error:&error];
                            if (attr) {
                                files = @[ url ];
                                date = attr[NSFileModificationDate];
                            }
                        }
                        if (!reason)
                            reason = GSCheckBatchAccount(
                                batch); // Cloud export may outlive sign-in or cancellation.
                        if (!reason && !files) {
                            if ([error.domain isEqual:NSCocoaErrorDomain] &&
                                error.code == NSFileWriteOutOfSpaceError)
                                reason = @"local_storage";
                            else {
                                processed++;
                                failed++;
                                failures[@"export_failed"] =
                                    @([failures[@"export_failed"] unsignedIntegerValue] + 1);
                            }
                        }
                        if (!reason && files) {
                            state[@"stage"] = @"queueing";
                            GSRecordBatch(state);
                            NSString *job = GSImportFilesForAsset(
                                files, batch.account, quality, date,
                                assets ? [item localIdentifier] : nil, &error);
                            NSString *refused = error.userInfo[@"GSCoreError"];
                            if (job) {
                                processed++;
                                queued++;
                            } else if ([refused isEqual:@"empty_file"] ||
                                       [refused isEqual:@"invalid_request"]) {
                                // This item alone cannot be queued (an empty file, or one
                                // the queue refuses): count it and continue with the rest.
                                processed++;
                                failed++;
                                failures[refused] = @([failures[refused] unsignedIntegerValue] + 1);
                            } else {
                                // Record why (step and the core's reason word; no names).
                                NSString *why = error.userInfo[@"GSCoreError"];
                                if ([error.domain isEqual:GSImportErrorDomain])
                                    state[@"rejectStep"] = @(error.code);
                                if ([why isKindOfClass:NSString.class])
                                    state[@"rejectReason"] = why;
                                reason = [why isEqual:@"no_space"] ? @"local_storage"
                                                                   : @"queue_rejected";
                            }
                        }
                        if (scoped)
                            [item stopAccessingSecurityScopedResource];
                        [NSFileManager.defaultManager removeItemAtURL:directory error:nil];
                    }
                    state[@"processed"] = @(processed);
                    state[@"queued"] = @(queued);
                    state[@"failed"] = @(failed);
                    state[@"remaining"] = @(count - processed);
                    state[@"failureCodes"] = [failures copy];
                    GSRecordBatch(state);
                    NSTimeInterval now = NSProcessInfo.processInfo.systemUptime;
                    if (progress && now - lastUpdate >= 0.25) {
                        lastUpdate = now;
                        NSDictionary *snapshot = [state copy];
                        dispatch_async(dispatch_get_main_queue(), ^{
                            progress(snapshot);
                        });
                    }
                }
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
