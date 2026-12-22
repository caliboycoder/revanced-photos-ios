#import "../Media/GSBatchImport.h"
#import "../Media/GSExporter.h"
#include <assert.h>
#include <stdatomic.h>

// Exercise the real PhotoKit exporter, 32 KiB IPC importer and batch worker.
// Opaque bytes stand in for PhotoKit originals; no codec or network is mocked
// as successfully decoding these bytes.
static NSUInteger Queued, Written;
static BOOL IncludeUnreadable;
static atomic_int ActiveExports, PeakExports;
static NSArray *ExpectedResources;
static BOOL ResourceDiffers; // The stored photo is not PhotoKit's current rendering.
static atomic_int RenderRequests;
static NSArray *FixtureResources;
static BOOL RejectAppend;
// iCloud download behaviour of writeData (asynchronous, like PhotoKit).
typedef NS_ENUM(NSInteger, DownloadMode) {
    DownloadNone,      // Local file: written at once.
    DownloadStall,     // Progress 20 %, then nothing.
    DownloadSlow,      // Progress keeps rising for longer than the stall limit, then done.
    DownloadLocalSlow, // No progress (local), takes longer than the stall limit, then done.
    DownloadFails,     // Progress 40 %, then a PhotoKit error.
};
static DownloadMode Download;
extern NSTimeInterval GSExportTimeoutSeconds, GSExportStallSeconds, GSExportWaitStep;
static BOOL AlbumBatchHeld;
static BOOL RunningBatch;
static NSMutableArray<NSMutableData *> *Received;
static NSData *OriginalBytes(BOOL movie) {
    NSMutableData *bytes = [NSMutableData dataWithLength:70013];
    uint8_t *p = bytes.mutableBytes;
    for (NSUInteger i = 0; i < bytes.length; i++)
        p[i] = (uint8_t)(i * 17 + (movie ? 3 : 7));
    memcpy(p,
           "\0\0\0\x18"
           "ftyp",
           8);
    memcpy(p + 8, movie ? "qt  " : "heic", 4);
    return bytes;
}
@implementation PHAsset
+ (PHFetchResult *)fetchAssetsWithLocalIdentifiers:(NSArray *)ids options:(id)options {
    assert(NO);
    return nil;
}
@end
@interface PHAssetResource ()
@property (nonatomic) BOOL unreadable;
@end
@implementation PHAssetResource
+ (NSArray *)assetResourcesForAsset:(PHAsset *)asset {
    if (FixtureResources)
        return FixtureResources;
    PHAssetResource *photo = [PHAssetResource new];
    photo.type = PHAssetResourceTypePhoto;
    photo.uniformTypeIdentifier = @"public.heic";
    photo.originalFilename =
        asset.localIdentifier.intValue % 2 ? @"original.HEIC" : @"original.heif";
    photo.unreadable = IncludeUnreadable && asset.localIdentifier.intValue == 30;
    if (asset.mediaSubtypes & PHAssetMediaSubtypePhotoLive) {
        PHAssetResource *video = [PHAssetResource new];
        video.type = PHAssetResourceTypePairedVideo;
        video.uniformTypeIdentifier = @"com.apple.quicktime-movie";
        video.originalFilename = @"original.MOV";
        return @[ photo, video ];
    }
    return @[ photo ];
}
@end
@implementation PHAssetResourceRequestOptions
@end
// PhotoKit's current rendering, which Google Photos fingerprints.
@interface PHImageRequestOptions : NSObject
@property (nonatomic) NSInteger version, deliveryMode;
@property (nonatomic) BOOL networkAccessAllowed;
@end
@implementation PHImageRequestOptions
@end
@interface PHImageManager : NSObject
@end
@implementation PHImageManager
+ (instancetype)defaultManager {
    return [self new];
}
- (int32_t)requestImageDataAndOrientationForAsset:(PHAsset *)asset
                                          options:(PHImageRequestOptions *)options
                                    resultHandler:(void (^)(NSData *, NSString *, uint32_t,
                                                            NSDictionary *))handler {
    assert(!NSThread.isMainThread);
    assert(options.version == 0 && options.deliveryMode == 1 && options.networkAccessAllowed);
    // Only still, non-Live photos are rendered.
    assert(asset.mediaType == PHAssetMediaTypeImage &&
           !(asset.mediaSubtypes & PHAssetMediaSubtypePhotoLive));
    atomic_fetch_add(&RenderRequests, 1);
    handler(OriginalBytes(NO), @"public.heic", 1, nil);
    return 1;
}
@end
@implementation PHAssetResourceManager
+ (instancetype)defaultManager {
    static id manager;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        manager = [self new];
    });
    return manager;
}
- (void)writeDataForAssetResource:(PHAssetResource *)resource
                           toFile:(NSURL *)url
                          options:(PHAssetResourceRequestOptions *)options
                completionHandler:(void (^)(NSError *))completion {
    assert(!NSThread.isMainThread && options.networkAccessAllowed);
    int active = atomic_fetch_add(&ActiveExports, 1) + 1;
    if (active > atomic_load(&PeakExports))
        atomic_store(&PeakExports, active);
    assert(active == 1);
    [NSThread sleepForTimeInterval:0.001];
    atomic_fetch_sub(&ActiveExports, 1);
    if (Download != DownloadNone) {
        DownloadMode mode = Download;
        void (^handler)(double) = options.progressHandler;
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
            if (mode == DownloadStall) {
                handler(0.2);
                return; // Never completes.
            }
            if (mode == DownloadFails) {
                handler(0.4);
                completion([NSError errorWithDomain:@"private-resource-error"
                                               code:81
                                           userInfo:nil]);
                return;
            }
            for (int step = 1; step <= 8; step++) {
                [NSThread sleepForTimeInterval:0.1];
                if (mode == DownloadSlow)
                    handler(step / 8.0);
            }
            [OriginalBytes(NO) writeToURL:url atomically:NO];
            completion(nil);
        });
        return;
    }
    if (resource.unreadable) {
        completion([NSError errorWithDomain:@"private-resource-error" code:99 userInfo:nil]);
        return;
    }
    assert([url.lastPathComponent isEqual:resource.originalFilename]);
    Written++;
    NSError *error = nil;
    BOOL movie = resource.type == PHAssetResourceTypePairedVideo ||
                 resource.type == PHAssetResourceTypeFullSizePairedVideo ||
                 resource.type == PHAssetResourceTypeVideo ||
                 resource.type == PHAssetResourceTypeFullSizeVideo;
    NSMutableData *bytes = [OriginalBytes(movie) mutableCopy];
    if (ResourceDiffers && !movie &&
        ![resource.uniformTypeIdentifier isEqual:@"com.adobe.raw-image"])
        ((uint8_t *)bytes.mutableBytes)[bytes.length - 1] ^= 0xff;
    [bytes writeToURL:url options:0 error:&error];
    completion(error);
}
@end
BOOL GSNativeIdentityMatches(NSString *identifier) {
    assert(NSThread.isMainThread);
    return [identifier isEqual:@"fixture"];
}
NSDictionary *GSRequest(NSDictionary *request, NSError **error) {
    assert(!NSThread.isMainThread);
    NSString *op = request[@"op"];
    if ([op isEqual:@"accounts"])
        return @{@"selected" : @"fixture@example.com"};
    if ([op isEqual:@"options"])
        return @{@"quality" : @"original"};
    if ([op isEqual:@"backlog"])
        return @{@"items" : @0, @"bytes" : @0};
    if ([op isEqual:@"album_batch"]) {
        AlbumBatchHeld = [request[@"confirm"] boolValue];
        return @{};
    }
    if ([op isEqual:@"begin"]) {
        if (RunningBatch)
            assert(AlbumBatchHeld);
        assert([request[@"quality"] isEqual:@"original"] &&
               [request[@"account"] isEqual:@"fixture@example.com"] &&
               [request[@"timestamp"] longLongValue] == 123);
        ExpectedResources = request[@"resources"];
        Received = [NSMutableArray array];
        for (NSDictionary *resource in ExpectedResources) {
            assert([resource[@"size"] intValue] == 70013);
            [Received addObject:[NSMutableData data]];
        }
        return @{@"id" : @"fixture-job"};
    }
    if ([op isEqual:@"append"]) {
        if (RejectAppend) {
            if (error)
                *error = [NSError errorWithDomain:@"fixture-chunk-failure" code:70 userInfo:nil];
            return nil;
        }
        NSMutableData *bytes = Received [[request [@"index"] unsignedIntegerValue]];
        assert(bytes.length == [request[@"offset"] unsignedIntegerValue]);
        NSData *chunk = [[NSData alloc] initWithBase64EncodedString:request[@"data"] options:0];
        assert(chunk.length > 0 && chunk.length <= 32768);
        [bytes appendData:chunk];
        return @{};
    }
    if ([op isEqual:@"seal"]) {
        for (NSUInteger i = 0; i < Received.count; i++) {
            BOOL movie = [ExpectedResources[i][@"name"] isEqual:@"original.MOV"];
            assert([Received[i] isEqual:OriginalBytes(movie)]);
        }
        Queued++;
        return @{@"id" : @"fixture-job"};
    }
    if ([op isEqual:@"cancel"])
        return @{};
    assert(NO);
    return nil;
}
static PHAssetResource *Resource(PHAssetResourceType type, NSString *name, NSString *uti) {
    PHAssetResource *resource = [PHAssetResource new];
    resource.type = type;
    resource.originalFilename = name;
    resource.uniformTypeIdentifier = uti;
    return resource;
}
static void CheckRendition(NSArray *resources, PHAssetMediaType media, BOOL live, NSArray *names) {
    FixtureResources = resources;
    PHAsset *asset = [PHAsset new];
    asset.mediaType = media;
    asset.mediaSubtypes = live ? PHAssetMediaSubtypePhotoLive : 0;
    NSURL *directory =
        [NSURL fileURLWithPath:[NSTemporaryDirectory()
                                   stringByAppendingPathComponent:NSUUID.UUID.UUIDString]];
    assert([NSFileManager.defaultManager createDirectoryAtURL:directory
                                  withIntermediateDirectories:YES
                                                   attributes:nil
                                                        error:nil]);
    NSError *error = nil;
    NSArray *files = GSExportAsset(asset, directory, &error);
    if (names) {
        assert(!error && [[files valueForKey:@"lastPathComponent"] isEqual:names]);
        if (!live && media == PHAssetMediaTypeImage) {
            NSUInteger before = Queued;
            assert(GSImportFiles(files, @"fixture@example.com", @"original",
                                 [NSDate dateWithTimeIntervalSince1970:123], &error));
            assert(Queued == before + 1 && ExpectedResources.count == names.count);
            RejectAppend = YES;
            assert(!GSImportFiles(files, @"fixture@example.com", @"original",
                                  [NSDate dateWithTimeIntervalSince1970:123], &error));
            // This read used to retain a freed NSError after the chunk pool drained.
            // The failed step wraps the original error (read through ARC writeback).
            NSError *cause = error.userInfo[NSUnderlyingErrorKey];
            assert([error.domain isEqual:GSImportErrorDomain] && error.code == GSImportStepAppend);
            assert([cause.domain isEqual:@"fixture-chunk-failure"] && cause.code == 70);
            RejectAppend = NO;
        }
    } else
        assert(!files && error);
    [NSFileManager.defaultManager removeItemAtURL:directory error:nil];
    FixtureResources = nil;
}
static NSDictionary *Run(void) {
    RunningBatch = YES;
    __block NSDictionary *done = nil;
    assert(GSStartBatchImport(
        60, @"album", YES,
        ^id(NSUInteger index) {
            PHAsset *asset = [PHAsset new];
            asset.localIdentifier = [NSString stringWithFormat:@"%lu", (unsigned long)index];
            asset.creationDate = [NSDate dateWithTimeIntervalSince1970:123];
            asset.mediaType = PHAssetMediaTypeImage;
            if (index == 5)
                asset.mediaSubtypes = PHAssetMediaSubtypePhotoLive;
            return asset;
        },
        @"fixture@example.com", @"fixture", nil,
        ^(NSDictionary *state) {
            done = state;
        }));
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:20];
    while (!done && deadline.timeIntervalSinceNow > 0)
        [NSRunLoop.currentRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.001]];
    assert(done && !AlbumBatchHeld);
    RunningBatch = NO;
    return done;
}
int main(void) {
    @autoreleasepool {
        NSDictionary *result = Run();
        assert(Queued == 60 && Written == 61 && [result[@"queued"] intValue] == 60 &&
               [result[@"failed"] intValue] == 0);
        IncludeUnreadable = YES;
        result = Run();
        assert(Queued == 119 && [result[@"queued"] intValue] == 59 &&
               [result[@"failed"] intValue] == 1 && [result[@"remaining"] intValue] == 0);
        assert([result[@"failureCodes"][@"export_failed"] intValue] == 1);
        IncludeUnreadable = NO;
        dispatch_group_t group = dispatch_group_create();
        for (NSUInteger i = 0; i < 60; i++)
            dispatch_group_async(group, dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
                @autoreleasepool {
                    PHAsset *asset = [PHAsset new];
                    asset.mediaType = PHAssetMediaTypeImage;
                    asset.localIdentifier = @"native";
                    NSURL *directory = [NSURL
                        fileURLWithPath:[NSTemporaryDirectory()
                                            stringByAppendingPathComponent:NSUUID.UUID.UUIDString]
                            isDirectory:YES];
                    assert([NSFileManager.defaultManager createDirectoryAtURL:directory
                                                  withIntermediateDirectories:YES
                                                                   attributes:nil
                                                                        error:nil]);
                    NSArray *files = GSExportAsset(asset, directory, nil);
                    assert(files.count == 1);
                    assert([[NSData dataWithContentsOfURL:files[0]] isEqual:OriginalBytes(NO)]);
                    [NSFileManager.defaultManager removeItemAtURL:directory error:nil];
                }
            });
        assert(dispatch_group_wait(group, dispatch_time(DISPATCH_TIME_NOW, 10 * NSEC_PER_SEC)) ==
               0);
        assert(atomic_load(&PeakExports) == 1);
        dispatch_group_async(group, dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
            PHAssetResource *raw =
                Resource(PHAssetResourceTypePhoto, @"original.DNG", @"com.adobe.raw-image");
            PHAssetResource *jpeg =
                Resource(PHAssetResourceTypeAlternatePhoto, @"original.JPG", @"public.jpeg");
            PHAssetResource *edited =
                Resource(PHAssetResourceTypeFullSizePhoto, @"edited.HEIC", @"public.heic");
            PHAssetResource *movie = Resource(PHAssetResourceTypePairedVideo, @"original.MOV",
                                              @"com.apple.quicktime-movie");
            PHAssetResource *editedMovie = Resource(PHAssetResourceTypeFullSizePairedVideo,
                                                    @"edited.MOV", @"com.apple.quicktime-movie");
            CheckRendition(
                @[ Resource(PHAssetResourceTypePhoto, @"original.HEIC", @"public.heic") ],
                PHAssetMediaTypeImage, NO, @[ @"original.HEIC" ]);
            CheckRendition(@[ raw, jpeg ], PHAssetMediaTypeImage, NO,
                           @[ @"original.JPG", @"original.DNG" ]);
            CheckRendition(@[ jpeg, raw ], PHAssetMediaTypeImage, NO,
                           @[ @"original.JPG", @"original.DNG" ]);
            CheckRendition(@[ raw, jpeg, edited ], PHAssetMediaTypeImage, NO,
                           @[ @"edited.HEIC", @"original.DNG" ]);
            raw.unreadable = YES;
            CheckRendition(@[ raw, jpeg ], PHAssetMediaTypeImage, NO, nil);
            raw.unreadable = NO;
            // ProRAW: the rendered current image (what Google Photos fingerprints) and the DNG.
            CheckRendition(@[ raw ], PHAssetMediaTypeImage, NO,
                           @[ @"original.heic", @"original.DNG" ]);
            CheckRendition(@[ jpeg, edited ], PHAssetMediaTypeImage, NO, @[ @"edited.HEIC" ]);
            // A stored photo that differs from the current rendering (edited/imported) is
            // replaced by the rendering Google Photos fingerprints, even on a name clash.
            ResourceDiffers = YES;
            CheckRendition(@[ Resource(PHAssetResourceTypePhoto, @"photo.JPG", @"public.jpeg") ],
                           PHAssetMediaTypeImage, NO, @[ @"photo.heic" ]);
            CheckRendition(@[ Resource(PHAssetResourceTypePhoto, @"same.HEIC", @"public.heic") ],
                           PHAssetMediaTypeImage, NO, @[ @"same.heic" ]);
            // RAW+JPEG: the rendering replaces the JPEG; the DNG stays.
            CheckRendition(@[ raw, jpeg ], PHAssetMediaTypeImage, NO,
                           @[ @"original.heic", @"original.DNG" ]);
            ResourceDiffers = NO;
            CheckRendition(@[ jpeg, movie, editedMovie, edited ], PHAssetMediaTypeImage, YES,
                           @[ @"edited.HEIC", @"edited.MOV" ]);
            CheckRendition(@[ jpeg, movie, edited ], PHAssetMediaTypeImage, YES, nil);
            CheckRendition(
                @[
                    Resource(PHAssetResourceTypeVideo, @"original.MOV",
                             @"com.apple.quicktime-movie"),
                    Resource(PHAssetResourceTypeFullSizeVideo, @"edited.MOV",
                             @"com.apple.quicktime-movie")
                ],
                PHAssetMediaTypeVideo, NO, @[ @"edited.MOV" ]);
        });
        assert(dispatch_group_wait(group, dispatch_time(DISPATCH_TIME_NOW, 10 * NSEC_PER_SEC)) ==
               0);
        // iCloud downloads: a stalled download gives up early and is marked for retry; a
        // slow but moving download and a slow local copy are not cut off.
        dispatch_group_async(group, dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
            GSExportStallSeconds = 0.3;
            GSExportWaitStep = 0.02;
            FixtureResources =
                @[ Resource(PHAssetResourceTypeVideo, @"cloud.MOV", @"com.apple.quicktime-movie") ];
            NSString *root =
                [NSTemporaryDirectory() stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
            __block NSUInteger round = 0;
            NSURL * (^fresh)(void) = ^NSURL * {
                NSURL *d = [NSURL
                    fileURLWithPath:[root stringByAppendingPathComponent:
                                              [NSString stringWithFormat:@"%lu",
                                                                         (unsigned long)round++]]];
                assert([NSFileManager.defaultManager createDirectoryAtURL:d
                                              withIntermediateDirectories:YES
                                                               attributes:nil
                                                                    error:nil]);
                return d;
            };
            PHAsset *asset = [PHAsset new];
            asset.mediaType = PHAssetMediaTypeVideo; // No rendered image for this check.
            NSError *error = nil;
            Download = DownloadStall;
            NSDate *start = NSDate.date;
            assert(!GSExportAsset(asset, fresh(), &error));
            assert([error.domain isEqual:NSURLErrorDomain] && error.code == NSURLErrorTimedOut &&
                   GSExportErrorNeedsICloud(error) && -start.timeIntervalSinceNow < 3);
            Download = DownloadSlow;
            NSMutableArray<NSNumber *> *seen = [NSMutableArray array];
            NSArray *files = GSExportAssetWithProgress(
                asset, fresh(),
                ^(double fraction) {
                    @synchronized(seen) {
                        [seen addObject:@(fraction)];
                    }
                },
                &error);
            assert(files.count == 1);
            @synchronized(seen) {
                assert(seen.count == 8 && [seen.lastObject doubleValue] == 1);
                for (NSUInteger i = 1; i < seen.count; i++)
                    assert([seen[i] doubleValue] > [seen[i - 1] doubleValue]);
            }
            Download = DownloadLocalSlow;
            error = nil;
            assert(GSExportAsset(asset, fresh(), &error).count == 1 && !error);
            Download = DownloadFails;
            assert(!GSExportAsset(asset, fresh(), &error));
            assert([error.domain isEqual:@"private-resource-error"] && error.code == 81 &&
                   GSExportErrorNeedsICloud(error));
            // Without a download the same error is not an iCloud problem; network errors
            // and PhotoKit network codes are.
            assert(!GSExportErrorNeedsICloud([NSError errorWithDomain:@"private-resource-error"
                                                                 code:81
                                                             userInfo:nil]));
            assert(GSExportErrorNeedsICloud([NSError errorWithDomain:@"PHPhotosErrorDomain"
                                                                code:3169
                                                            userInfo:nil]));
            assert(GSExportErrorNeedsICloud([NSError
                errorWithDomain:@"x"
                           code:1
                       userInfo:@{
                           NSUnderlyingErrorKey : [NSError errorWithDomain:NSURLErrorDomain
                                                                      code:-1009
                                                                  userInfo:nil]
                       }]));
            assert(!GSExportErrorNeedsICloud(nil));
            // The overall limit still applies when no progress arrives at all (iCloud never
            // started, for example offline); that is worth one retry too.
            GSExportTimeoutSeconds = 0.3;
            Download = DownloadLocalSlow;
            assert(!GSExportAsset(asset, fresh(), &error));
            assert(error.code == NSURLErrorTimedOut && GSExportErrorNeedsICloud(error));
            GSExportTimeoutSeconds = 15 * 60;
            GSExportStallSeconds = 3 * 60;
            GSExportWaitStep = 5;
            Download = DownloadNone;
            FixtureResources = nil;
            [NSThread sleepForTimeInterval:1]; // Let the abandoned fixture writes finish.
            [NSFileManager.defaultManager removeItemAtPath:root error:nil];
        });
        assert(dispatch_group_wait(group, dispatch_time(DISPATCH_TIME_NOW, 20 * NSEC_PER_SEC)) ==
               0);
        // An empty (0 KB) file is never sent to the queue: alone it refuses the item as
        // empty_file before begin; next to a real file it is left out.
        dispatch_group_async(group, dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
            NSURL *directory =
                [NSURL fileURLWithPath:[NSTemporaryDirectory()
                                           stringByAppendingPathComponent:NSUUID.UUID.UUIDString]];
            assert([NSFileManager.defaultManager createDirectoryAtURL:directory
                                          withIntermediateDirectories:YES
                                                           attributes:nil
                                                                error:nil]);
            NSURL *photo = [directory URLByAppendingPathComponent:@"original.heic"];
            NSURL *empty = [directory URLByAppendingPathComponent:@"original.MOV"];
            assert([OriginalBytes(NO) writeToURL:photo atomically:YES]);
            assert([NSData.data writeToURL:empty atomically:YES]);
            NSUInteger before = Queued;
            ExpectedResources = nil;
            NSError *error = nil;
            assert(!GSImportFiles(@[ empty ], @"fixture@example.com", @"original",
                                  [NSDate dateWithTimeIntervalSince1970:123], &error));
            assert([error.domain isEqual:GSImportErrorDomain] &&
                   error.code == GSImportStepFileInfo &&
                   [error.userInfo[@"GSCoreError"] isEqual:@"empty_file"]);
            assert(!ExpectedResources && Queued == before);
            error = nil;
            assert(GSImportFiles(@[ photo, empty ], @"fixture@example.com", @"original",
                                 [NSDate dateWithTimeIntervalSince1970:123], &error));
            assert(!error && Queued == before + 1 && ExpectedResources.count == 1 &&
                   [ExpectedResources[0][@"name"] isEqual:@"original.heic"]);
            [NSFileManager.defaultManager removeItemAtURL:directory error:nil];
        });
        assert(dispatch_group_wait(group, dispatch_time(DISPATCH_TIME_NOW, 10 * NSEC_PER_SEC)) ==
               0);
        assert(atomic_load(&RenderRequests) > 0);
        NSLog(@"PASS iCloud stall, slow download, slow copy and download errors; rendered image "
              @"for ProRAW and edited photos; 60 HEIC/HEIF originals, Live "
              @"Photo resources, exact IPC bytes/timestamp, "
              @"unreadable original isolation and bounded concurrent native exports");
    }
}
