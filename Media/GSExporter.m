#import "../Shared/GSLocalization.h"
#import "GSExporter.h"
#import "../Shared/IPCProtocol.h"
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#import <objc/message.h>
#include <errno.h>
#include <math.h>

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
// A still photo whose only original is RAW (ProRAW DNG without a JPEG/HEIC companion).
// GSPreferredResource returns RAW only when no rendered companion exists.
static BOOL GSIsRAWOnly(PHAsset *asset, PHAssetResource *primary) {
    return primary && asset.mediaType == PHAssetMediaTypeImage &&
           !(asset.mediaSubtypes & PHAssetMediaSubtypePhotoLive) &&
           [[UTType typeWithIdentifier:primary.uniformTypeIdentifier]
               conformsToType:UTTypeRAWImage];
}
BOOL GSAssetIsRAWOnly(PHAsset *asset) {
    return asset && GSIsRAWOnly(asset, GSPrimaryResource(asset));
}
// Google Photos decides whether a photo is backed up by the SHA-1 of PhotoKit's
// current rendered image data. For most photos that equals the stored file; for
// ProRAW and some edited or imported photos it does not, so those exact bytes must
// be uploaded for Google Photos to recognise the item. Looked up at run time so the
// test fixtures need no image manager.
// Worker threads only: the result handler may be delivered on the main queue.
NSData *GSRenderedImageData(PHAsset *asset, BOOL allowNetwork, NSString **type) {
    NSCAssert(!NSThread.isMainThread, @"Read the rendered image on a worker");
    if (!asset || asset.mediaType != PHAssetMediaTypeImage ||
        (asset.mediaSubtypes & PHAssetMediaSubtypePhotoLive))
        return nil; // Videos and Live Photos keep their resource bytes.
    Class managerClass = NSClassFromString(@"PHImageManager"),
          optionsClass = NSClassFromString(@"PHImageRequestOptions");
    SEL make = NSSelectorFromString(@"defaultManager"),
        request = NSSelectorFromString(@"requestImageDataAndOrientationForAsset:options:"
                                       @"resultHandler:");
    id manager = [managerClass respondsToSelector:make]
                     ? ((id(*)(id, SEL))objc_msgSend)(managerClass, make)
                     : nil;
    if (!optionsClass || ![manager respondsToSelector:request])
        return nil;
    id options = [optionsClass new];
    [options setValue:@0 forKey:@"version"];      // PHImageRequestOptionsVersionCurrent
    [options setValue:@1 forKey:@"deliveryMode"]; // High quality: the full image data.
    [options setValue:@(allowNetwork) forKey:@"networkAccessAllowed"];
    // Asynchronous with a bound: an iCloud download can stall (see GSWriteCurrentResources).
    __block NSData *data = nil;
    __block NSString *uti = nil;
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    void (^handler)(NSData *, NSString *, uint32_t, NSDictionary *) =
        ^(NSData *result, NSString *kind, uint32_t orientation, NSDictionary *info) {
            data = result;
            uti = kind;
            dispatch_semaphore_signal(done);
        };
    ((int32_t(*)(id, SEL, id, id, id))objc_msgSend)(manager, request, asset, options, handler);
    if (dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, 300 * NSEC_PER_SEC)))
        return nil;
    UTType *format = uti ? [UTType typeWithIdentifier:uti] : nil;
    if (!data.length || !format.preferredFilenameExtension ||
        [format conformsToType:UTTypeRAWImage])
        return nil;
    if (type)
        *type = uti;
    return data;
}
static NSURL *GSWriteRendered(NSData *data, NSString *type, NSURL *directory, NSString *stem) {
    NSString *extension = [UTType typeWithIdentifier:type].preferredFilenameExtension;
    NSURL *url =
        [directory URLByAppendingPathComponent:[(stem.length ? stem : @"rendered")
                                                   stringByAppendingPathExtension:extension]];
    return [data writeToURL:url options:NSDataWritingWithoutOverwriting error:nil] ? url : nil;
}
// iCloud downloads. PhotoKit reports progress only while a resource downloads; a
// download whose progress stops for GSExportStallSeconds is given up (it is retried
// later) instead of holding the export queue for the full GSExportTimeoutSeconds.
NSTimeInterval GSExportTimeoutSeconds = 15 * 60;
NSTimeInterval GSExportStallSeconds = 3 * 60;
NSTimeInterval GSExportWaitStep = 5;
NSString *const GSExportICloudKey = @"GSICloudDownload";
@interface GSDownloadProgress : NSObject
@property (atomic) double fraction;
@property (atomic) NSTimeInterval changed;
@property (atomic) BOOL seen;
@end
@implementation GSDownloadProgress
@end
// The same error, marked as an iCloud download problem.
static NSError *GSMarkICloud(NSError *error) {
    NSMutableDictionary *info = [error.userInfo mutableCopy] ?: [NSMutableDictionary dictionary];
    info[GSExportICloudKey] = @YES;
    return [NSError errorWithDomain:error.domain ?: NSURLErrorDomain code:error.code userInfo:info];
}
BOOL GSExportErrorNeedsICloud(NSError *error) {
    for (NSUInteger depth = 0; error && depth < 4; depth++) {
        if ([error.userInfo[GSExportICloudKey] boolValue])
            return YES;
        NSString *domain = error.domain ?: @"";
        if ([domain isEqual:NSURLErrorDomain] || [domain containsString:@"CloudPhotoLibrary"] ||
            [domain hasPrefix:@"CPL"])
            return YES;
        // PHPhotosErrorNetworkAccessRequired, NetworkError, OperationInterrupted.
        if ([domain isEqual:@"PHPhotosErrorDomain"] &&
            (error.code == 3164 || error.code == 3169 || error.code == 3301))
            return YES;
        id underlying = error.userInfo[NSUnderlyingErrorKey];
        error = [underlying isKindOfClass:NSError.class] ? underlying : nil;
    }
    return NO;
}
static NSArray<NSURL *> *GSWriteCurrentResources(PHAsset *asset, NSURL *directory,
                                                 void (^progress)(double), NSError **error) {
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
    NSUInteger resourceIndex = 0, resourceCount = chosen.count;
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
        GSDownloadProgress *download = [GSDownloadProgress new];
        NSTimeInterval started = NSProcessInfo.processInfo.systemUptime;
        download.changed = started;
        NSUInteger part = resourceIndex++;
        options.progressHandler = ^(double value) {
            // Called on a PhotoKit queue, only while the resource downloads from iCloud.
            if (!isfinite(value))
                return;
            value = fmin(1, fmax(0, value));
            if (!download.seen || value > download.fraction) {
                download.fraction = value;
                download.changed = NSProcessInfo.processInfo.systemUptime;
            }
            download.seen = YES;
            if (progress)
                progress((part + value) / (double)resourceCount);
        };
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
        BOOL timedOut = NO;
        while (dispatch_semaphore_wait(
            done, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(GSExportWaitStep * NSEC_PER_SEC)))) {
            NSTimeInterval now = NSProcessInfo.processInfo.systemUptime;
            BOOL stalled = download.seen && download.fraction < 1 &&
                           now - download.changed >= GSExportStallSeconds;
            if (stalled || now - started >= GSExportTimeoutSeconds) {
                timedOut = YES;
                break;
            }
        }
        if (timedOut) {
            NSError *timeout = [NSError errorWithDomain:NSURLErrorDomain
                                                   code:NSURLErrorTimedOut
                                               userInfo:nil];
            if (error)
                *error = download.seen ? GSMarkICloud(timeout) : timeout;
            return nil;
        }
        if (exportError) {
            if (error)
                *error = download.seen ? GSMarkICloud(exportError) : exportError;
            return nil;
        }
        [files addObject:url];
    }
    NSString *type = nil;
    NSData *rendered = GSRenderedImageData(asset, YES, &type);
    if (!rendered)
        return files; // Without a rendering the stored file is uploaded, as before.
    NSString *stem = primary.originalFilename.lastPathComponent.stringByDeletingPathExtension;
    if (GSIsRAWOnly(asset, primary)) {
        // ProRAW: the rendered image first (what Google Photos recognises as backed
        // up), then the DNG; the queue uploads both as one RAW+JPEG job. Without the
        // rendered image the DNG alone is still uploaded.
        NSURL *url = GSWriteRendered(rendered, type, directory, stem);
        if (url)
            [files insertObject:url atIndex:0];
    } else if (![rendered isEqualToData:[NSData dataWithContentsOfURL:files[0]
                                                              options:NSDataReadingMappedIfSafe
                                                                error:nil]]) {
        // An edited or imported photo whose stored file is not what Google Photos
        // fingerprints: upload the rendering, as Google Photos' own backup does.
        [NSFileManager.defaultManager removeItemAtURL:files[0] error:nil];
        NSURL *url = GSWriteRendered(rendered, type, directory, stem);
        if (!url) {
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
        files[0] = url;
    }
    return files;
}
NSArray<NSURL *> *GSExportAsset(PHAsset *asset, NSURL *directory, NSError **error) {
    return GSExportAssetWithProgress(asset, directory, nil, error);
}
NSArray<NSURL *> *GSExportAssetWithProgress(PHAsset *asset, NSURL *directory,
                                            void (^progress)(double fraction), NSError **error) {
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
            files = GSWriteCurrentResources(asset, directory, progress, &failure);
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
// Free bytes iOS can make available (it can purge caches), or -1 if unknown.
static long long GSAvailableSpace(void) {
    NSURL *support = [NSFileManager.defaultManager URLsForDirectory:NSApplicationSupportDirectory
                                                          inDomains:NSUserDomainMask]
                         .firstObject;
    NSNumber *free = nil;
    if (![support getResourceValue:&free
                            forKey:NSURLVolumeAvailableCapacityForImportantUsageKey
                             error:nil] ||
        ![free isKindOfClass:NSNumber.class] || free.longLongValue <= 0)
        return -1;
    return free.longLongValue;
}
static BOOL GSEnoughSpace(long long bytes) {
    long long free = GSAvailableSpace();
    if (free < 0)
        return YES; // Unknown: let the copy itself report a full disk.
    return bytes + GSFreeSpaceMargin <= free;
}
long long GSRemoteDownloadLimit(void) {
    long long free = GSAvailableSpace();
    if (free < 0)
        return -1;
    // The download and then its copy in the queue both need room, plus the margin.
    return MAX(0LL, (free - GSFreeSpaceMargin) / 2);
}
NSString *GSImportFilesForAsset(NSArray<NSURL *> *files, NSString *account, NSString *quality,
                                NSDate *date, NSString *asset, NSError **error) {
    return GSImportFilesWithOptions(files, account, quality, date, asset, nil, error);
}
NSString *GSImportFilesWithOptions(NSArray<NSURL *> *files, NSString *account, NSString *quality,
                                   NSDate *date, NSString *asset, NSDictionary *options,
                                   NSError **error) {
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
    NSMutableDictionary *request = [@{
        @"op" : @"begin",
        @"account" : account ?: @"",
        @"quality" : quality ?: @"original",
        @"timestamp" : @((long long)(date ?: NSDate.date).timeIntervalSince1970),
        @"resources" : resources,
        @"asset" : asset.length <= 255 ? (asset ?: @"") : @""
    } mutableCopy];
    if ([options[@"reupload"] boolValue])
        request[@"reupload"] = @YES;
    NSDictionary *begin = GSRequest(request, &beginError);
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
