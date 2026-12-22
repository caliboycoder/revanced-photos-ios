#import "GSLibrary.h"
#import "GSExporter.h"
#import "../Shared/GSLocalization.h"
#import "../Shared/IPCProtocol.h"
#import <CommonCrypto/CommonDigest.h>

static NSString *GSHistoryNameKey(NSString *name, long long timestamp) {
    return [NSString stringWithFormat:@"%@|%lld", name.lowercaseString ?: @"", timestamp];
}

static GSLibraryStatus GSStatusForJobState(NSString *state) {
    if ([state isEqual:@"completed"])
        return GSLibraryStatusUploaded;
    if ([state isEqual:@"failed"])
        return GSLibraryStatusFailed;
    if ([@[ @"importing", @"pending", @"preparing", @"uploading", @"committing" ]
            containsObject:state ?: @""])
        return GSLibraryStatusQueued;
    return GSLibraryStatusNone;
}

// When several jobs belong to one asset, the most useful one wins.
static NSInteger GSStatusRank(GSLibraryStatus status) {
    switch (status) {
    case GSLibraryStatusUploaded:
        return 3;
    case GSLibraryStatusQueued:
        return 2;
    case GSLibraryStatusFailed:
        return 1;
    default:
        return 0;
    }
}

@interface GSHistoryIndex ()
@property (nonatomic) NSUInteger jobCount;
@property (nonatomic, strong) NSDictionary<NSString *, NSNumber *> *byAsset;
@property (nonatomic, strong) NSDictionary<NSString *, NSNumber *> *byName;
// Asset identifier -> completion time of a full-quality ("original"/"quota") upload,
// negative for a storage-saver upload.
@property (nonatomic, strong) NSDictionary<NSString *, NSNumber *> *uploadTimes;
@end

@implementation GSHistoryIndex
+ (instancetype)fetchFromQueue {
    NSCAssert(!NSThread.isMainThread, @"Load history off main");
    NSMutableDictionary *byAsset = [NSMutableDictionary dictionary];
    NSMutableDictionary *byName = [NSMutableDictionary dictionary];
    NSMutableDictionary *times = [NSMutableDictionary dictionary];
    NSUInteger count = 0;
    NSInteger cursor = 0;
    while (cursor >= 0) {
        @autoreleasepool {
            NSDictionary *page = GSRequest(@{@"op" : @"assets", @"cursor" : @(cursor)}, nil);
            if (![page isKindOfClass:NSDictionary.class])
                return nil;
            NSArray *items = page[@"items"];
            for (NSDictionary *item in [items isKindOfClass:NSArray.class] ? items : @[]) {
                if (![item isKindOfClass:NSDictionary.class])
                    continue;
                count++;
                GSLibraryStatus status = GSStatusForJobState(item[@"s"]);
                if (status == GSLibraryStatusNone)
                    continue;
                NSString *asset = item[@"a"];
                NSMutableDictionary *target = byName;
                NSString *key = nil;
                if ([asset isKindOfClass:NSString.class] && asset.length) {
                    target = byAsset;
                    key = asset;
                    NSTimeInterval completed = [item[@"c"] doubleValue];
                    if (status == GSLibraryStatusUploaded && completed > 0) {
                        BOOL full = ![item[@"q"] isEqual:@"saver"];
                        NSTimeInterval best = fabs([times[asset] doubleValue]);
                        if (completed > best)
                            times[asset] = @(full ? completed : -completed);
                    }
                } else if ([item[@"n"] isKindOfClass:NSString.class])
                    key = GSHistoryNameKey(item[@"n"], [item[@"t"] longLongValue]);
                if (!key)
                    continue;
                if (GSStatusRank(status) > GSStatusRank([target[key] integerValue]))
                    target[key] = @(status);
            }
            id next = page[@"next"];
            NSInteger following = [next isKindOfClass:NSNumber.class] ? [next integerValue] : -1;
            cursor = following > cursor ? following : -1;
        }
    }
    // Uploads remembered by the queue after their history was cleared.
    cursor = 0;
    while (cursor >= 0) {
        @autoreleasepool {
            NSDictionary *page = GSRequest(@{@"op" : @"uploaded", @"cursor" : @(cursor)}, nil);
            if (![page isKindOfClass:NSDictionary.class])
                break; // The upload history above still applies.
            NSArray *items = page[@"items"];
            for (NSDictionary *item in [items isKindOfClass:NSArray.class] ? items : @[]) {
                NSString *asset = [item isKindOfClass:NSDictionary.class] ? item[@"a"] : nil;
                if (![asset isKindOfClass:NSString.class] || !asset.length)
                    continue;
                NSTimeInterval completed = [item[@"c"] doubleValue];
                BOOL full = ![item[@"q"] isEqual:@"saver"];
                if (completed > fabs([times[asset] doubleValue]))
                    times[asset] = @(full ? completed : -completed);
                byAsset[asset] = @(GSLibraryStatusUploaded);
            }
            id next = page[@"next"];
            NSInteger following = [next isKindOfClass:NSNumber.class] ? [next integerValue] : -1;
            cursor = following > cursor ? following : -1;
        }
    }
    GSHistoryIndex *index = [GSHistoryIndex new];
    index.jobCount = count;
    index.byAsset = byAsset;
    index.byName = byName;
    index.uploadTimes = times;
    return index;
}
- (GSLibraryStatus)statusForAsset:(PHAsset *)asset {
    NSNumber *exact = self.byAsset[asset.localIdentifier];
    if (exact)
        return exact.integerValue;
    if (!self.byName.count)
        return GSLibraryStatusNone;
    // Uploads made before identifiers were recorded: file name and capture time.
    PHAssetResource *primary = GSPrimaryResource(asset);
    if (!primary.originalFilename.length)
        return GSLibraryStatusNone;
    NSString *key = GSHistoryNameKey(primary.originalFilename.lastPathComponent,
                                     (long long)asset.creationDate.timeIntervalSince1970);
    return [self.byName[key] integerValue];
}
- (NSArray<NSString *> *)uploadedAssetIdentifiers {
    return self.uploadTimes.allKeys;
}
- (NSTimeInterval)exactUploadTimeForAsset:(PHAsset *)asset fullQuality:(BOOL *)fullQuality {
    double value = [self.uploadTimes[asset.localIdentifier] doubleValue];
    if (fullQuality)
        *fullQuality = value > 0;
    return fabs(value);
}
@end

