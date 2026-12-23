#import "GSRemoteThumbnail.h"
#import <AVFoundation/AVFoundation.h>
#import <ImageIO/ImageIO.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#import "../Shared/IPCProtocol.h"

long long GSRemoteThumbnailLastFetched;

// Pieces asked from the server: aligned, and kept (the last 32, 8 MB) because ImageIO
// and AVFoundation read small, overlapping ranges. The core writes each read into a
// file (one open and reads in order on the server), so pieces can be large.
static const long long GSPiece = 256 * 1024;
static const NSUInteger GSKeptPieces = 32;
// Above this, a photo is not read whole for a thumbnail (the core's ReadFileMax).
static const long long GSFullReadLimit = 16LL * 1024 * 1024;

// Where the core writes the reads: a folder of the app's own, outside the queue.
static NSString *GSReadFolder(void) {
    static NSString *folder;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        folder = [NSTemporaryDirectory() stringByAppendingPathComponent:@"PixelThumbnailReads"];
        [NSFileManager.defaultManager removeItemAtPath:folder error:nil]; // Earlier leftovers.
        [NSFileManager.defaultManager createDirectoryAtPath:folder
                                withIntermediateDirectories:YES
                                                 attributes:nil
                                                      error:nil];
    });
    return folder;
}

@interface GSRemoteReader ()
@property (nonatomic, copy) NSDictionary *server;
@property (nonatomic, copy) NSString *path;
@property (nonatomic, readwrite) long long size;
@property (atomic, readwrite) long long fetched;
@property (nonatomic, strong) NSMutableDictionary<NSNumber *, NSData *> *pieces;
@property (nonatomic, strong) NSMutableArray<NSNumber *> *order;
@property (nonatomic) BOOL failed;
- (NSData *)readWhole;
@end
@implementation GSRemoteReader
- (instancetype)initWithServer:(NSDictionary *)server path:(NSString *)path size:(long long)size {
    if ((self = [super init])) {
        _server = [server copy];
        _path = [path copy];
        _size = MAX(size, 0LL);
        _pieces = [NSMutableDictionary dictionary];
        _order = [NSMutableArray array];
    }
    return self;
}
// length bytes from offset (fewer at the end) read by the core into a file, or nil.
- (NSData *)fetch:(long long)offset length:(long long)length {
    if (!self.cancelled && self.stop && self.stop())
        self.cancelled = YES;
    if (self.failed || self.cancelled || length <= 0 ||
        (self.budget > 0 && self.fetched + length > self.budget))
        return nil;
    NSData *data = nil;
    @autoreleasepool {
        NSString *folder = GSReadFolder();
        NSDictionary *reply = GSRequest(@{
            @"op" : @"remote_read",
            @"remote" : self.server ?: @{},
            @"path" : self.path ?: @"",
            @"offset" : @(offset),
            @"length" : @(length),
            @"dest" : folder
        },
                                        nil);
        NSString *name = reply[@"file"];
        long long size =
            [reply[@"size"] isKindOfClass:NSNumber.class] ? [reply[@"size"] longLongValue] : -1;
        if ([name isKindOfClass:NSString.class] && [name hasPrefix:@".read-"] &&
            ![name containsString:@"/"]) {
            NSString *file = [folder stringByAppendingPathComponent:name];
            if (size >= 0)
                data = [NSData dataWithContentsOfFile:file];
            [NSFileManager.defaultManager removeItemAtPath:file error:nil];
        }
        if (data) {
            self.size = size; // The server's size wins over the listing's.
            if ((long long)data.length != MIN(length, MAX(0LL, size - offset)))
                data = nil;
        }
    }
    if (!data) {
        self.failed = YES; // A server that failed once is not asked again for this file.
        return nil;
    }
    self.fetched += length;
    return data;
}
// One piece, from the ones kept or the server, or nil.
- (NSData *)piece:(long long)index {
    NSData *kept = self.pieces[@(index)];
    if (kept)
        return kept;
    NSData *data = [self fetch:index * GSPiece length:GSPiece];
    if (!data)
        return nil;
    self.pieces[@(index)] = data;
    [self.order addObject:@(index)];
    if (self.order.count > GSKeptPieces) {
        [self.pieces removeObjectForKey:self.order.firstObject];
        [self.order removeObjectAtIndex:0];
    }
    return data;
}
// The whole file in one read (up to GSFullReadLimit), or nil.
- (NSData *)readWhole {
    @synchronized(self) {
        if (self.size == 0 && ![self piece:0])
            return nil; // Learn the size.
        if (self.size <= GSPiece)
            return [self readAt:0 length:(NSUInteger)self.size];
        if (self.size > GSFullReadLimit)
            return nil;
        return [self fetch:0 length:self.size];
    }
}
- (NSData *)readAt:(long long)offset length:(NSUInteger)length {
    @synchronized(self) {
        if (offset < 0 || self.cancelled)
            return nil;
        if (self.size == 0 && ![self piece:0])
            return nil; // Learn the size.
        long long end = MIN(offset + (long long)length, self.size);
        NSMutableData *out = [NSMutableData dataWithCapacity:(NSUInteger)MAX(0LL, end - offset)];
        for (long long at = offset; at < end;) {
            NSData *piece = [self piece:at / GSPiece];
            if (!piece)
                return nil;
            long long within = at - (at / GSPiece) * GSPiece;
            long long take = MIN((long long)piece.length - within, end - at);
            if (take <= 0)
                return nil;
            [out appendBytes:(const uint8_t *)piece.bytes + within length:(NSUInteger)take];
            at += take;
        }
        return out;
    }
}
@end

