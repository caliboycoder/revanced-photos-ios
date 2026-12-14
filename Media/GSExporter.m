#import "../Shared/GSLocalization.h"
#import "GSExporter.h"
#import "../Shared/IPCProtocol.h"
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#include <errno.h>

static PHAssetResource *GSPreferredResource(NSArray<PHAssetResource *> *resources,
                                            NSArray<NSNumber *> *types) {
    PHAssetResource *raw = nil;
    for (NSNumber *type in types)
        for (PHAssetResource *resource in resources) {
            if (resource.type != type.integerValue)
                continue;
            UTType *format = [UTType typeWithIdentifier:resource.uniformTypeIdentifier];
            if ([format conformsToType:UTTypeRAWImage]) {
                if (!raw)
                    raw = resource;
            } else
                return resource;
        }
    return raw; // Preserve RAW when no rendered/JPEG companion exists.
}
static PHAssetResource *GSPrimaryOf(PHAsset *asset, NSArray<PHAssetResource *> *resources) {
    return GSPreferredResource(
        resources, asset.mediaType == PHAssetMediaTypeVideo
                       ? @[ @(PHAssetResourceTypeFullSizeVideo), @(PHAssetResourceTypeVideo) ]
                       : @[
                             @(PHAssetResourceTypeFullSizePhoto), @(PHAssetResourceTypePhoto),
                             @(PHAssetResourceTypeAlternatePhoto)
                         ]);
}
PHAssetResource *GSPrimaryResource(PHAsset *asset) {
    return asset ? GSPrimaryOf(asset, [PHAssetResource assetResourcesForAsset:asset]) : nil;
}
static NSArray<NSURL *> *GSWriteCurrentResources(PHAsset *asset, NSURL *directory,
                                                 NSError **error) {
    NSArray *resources = [PHAssetResource assetResourcesForAsset:asset];
    NSMutableArray *chosen = [NSMutableArray array];
    PHAssetResource *primary = GSPrimaryOf(asset, resources);
    if (primary)
        [chosen addObject:primary];
    if (primary && asset.mediaType == PHAssetMediaTypeImage &&
        !(asset.mediaSubtypes & PHAssetMediaSubtypePhotoLive) &&
        ![[UTType typeWithIdentifier:primary.uniformTypeIdentifier]
            conformsToType:UTTypeRAWImage]) {
        // Keep the current rendered image and its untouched RAW companion.
        for (PHAssetResource *resource in resources)
            if (resource != primary &&
                (resource.type == PHAssetResourceTypePhoto ||
                 resource.type == PHAssetResourceTypeAlternatePhoto) &&
                [[UTType typeWithIdentifier:resource.uniformTypeIdentifier]
                    conformsToType:UTTypeRAWImage]) {
                [chosen addObject:resource];
                break;
            }
    }
    if (asset.mediaSubtypes & PHAssetMediaSubtypePhotoLive) {
        // Edited components must belong to the same rendition. Never pair an
        // edited still with the unedited movie or silently upload the original.
        PHAssetResource *movie =
            GSPreferredResource(resources, primary.type == PHAssetResourceTypeFullSizePhoto
                                               ? @[ @(PHAssetResourceTypeFullSizePairedVideo) ]
                                               : @[ @(PHAssetResourceTypePairedVideo) ]);
        if (movie)
            [chosen addObject:movie];
    }
    if (!chosen.count ||
        ((asset.mediaSubtypes & PHAssetMediaSubtypePhotoLive) && chosen.count != 2)) {
        if (error)
            *error = [NSError errorWithDomain:@"Gunshot"
                                         code:2
                                     userInfo:@{
                                         NSLocalizedDescriptionKey :
                                             GSL(@"Original media resources are unavailable.")
                                     }];
        return nil;
    }
    NSMutableArray *files = [NSMutableArray array];
    for (PHAssetResource *r in chosen) {
        NSURL *url = [directory URLByAppendingPathComponent:r.originalFilename.lastPathComponent];
        if ([NSFileManager.defaultManager fileExistsAtPath:url.path]) {
            // Two resources with one file name (issue #77): report it instead of failing silently.
            if (error)
                *error =
                    [NSError errorWithDomain:@"Gunshot"
                                        code:3
                                    userInfo:@{
                                        NSLocalizedDescriptionKey :
                                            GSL(@"Original media resources are unavailable.")
                                    }];
            return nil;
        }
        PHAssetResourceRequestOptions *options = [PHAssetResourceRequestOptions new];
        options.networkAccessAllowed = YES;
        dispatch_semaphore_t done = dispatch_semaphore_create(0);
        __block NSError *exportError = nil;
        [PHAssetResourceManager.defaultManager writeDataForAssetResource:r
                                                                  toFile:url
                                                                 options:options
                                                       completionHandler:^(NSError *e) {
                                                           exportError = e;
                                                           dispatch_semaphore_signal(done);
                                                       }];
        // iCloud downloads can stall; do not block the export queue forever (issue #77).
        if (dispatch_semaphore_wait(done,
                                    dispatch_time(DISPATCH_TIME_NOW, 15 * 60 * NSEC_PER_SEC))) {
            if (error)
                *error = [NSError errorWithDomain:NSURLErrorDomain
                                             code:NSURLErrorTimedOut
                                         userInfo:nil];
            return nil;
        }
        if (exportError) {
            if (error)
                *error = exportError;
            return nil;
        }
        [files addObject:url];
    }
    return files;
}
NSArray<NSURL *> *GSExportAsset(PHAsset *asset, NSURL *directory, NSError **error) {
    // Native backup may schedule many assets simultaneously. Keep PhotoKit/cloud
    // resource preparation bounded across native, album, picker and share routes;
    // this does not change the queue's network upload concurrency.
    NSCAssert(!NSThread.isMainThread, @"Export originals on a worker");
    static dispatch_queue_t exports;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        exports =
            dispatch_queue_create("dev.tqmane.gunshot.original-export", DISPATCH_QUEUE_SERIAL);
    });
    __block NSArray *files = nil;
    __block NSError *failure = nil;
    dispatch_sync(exports, ^{
        @autoreleasepool {
            files = GSWriteCurrentResources(asset, directory, &failure);
        }
    });
    if (error)
        *error = failure;
    return files;
}
NSString *GSImportFiles(NSArray<NSURL *> *files, NSString *account, NSString *quality, NSDate *date,
                        NSError **error) {
    return GSImportFilesForAsset(files, account, quality, date, nil, error);
}
// Which step of copying a file into the queue failed (GSImportErrorDomain codes), with
// the core's reason word when it refused, so a stopped batch can say why.
NSString *const GSImportErrorDomain = @"Gunshot.Import";
static NSError *GSImportStepError(GSImportStep step, NSError *underlying) {
    NSMutableDictionary *info = [NSMutableDictionary dictionary];
    if (underlying)
        info[NSUnderlyingErrorKey] = underlying;
    NSString *core = underlying.userInfo[@"GSCoreError"];
    if ([core isKindOfClass:NSString.class])
        info[@"GSCoreError"] = core;
    else if (step == GSImportStepFreeSpace ||
             ([underlying.domain isEqual:NSCocoaErrorDomain] &&
              underlying.code == NSFileWriteOutOfSpaceError) ||
             ([underlying.domain isEqual:NSPOSIXErrorDomain] && underlying.code == ENOSPC))
        info[@"GSCoreError"] = @"no_space";
    return [NSError errorWithDomain:GSImportErrorDomain code:step userInfo:info];
}
// The queue keeps a full copy of each file until it is uploaded; leave room for
// Google Photos and iOS. Available capacity includes space iOS can free.
static const long long GSFreeSpaceMargin = 512LL * 1024 * 1024;
static BOOL GSEnoughSpace(long long bytes) {
    NSURL *support = [NSFileManager.defaultManager URLsForDirectory:NSApplicationSupportDirectory
                                                          inDomains:NSUserDomainMask]
                         .firstObject;
    NSNumber *free = nil;
    if (![support getResourceValue:&free
                            forKey:NSURLVolumeAvailableCapacityForImportantUsageKey
                             error:nil] ||
        ![free isKindOfClass:NSNumber.class] || free.longLongValue <= 0)
        return YES; // Unknown: let the copy itself report a full disk.
    return bytes + GSFreeSpaceMargin <= free.longLongValue;
}
NSString *GSImportFilesForAsset(NSArray<NSURL *> *files, NSString *account, NSString *quality,
                                NSDate *date, NSString *asset, NSError **error) {
    NSMutableArray *resources = [NSMutableArray array];
    NSMutableArray<NSURL *> *nonEmpty = [NSMutableArray array];
    long long totalBytes = 0;
    for (NSURL *u in files) {
        NSError *attributesError = nil;
        NSDictionary *attrs =
            [NSFileManager.defaultManager attributesOfItemAtPath:u.path error:&attributesError];
        if (!attrs || ![attrs[NSFileType] isEqual:NSFileTypeRegular]) {
            if (error)
                *error = GSImportStepError(GSImportStepFileInfo, attributesError);
            return nil;
        }
        // Google cannot store an empty (0 KB) file and the queue refuses one. Leave out
        // empty parts of an item; refuse the item only when nothing is left.
        if ([attrs[NSFileSize] longLongValue] <= 0)
            continue;
        totalBytes += [attrs[NSFileSize] longLongValue];
        [nonEmpty addObject:u];
        [resources addObject:@{@"name" : u.lastPathComponent, @"size" : attrs[NSFileSize]}];
    }
    if (!nonEmpty.count) {
        if (error)
            *error = [NSError errorWithDomain:GSImportErrorDomain
                                         code:GSImportStepFileInfo
                                     userInfo:@{@"GSCoreError" : @"empty_file"}];
        return nil;
    }
    files = nonEmpty;
    if (!GSEnoughSpace(totalBytes)) {
        if (error)
            *error = GSImportStepError(GSImportStepFreeSpace, nil);
        return nil;
    }
    NSError *beginError = nil;
    NSDictionary *begin = GSRequest(
        @{
            @"op" : @"begin",
            @"account" : account ?: @"",
            @"quality" : quality ?: @"original",
            @"timestamp" : @((long long)(date ?: NSDate.date).timeIntervalSince1970),
            @"resources" : resources,
            @"asset" : asset.length <= 255 ? (asset ?: @"") : @""
        },
        &beginError);
    NSString *identifier = begin[@"id"];
    if (!identifier) {
        if (error)
            *error = GSImportStepError(GSImportStepBegin, beginError);
        return nil;
    }
    BOOL success = NO;
    // Retain failures before each chunk's autorelease pool drains. Writing the
    // caller's autoreleasing out parameter inside that pool leaves a dangling
    // NSError during ARC writeback in the native backup worker (#70).
    NSError *failure = nil;
    GSImportStep step = GSImportStepOpen;
    @try {
        for (NSUInteger i = 0; i < files.count; i++) {
            step = GSImportStepOpen;
            NSFileHandle *f = [NSFileHandle fileHandleForReadingFromURL:files[i] error:&failure];
            if (!f)
                return nil;
            @try {
                unsigned long long offset = 0;
                while (YES) {
                    @autoreleasepool {
                        step = GSImportStepRead;
                        NSData *chunk = [f readDataUpToLength:32768 error:&failure];
                        if (!chunk)
                            return nil;
                        if (!chunk.length)
                            break;
                        step = GSImportStepAppend;
                        if (!GSRequest(
                                @{
                                    @"op" : @"append",
                                    @"id" : identifier,
                                    @"index" : @(i),
                                    @"offset" : @(offset),
                                    @"data" : [chunk base64EncodedStringWithOptions:0]
                                },
                                &failure))
                            return nil;
                        offset += chunk.length;
                    }
                }
            } @finally {
                [f closeAndReturnError:nil];
            }
        }
        step = GSImportStepSeal;
        NSDictionary *sealed = GSRequest(@{@"op" : @"seal", @"id" : identifier}, &failure);
        success = sealed != nil;
        return sealed[@"id"];
    } @finally {
        if (error)
            *error = success ? nil : GSImportStepError(step, failure);
        if (!success)
            GSRequest(@{@"op" : @"cancel", @"id" : identifier}, nil);
    }
}