@interface GSAuditStore ()
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSDictionary *> *entries;
@property (nonatomic, strong) NSURL *location;
@property (nonatomic) BOOL dirty;
@end

@implementation GSAuditStore
+ (instancetype)shared {
    static GSAuditStore *store;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        store = [GSAuditStore new];
        NSURL *support =
            [NSFileManager.defaultManager URLsForDirectory:NSApplicationSupportDirectory
                                                 inDomains:NSUserDomainMask]
                .firstObject;
        NSURL *folder = [support URLByAppendingPathComponent:@"GoToHP" isDirectory:YES];
        [NSFileManager.defaultManager createDirectoryAtURL:folder
                               withIntermediateDirectories:YES
                                                attributes:@{
                                                    NSFilePosixPermissions : @0700
                                                }
                                                     error:nil];
        store.location = [folder URLByAppendingPathComponent:@"library-audit.plist"];
        NSDictionary *saved = [NSDictionary dictionaryWithContentsOfURL:store.location];
        store.entries = [saved isKindOfClass:NSDictionary.class] ? [saved mutableCopy]
                                                                 : [NSMutableDictionary dictionary];
    });
    return store;
}
- (GSLibraryStatus)statusForAsset:(PHAsset *)asset {
    return [self statusForAsset:asset checkedAt:NULL];
}
- (GSLibraryStatus)statusForAsset:(PHAsset *)asset checkedAt:(NSTimeInterval *)checkedAt {
    if (checkedAt)
        *checkedAt = 0;
    NSDictionary *entry;
    @synchronized(self) {
        entry = self.entries[asset.localIdentifier];
    }
    if (![entry isKindOfClass:NSDictionary.class])
        return GSLibraryStatusNone;
    // An edit after the check changes the file, so the result no longer applies.
    NSTimeInterval checked = [entry[@"m"] doubleValue];
    if (asset.modificationDate.timeIntervalSince1970 > checked + 1)
        return GSLibraryStatusNone;
    if (checkedAt)
        *checkedAt = [entry[@"c"] doubleValue]; // 0 for checks recorded before this field.
    return [entry[@"f"] boolValue] ? GSLibraryStatusVerified : GSLibraryStatusMissing;
}
- (void)recordAsset:(PHAsset *)asset found:(BOOL)found {
    if (!asset.localIdentifier.length)
        return;
    @synchronized(self) {
        self.entries[asset.localIdentifier] = @{
            @"c" : @(NSDate.date.timeIntervalSince1970),
            @"f" : @(found),
            @"m" : @(MAX(asset.modificationDate.timeIntervalSince1970,
                         asset.creationDate.timeIntervalSince1970))
        };
        self.dirty = YES;
    }
}
- (void)save {
    NSDictionary *copy;
    @synchronized(self) {
        if (!self.dirty)
            return;
        copy = [self.entries copy];
        self.dirty = NO;
    }
    [copy writeToURL:self.location error:nil];
}
@end