#pragma mark - Photos

// A JPEG's Exif block (with its preview) is at most 64 KB, near the start.
static const long long GSExifReach = 512 * 1024;

static CGImageRef GSThumbnailFromData(NSData *data, CGFloat maxPixels, int orientation) {
    CGImageSourceRef source = CGImageSourceCreateWithData((__bridge CFDataRef)data, NULL);
    if (!source)
        return NULL;
    if (orientation > 1 && orientation <= 8) {
        // A JPEG preview has no orientation of its own: give it the photo's, in a TIFF,
        // and let ImageIO turn it.
        CGImageRef plain = CGImageSourceCreateImageAtIndex(source, 0, NULL);
        CFRelease(source);
        source = NULL;
        if (!plain)
            return NULL;
        NSMutableData *tiff = [NSMutableData data];
        CGImageDestinationRef destination = CGImageDestinationCreateWithData(
            (__bridge CFMutableDataRef)tiff, (__bridge CFStringRef)UTTypeTIFF.identifier, 1, NULL);
        if (destination) {
            CGImageDestinationAddImage(
                destination, plain,
                (__bridge CFDictionaryRef)
                    @{(id)kCGImagePropertyOrientation : @(orientation)});
            if (CGImageDestinationFinalize(destination))
                source = CGImageSourceCreateWithData((__bridge CFDataRef)tiff, NULL);
            CFRelease(destination);
        }
        CGImageRelease(plain);
        if (!source)
            return NULL;
    }
    NSDictionary *options = @{
        (id)kCGImageSourceCreateThumbnailFromImageAlways : @YES,
        (id)kCGImageSourceThumbnailMaxPixelSize : @(maxPixels),
        (id)kCGImageSourceCreateThumbnailWithTransform : @YES,
        (id)kCGImageSourceShouldCacheImmediately : @YES
    };
    CGImageRef image =
        CGImageSourceCreateThumbnailAtIndex(source, 0, (__bridge CFDictionaryRef)options);
    CFRelease(source);
    return image;
}

static uint32_t GSRead16(const uint8_t *b, BOOL little) {
    return little ? (uint32_t)(b[0] | b[1] << 8) : (uint32_t)(b[0] << 8 | b[1]);
}
static uint32_t GSRead32(const uint8_t *b, BOOL little) {
    return little ? ((uint32_t)b[0] | (uint32_t)b[1] << 8 | (uint32_t)b[2] << 16 |
                     (uint32_t)b[3] << 24)
                  : ((uint32_t)b[0] << 24 | (uint32_t)b[1] << 16 | (uint32_t)b[2] << 8 |
                     (uint32_t)b[3]);
}

// The preview JPEG in a JPEG's Exif block (IFD1), and the photo's orientation (IFD0).
// Returns nil without one; *needed is set when the block reaches past data (read more).
static NSData *GSExifPreview(NSData *data, int *orientation, long long *needed) {
    const uint8_t *b = data.bytes;
    NSUInteger length = data.length, pos = 2;
    *needed = 0;
    if (length < 4 || b[0] != 0xFF || b[1] != 0xD8)
        return nil;
    while (pos + 4 <= length) {
        if (b[pos] != 0xFF)
            return nil;
        uint8_t marker = b[pos + 1];
        if (marker == 0xFF) { // Fill byte.
            pos++;
            continue;
        }
        if (marker == 0xD8 || marker == 0x01 || (marker >= 0xD0 && marker <= 0xD7)) {
            pos += 2;
            continue;
        }
        if (marker == 0xDA || marker == 0xD9)
            return nil; // Image data: no metadata follows.
        NSUInteger segment = GSRead16(b + pos + 2, NO);
        if (segment < 2)
            return nil;
        NSUInteger start = pos + 4, end = pos + 2 + segment;
        if (marker == 0xE1 && segment >= 8) {
            if (end > length) {
                *needed = end;
                return nil;
            }
            if (memcmp(b + start, "Exif\0\0", 6) == 0) {
                NSUInteger tiff = start + 6;
                if (tiff + 8 > end)
                    return nil;
                BOOL little = b[tiff] == 'I' && b[tiff + 1] == 'I';
                if (!little && !(b[tiff] == 'M' && b[tiff + 1] == 'M'))
                    return nil;
                if (GSRead16(b + tiff + 2, little) != 42)
                    return nil;
                NSUInteger span = end - tiff;
                uint32_t ifd = GSRead32(b + tiff + 4, little);
                uint32_t offset = 0, size = 0;
                for (int index = 0; index < 2 && ifd; index++) {
                    if (ifd < 8 || (NSUInteger)ifd + 2 > span)
                        return nil;
                    NSUInteger count = GSRead16(b + tiff + ifd, little);
                    if ((NSUInteger)ifd + 2 + count * 12 + 4 > span)
                        return nil;
                    for (NSUInteger i = 0; i < count; i++) {
                        const uint8_t *entry = b + tiff + ifd + 2 + i * 12;
                        uint32_t tag = GSRead16(entry, little), type = GSRead16(entry + 2, little);
                        uint32_t value =
                            type == 3 ? GSRead16(entry + 8, little) : GSRead32(entry + 8, little);
                        if (index == 0 && tag == 0x0112 && type == 3)
                            *orientation = (int)value;
                        else if (index == 1 && tag == 0x0201)
                            offset = value;
                        else if (index == 1 && tag == 0x0202)
                            size = value;
                    }
                    ifd = GSRead32(b + tiff + ifd + 2 + count * 12, little);
                }
                if (!offset || size < 4 || (NSUInteger)offset + size > span)
                    return nil;
                const uint8_t *preview = b + tiff + offset;
                if (preview[0] != 0xFF || preview[1] != 0xD8)
                    return nil;
                return [NSData dataWithBytes:preview length:size];
            }
        }
        pos = end;
    }
    *needed = pos + 4; // The next marker is past the data read so far.
    return nil;
}

// A JPEG's Exif preview needs only the start of the file. Anything else (or a JPEG
// without one) up to GSFullReadLimit is read whole and scaled down.
static CGImageRef GSPhotoThumbnail(GSRemoteReader *reader, NSString *path, CGFloat maxPixels) {
    if (![reader readAt:0 length:1])
        return NULL;
    long long size = reader.size;
    // The start (a piece or two, for an Exif preview), then perhaps the whole file.
    reader.budget = MIN(size, GSFullReadLimit) + 2 * GSPiece;
    NSString *extension = path.pathExtension.lowercaseString;
    if ([@[ @"jpg", @"jpeg", @"jpe" ] containsObject:extension]) {
        long long n = MIN(GSPiece, size);
        while (n > 0) {
            NSData *start = [reader readAt:0 length:(NSUInteger)n];
            if (!start)
                return NULL;
            int orientation = 1;
            long long needed = 0;
            NSData *preview = GSExifPreview(start, &orientation, &needed);
            if (preview) {
                CGImageRef image = GSThumbnailFromData(preview, maxPixels, orientation);
                if (image)
                    return image;
                break;
            }
            if (needed <= n || needed > GSExifReach || n >= size)
                break;
            n = MIN(MAX(needed, 2 * n), MIN(GSExifReach, size));
        }
    }
    if (size > GSFullReadLimit)
        return NULL;
    NSData *whole = [reader readWhole];
    return whole ? GSThumbnailFromData(whole, maxPixels, 1) : NULL;
}

#pragma mark - Videos

// Serves AVFoundation's reads of a movie from the reader.
@interface GSRemoteAssetLoader : NSObject <AVAssetResourceLoaderDelegate>
@property (nonatomic, strong) GSRemoteReader *reader;
@property (nonatomic, copy) NSString *type;
@property (nonatomic, strong) dispatch_queue_t queue;
@end

@implementation GSRemoteAssetLoader
- (BOOL)resourceLoader:(AVAssetResourceLoader *)resourceLoader
    shouldWaitForLoadingOfRequestedResource:(AVAssetResourceLoadingRequest *)request {
    dispatch_async(self.queue, ^{
        [self serve:request];
    });
    return YES;
}
- (void)serve:(AVAssetResourceLoadingRequest *)request {
    if (request.isCancelled || request.isFinished)
        return;
    GSRemoteReader *reader = self.reader;
    AVAssetResourceLoadingContentInformationRequest *info = request.contentInformationRequest;
    if (info) {
        info.contentType = self.type;
        info.contentLength = reader.size;
        info.byteRangeAccessSupported = YES;
    }
    AVAssetResourceLoadingDataRequest *data = request.dataRequest;
    if (data) {
        long long at = data.currentOffset > 0 ? data.currentOffset : data.requestedOffset;
        long long end = data.requestsAllDataToEndOfResource
                            ? reader.size
                            : MIN(reader.size, data.requestedOffset + data.requestedLength);
        while (at < end) {
            if (request.isCancelled)
                return;
            NSData *chunk = [reader readAt:at length:(NSUInteger)MIN(GSPiece, end - at)];
            if (!chunk.length) {
                [request finishLoadingWithError:[NSError errorWithDomain:NSURLErrorDomain
                                                                    code:NSURLErrorCannotOpenFile
                                                                userInfo:nil]];
                return;
            }
            [data respondWithData:chunk];
            at += chunk.length;
        }
    }
    if (!request.isCancelled)
        [request finishLoading];
}
@end