PHFetchResult<PHAsset *> *GSFetchLibrary(void) {
    PHFetchOptions *options = [PHFetchOptions new];
    options.sortDescriptors = @[ [NSSortDescriptor sortDescriptorWithKey:@"creationDate"
                                                               ascending:NO] ];
    options.predicate =
        [NSPredicate predicateWithFormat:@"mediaType == %d OR mediaType == %d",
                                         PHAssetMediaTypeImage, PHAssetMediaTypeVideo];
    return [PHAsset fetchAssetsWithOptions:options];
}

BOOL GSUploadedOutsidePixel(PHAsset *asset, GSHistoryIndex *history) {
    return history && [GSAuditStore.shared statusForAsset:asset] == GSLibraryStatusVerified &&
           [history statusForAsset:asset] != GSLibraryStatusUploaded;
}
GSLibraryStatus GSStatusForAsset(PHAsset *asset, GSHistoryIndex *history) {
    GSLibraryStatus audited = [GSAuditStore.shared statusForAsset:asset];
    GSLibraryStatus uploaded = [history statusForAsset:asset];
    if (audited == GSLibraryStatusVerified || uploaded == GSLibraryStatusUploaded)
        return audited == GSLibraryStatusVerified ? audited : uploaded;
    if (uploaded == GSLibraryStatusQueued || uploaded == GSLibraryStatusFailed)
        return uploaded;
    return audited;
}

static NSString *GSHexDigest(const unsigned char *digest) {
    NSMutableString *hex = [NSMutableString stringWithCapacity:CC_SHA1_DIGEST_LENGTH * 2];
    for (int i = 0; i < CC_SHA1_DIGEST_LENGTH; i++)
        [hex appendFormat:@"%02x", digest[i]];
    return hex;
}
static NSString *GSHexSHA1(NSData *data) {
    unsigned char digest[CC_SHA1_DIGEST_LENGTH];
    CC_SHA1(data.bytes, (CC_LONG)data.length, digest);
    return GSHexDigest(digest);
}
// SHA-1 of one resource's bytes, streamed without writing a file.
static NSString *GSHashResource(PHAssetResource *resource, BOOL allowNetwork,
                                BOOL (^cancelled)(void), NSError **error) {
    PHAssetResourceRequestOptions *options = [PHAssetResourceRequestOptions new];
    options.networkAccessAllowed = allowNetwork;
    __block CC_SHA1_CTX context;
    CC_SHA1_Init(&context);
    __block NSError *failure = nil;
    __block PHAssetResourceDataRequestID request = 0;
    __block BOOL stopped = NO;
    NSObject *lock = [NSObject new];
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    request = [PHAssetResourceManager.defaultManager requestDataForAssetResource:resource
        options:options
        dataReceivedHandler:^(NSData *data) {
            @synchronized(lock) {
                if (stopped)
                    return;
                if (cancelled && cancelled()) {
                    stopped = YES;
                    [PHAssetResourceManager.defaultManager cancelDataRequest:request];
                    return;
                }
                CC_SHA1_Update(&context, data.bytes, (CC_LONG)data.length);
            }
        }
        completionHandler:^(NSError *e) {
            failure = e;
            dispatch_semaphore_signal(done);
        }];
    if (dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, 30 * 60 * NSEC_PER_SEC))) {
        @synchronized(lock) {
            stopped = YES;
        }
        [PHAssetResourceManager.defaultManager cancelDataRequest:request];
        if (error)
            *error = [NSError errorWithDomain:NSURLErrorDomain
                                         code:NSURLErrorTimedOut
                                     userInfo:nil];
        return nil;
    }
    @synchronized(lock) {
        if (stopped || failure) {
            if (error)
                *error = failure;
            return nil;
        }
    }
    unsigned char digest[CC_SHA1_DIGEST_LENGTH];
    CC_SHA1_Final(digest, &context);
    return GSHexDigest(digest);
}