// A movie's index and first frame are rarely more than a few megabytes.
static const long long GSVideoReadLimit = 24LL * 1024 * 1024;

static CGImageRef GSVideoThumbnail(GSRemoteReader *reader, NSString *path, CGFloat maxPixels) {
    if (![reader readAt:0 length:1])
        return NULL;
    reader.budget = GSVideoReadLimit;
    UTType *type = [UTType typeWithFilenameExtension:path.pathExtension.lowercaseString];
    if (!type || ![type conformsToType:UTTypeAudiovisualContent])
        type = UTTypeQuickTimeMovie;
    // The extension tells AVFoundation the container before the first read.
    NSString *extension = path.pathExtension.length ? path.pathExtension.lowercaseString : @"mov";
    NSURL *url = [NSURL
        URLWithString:[NSString
                          stringWithFormat:@"gsremote://thumbnail/%@.%@", NSUUID.UUID.UUIDString,
                                           [extension
                                               stringByAddingPercentEncodingWithAllowedCharacters:
                                                   NSCharacterSet.alphanumericCharacterSet]]];
    if (!url)
        return NULL;
    // The resource loader holds its delegate weakly: keep it until the image is made.
    GSRemoteAssetLoader *loader __attribute__((objc_precise_lifetime)) = [GSRemoteAssetLoader new];
    loader.reader = reader;
    loader.type = type.identifier;
    loader.queue =
        dispatch_queue_create("dev.revancedphotos.remote-thumbnail", DISPATCH_QUEUE_SERIAL);
    AVURLAsset *asset = [AVURLAsset URLAssetWithURL:url options:nil];
    [asset.resourceLoader setDelegate:loader
                                queue:dispatch_queue_create("dev.revancedphotos.remote-loader",
                                                            DISPATCH_QUEUE_SERIAL)];
    AVAssetImageGenerator *generator = [AVAssetImageGenerator assetImageGeneratorWithAsset:asset];
    generator.appliesPreferredTrackTransform = YES;
    generator.maximumSize = CGSizeMake(maxPixels, maxPixels);
    generator.requestedTimeToleranceBefore = kCMTimeZero;
    generator.requestedTimeToleranceAfter = CMTimeMakeWithSeconds(2, 600);
    __block CGImageRef image = NULL;
    dispatch_semaphore_t made = dispatch_semaphore_create(0);
    [generator generateCGImagesAsynchronouslyForTimes:@[ [NSValue valueWithCMTime:kCMTimeZero] ]
                                    completionHandler:^(
                                        CMTime requested, CGImageRef frame, CMTime actual,
                                        AVAssetImageGeneratorResult result, NSError *error) {
                                        if (result == AVAssetImageGeneratorSucceeded && frame)
                                            image = CGImageRetain(frame);
                                        dispatch_semaphore_signal(made);
                                    }];
    // A server that stops answering: give up after a minute.
    if (dispatch_semaphore_wait(made, dispatch_time(DISPATCH_TIME_NOW, 60 * NSEC_PER_SEC))) {
        reader.cancelled = YES;
        [generator cancelAllCGImageGeneration];
        dispatch_semaphore_wait(made, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC));
    }
    reader.cancelled = YES; // Ends any read AVFoundation left running.
    [asset cancelLoading];
    CGImageRef result = image;
    image = NULL;
    return result;
}

CGImageRef GSRemoteThumbnailCreate(NSDictionary *server, NSString *path, long long size, BOOL video,
                                   CGFloat maxPixels, BOOL (^cancelled)(void)) {
    if (!server || !path.length || maxPixels < 1)
        return NULL;
    GSRemoteReader *reader = [[GSRemoteReader alloc] initWithServer:server path:path size:size];
    reader.stop = cancelled;
    CGImageRef image = video ? GSVideoThumbnail(reader, path, maxPixels)
                             : GSPhotoThumbnail(reader, path, maxPixels);
    GSRemoteThumbnailLastFetched = reader.fetched;
    return image;
}