GSLibraryStatus GSCheckAssetWithGoogle(PHAsset *asset, BOOL allowNetwork, BOOL (^cancelled)(void),
                                       NSError **error) {
    NSCAssert(!NSThread.isMainThread, @"Check with Google off main");
    NSArray<PHAssetResource *> *resources = [PHAssetResource assetResourcesForAsset:asset];
    NSMutableArray<PHAssetResource *> *candidates = [NSMutableArray array];
    PHAssetResource *current = GSPrimaryResource(asset);
    if (current)
        [candidates addObject:current];
    // Google Photos' own backup may have uploaded the unedited original instead.
    PHAssetResourceType originalType = asset.mediaType == PHAssetMediaTypeVideo
                                           ? PHAssetResourceTypeVideo
                                           : PHAssetResourceTypePhoto;
    for (PHAssetResource *resource in resources)
        if (resource.type == originalType && ![candidates containsObject:resource]) {
            [candidates addObject:resource];
            break;
        }
    if (!candidates.count) {
        if (error)
            *error = [NSError errorWithDomain:@"Gunshot"
                                         code:2
                                     userInfo:@{
                                         NSLocalizedDescriptionKey :
                                             GSL(@"Original media resources are unavailable.")
                                     }];
        return GSLibraryStatusNone;
    }
    NSMutableSet<NSString *> *checked = [NSMutableSet set];
    // Held outside the autorelease pool below: an object written straight to *error
    // inside it would be freed when the pool drains, before the caller reads it.
    NSError *failed = nil;
    BOOL aborted = NO;
    // The last candidate is PhotoKit's current rendering: Pixel uploads that for edited
    // or imported photos whose stored file differs, and so does Google Photos' backup.
    for (NSUInteger index = 0; index <= candidates.count; index++) {
        @autoreleasepool {
            if (cancelled && cancelled())
                return GSLibraryStatusNone;
            NSError *failure = nil;
            NSString *hash = nil;
            if (index < candidates.count) {
                hash = GSHashResource(candidates[index], allowNetwork, cancelled, &failure);
                if (!hash) {
                    aborted = YES;
                    failed = failure;
                    break;
                }
            } else {
                NSData *rendered = GSRenderedImageData(asset, allowNetwork, NULL);
                if (!rendered)
                    break; // Videos, Live Photos, or no rendering: the files decide.
                hash = GSHexSHA1(rendered);
            }
            if ([checked containsObject:hash])
                continue; // The rendering is the stored file: already asked.
            [checked addObject:hash];
            NSDictionary *reply = GSRequest(@{@"op" : @"remote_hash", @"hash" : hash}, &failure);
            if (!reply) {
                aborted = YES;
                failed = failure;
                break;
            }
            if ([reply[@"found"] boolValue]) {
                [GSAuditStore.shared recordAsset:asset found:YES];
                return GSLibraryStatusVerified;
            }
        }
    }
    if (aborted) {
        if (error)
            *error = failed;
        return GSLibraryStatusNone;
    }
    [GSAuditStore.shared recordAsset:asset found:NO];
    return GSLibraryStatusMissing;
}

long long GSAssetSize(PHAsset *asset) {
    long long total = 0;
    for (PHAssetResource *resource in [PHAssetResource assetResourcesForAsset:asset]) {
        @try {
            // Not public API, but long available; missing values count as 0.
            id size = [resource valueForKey:@"fileSize"];
            if ([size isKindOfClass:NSNumber.class])
                total += [size longLongValue];
        } @catch (NSException *exception) {
        }
    }
    return total;
}

void GSDeleteAssets(NSArray<PHAsset *> *assets, void (^completion)(BOOL deleted, NSError *error)) {
    NSArray *selection = [assets copy];
    if (!selection.count) {
        if (completion)
            dispatch_async(dispatch_get_main_queue(), ^{
                completion(NO, nil);
            });
        return;
    }
    [PHPhotoLibrary.sharedPhotoLibrary
        performChanges:^{
            [PHAssetChangeRequest deleteAssets:selection];
        }
        completionHandler:^(BOOL success, NSError *error) {
            if (completion)
                dispatch_async(dispatch_get_main_queue(), ^{
                    completion(success, error);
                });
        }];
}

NSString *GSLibraryStatusText(GSLibraryStatus status) {
    switch (status) {
    case GSLibraryStatusQueued:
        return GSL(@"Waiting to upload");
    case GSLibraryStatusFailed:
        return GSL(@"Upload failed");
    case GSLibraryStatusUploaded:
        return GSL(@"Uploaded by Pixel");
    case GSLibraryStatusVerified:
        return GSL(@"In Google Photos (checked)");
    case GSLibraryStatusMissing:
        return GSL(@"Not found in Google Photos");
    default:
        // Not "missing": Pixel cannot know until Check with Google looks the file up.
        return GSL(@"No Pixel upload · not checked with Google yet");
    }
}
