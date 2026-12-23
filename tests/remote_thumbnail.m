// Thumbnails of files on a server, read in pieces through a fake core (remote_read).
#import <AVFoundation/AVFoundation.h>
#import <Foundation/Foundation.h>
#import <ImageIO/ImageIO.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#include <assert.h>
#include <stdatomic.h>
#import "../Media/GSRemoteThumbnail.h"

static NSMutableDictionary<NSString *, NSString *> *Files; // Path on the server -> local file.
static atomic_int Reads;
static BOOL Offline;

NSDictionary *GSRequest(NSDictionary *request, NSError **error) {
    assert([request[@"op"] isEqual:@"remote_read"] && [request[@"remote"][@"kind"] isEqual:@"smb"]);
    atomic_fetch_add(&Reads, 1);
    long long offset = [request[@"offset"] longLongValue],
              length = [request[@"length"] longLongValue];
    // As the core takes it: into a file in dest, at most remote.ReadFileMax (16 MB).
    NSString *dest = request[@"dest"];
    assert(offset >= 0 && length > 0 && length <= 16 * 1024 * 1024 && dest.length);
    NSString *local = Files[request[@"path"]];
    if (Offline || !local) {
        if (error)
            *error = [NSError errorWithDomain:@"Gunshot"
                                         code:1
                                     userInfo:@{@"GSCoreError" : @"not_found"}];
        return nil;
    }
    NSFileHandle *file = [NSFileHandle fileHandleForReadingAtPath:local];
    long long size = (long long)[file seekToEndOfFile];
    NSData *data = [NSData data];
    if (offset < size) {
        [file seekToFileOffset:(unsigned long long)offset];
        data = [file readDataOfLength:(NSUInteger)MIN(length, size - offset)];
    }
    [file closeFile];
    NSString *name = [NSString stringWithFormat:@".read-%d", atomic_load(&Reads)];
    assert([data writeToFile:[dest stringByAppendingPathComponent:name] atomically:NO]);
    return @{@"file" : name, @"length" : @(data.length), @"size" : @(size)};
}
static CGImageRef Noise(size_t width, size_t height) {
    CGColorSpaceRef space = CGColorSpaceCreateDeviceRGB();
    CGContextRef context = CGBitmapContextCreate(NULL, width, height, 8, width * 4, space,
                                                 (CGBitmapInfo)kCGImageAlphaNoneSkipLast);
    uint8_t *pixels = CGBitmapContextGetData(context);
    for (size_t i = 0; i < width * height * 4; i++)
        pixels[i] = (uint8_t)arc4random();
    CGImageRef image = CGBitmapContextCreateImage(context);
    CGContextRelease(context);
    CGColorSpaceRelease(space);
    return image;
}

// nil when this Mac cannot write the format (HEIC needs a HEVC encoder).
static NSString *WriteImage(NSString *directory, NSString *name, UTType *type, BOOL thumbnail,
                            size_t width, size_t height) {
    NSString *path = [directory stringByAppendingPathComponent:name];
    CGImageRef image = Noise(width, height);
    CGImageDestinationRef destination =
        CGImageDestinationCreateWithURL((__bridge CFURLRef)[NSURL fileURLWithPath:path],
                                        (__bridge CFStringRef)type.identifier, 1, NULL);
    if (!destination) {
        CGImageRelease(image);
        return nil;
    }
    NSDictionary *options = @{
        (id)kCGImageDestinationEmbedThumbnail : @(thumbnail),
        (id)kCGImageDestinationLossyCompressionQuality : @0.9,
        (id)kCGImagePropertyOrientation : @6 // Turned: the thumbnail must come out upright.
    };
    CGImageDestinationAddImage(destination, image, (__bridge CFDictionaryRef)options);
    BOOL written = CGImageDestinationFinalize(destination);
    CFRelease(destination);
    CGImageRelease(image);
    return written ? path : nil;
}

static NSString *WriteMovie(NSString *directory, NSString *name, BOOL indexFirst) {
    NSString *path = [directory stringByAppendingPathComponent:name];
    NSError *error = nil;
    AVAssetWriter *writer = [AVAssetWriter assetWriterWithURL:[NSURL fileURLWithPath:path]
                                                     fileType:AVFileTypeQuickTimeMovie
                                                        error:&error];
    assert(writer);
    writer.shouldOptimizeForNetworkUse = indexFirst;
    AVAssetWriterInput *input =
        [AVAssetWriterInput assetWriterInputWithMediaType:AVMediaTypeVideo
                                           outputSettings:@{
                                               AVVideoCodecKey : AVVideoCodecTypeH264,
                                               AVVideoWidthKey : @1920,
                                               AVVideoHeightKey : @1080
                                           }];
    AVAssetWriterInputPixelBufferAdaptor *adaptor = [AVAssetWriterInputPixelBufferAdaptor
        assetWriterInputPixelBufferAdaptorWithAssetWriterInput:input
                                   sourcePixelBufferAttributes:@{
                                       (id)kCVPixelBufferPixelFormatTypeKey :
                                           @(kCVPixelFormatType_32BGRA),
                                       (id)kCVPixelBufferWidthKey : @1920,
                                       (id)kCVPixelBufferHeightKey : @1080
                                   }];
    [writer addInput:input];
    assert([writer startWriting]);
    [writer startSessionAtSourceTime:kCMTimeZero];
    for (int frame = 0; frame < 90; frame++) { // 3 seconds of noise: a large file.
        while (!input.readyForMoreMediaData)
            [NSThread sleepForTimeInterval:0.005];
        CVPixelBufferRef buffer = NULL;
        CVPixelBufferPoolCreatePixelBuffer(NULL, adaptor.pixelBufferPool, &buffer);
        assert(buffer);
        CVPixelBufferLockBaseAddress(buffer, 0);
        uint8_t *bytes = CVPixelBufferGetBaseAddress(buffer);
        size_t length = CVPixelBufferGetBytesPerRow(buffer) * 1080;
        for (size_t i = 0; i < length; i += 4)
            *(uint32_t *)(bytes + i) = arc4random();
        CVPixelBufferUnlockBaseAddress(buffer, 0);
        [adaptor appendPixelBuffer:buffer withPresentationTime:CMTimeMake(frame, 30)];
        CVPixelBufferRelease(buffer);
    }
    [input markAsFinished];
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    [writer finishWritingWithCompletionHandler:^{
        dispatch_semaphore_signal(done);
    }];
    dispatch_semaphore_wait(done, DISPATCH_TIME_FOREVER);
    assert(writer.status == AVAssetWriterStatusCompleted);
    return path;
}

static long long SizeOf(NSString *path) {
    return [[NSFileManager.defaultManager attributesOfItemAtPath:path error:nil] fileSize];
}

// most: bytes it may read; requests: how many reads it may ask the core for.
static void Check(NSString *remote, NSString *local, BOOL video, long long most, BOOL portrait,
                  int requests) {
    NSDictionary *server = @{@"kind" : @"smb", @"host" : @"nas", @"password" : @"pw"};
    Files[remote] = local;
    atomic_store(&Reads, 0);
    CGImageRef image = GSRemoteThumbnailCreate(server, remote, SizeOf(local), video, 180, nil);
    assert(image);
    size_t w = CGImageGetWidth(image), h = CGImageGetHeight(image);
    assert(MAX(w, h) <= 180 && MAX(w, h) >= 90);
    if (!video)
        assert(portrait ? h > w : w > h);
    CGImageRelease(image);
    NSLog(@"%@: %zux%zu from %lld of %lld bytes in %d reads", remote, w, h,
          GSRemoteThumbnailLastFetched, SizeOf(local), atomic_load(&Reads));
    assert(GSRemoteThumbnailLastFetched <= most && atomic_load(&Reads) <= requests);
}

int main(void) {
    @autoreleasepool {
        Files = [NSMutableDictionary dictionary];
        NSString *directory = [NSTemporaryDirectory()
            stringByAppendingPathComponent:[NSString
                                               stringWithFormat:@"remote-thumbs-%d", getpid()]];
        [NSFileManager.defaultManager createDirectoryAtPath:directory
                                withIntermediateDirectories:YES
                                                 attributes:nil
                                                      error:nil];
        const long long piece = 256 * 1024;
        // A JPEG's Exif preview: only the start of the file is read, and it is turned
        // like the photo.
        NSString *jpeg = WriteImage(directory, @"a.jpg", UTTypeJPEG, YES, 4000, 3000);
        assert(jpeg && SizeOf(jpeg) > 20 * piece);
        Check(@"/Photos/a.jpg", jpeg, NO, piece, YES, 1);
        // Anything else is read whole (under the limit), never decoded from a part.
        NSString *plain = WriteImage(directory, @"f.jpg", UTTypeJPEG, NO, 2000, 1500);
        assert(plain);
        Check(@"/Photos/f.jpg", plain, NO, SizeOf(plain) + piece, YES, 2); // The start, then all.
        NSString *heic = WriteImage(directory, @"b.heic", UTTypeHEIC, YES, 2000, 1500);
        if (heic)
            Check(@"/Photos/b.heic", heic, NO, SizeOf(heic) + piece, YES, 2);
        else
            NSLog(@"No HEIC encoder here: HEIC case skipped");
        NSString *png = WriteImage(directory, @"c.png", UTTypePNG, NO, 2000, 1500);
        assert(png);
        Check(@"/Photos/c.png", png, NO, SizeOf(png) + piece, YES, 2);
        // Over the limit (16 MB) and without an Exif preview: no thumbnail, and no more
        // than the first piece read.
        NSString *huge = WriteImage(directory, @"g.png", UTTypePNG, NO, 4000, 3000);
        assert(huge && SizeOf(huge) > 16 * 1024 * 1024);
        Files[@"/Photos/g.png"] = huge;
        assert(!GSRemoteThumbnailCreate(@{@"kind" : @"smb", @"host" : @"nas"}, @"/Photos/g.png",
                                        SizeOf(huge), NO, 180, nil));
        assert(GSRemoteThumbnailLastFetched <= piece);
        // Movies, with their index first or last: never the whole file.
        NSString *fast = WriteMovie(directory, @"d.mov", YES);
        NSString *slow = WriteMovie(directory, @"e.mov", NO);
        assert(SizeOf(slow) > 40 * piece);
        Check(@"/Photos/d.mov", fast, YES, SizeOf(fast) / 2, NO, 40);
        Check(@"/Photos/e.mov", slow, YES, SizeOf(slow) / 2, NO, 40);
        // A server that fails, a missing file, and a cancelled thumbnail: no image, quickly.
        NSDictionary *server = @{@"kind" : @"smb", @"host" : @"nas", @"password" : @"pw"};
        NSDate *start = NSDate.date;
        Offline = YES;
        assert(!GSRemoteThumbnailCreate(server, @"/Photos/a.jpg", SizeOf(jpeg), NO, 180, nil));
        assert(!GSRemoteThumbnailCreate(server, @"/Photos/e.mov", SizeOf(slow), YES, 180, nil));
        Offline = NO;
        assert(!GSRemoteThumbnailCreate(server, @"/Photos/none.jpg", 0, NO, 180, nil));
        atomic_store(&Reads, 0);
        assert(!GSRemoteThumbnailCreate(server, @"/Photos/e.mov", SizeOf(slow), YES, 180, ^BOOL {
            return YES;
        }));
        assert(atomic_load(&Reads) == 0 && -start.timeIntervalSinceNow < 10);
        // Reading in pieces returns exactly the file's bytes.
        GSRemoteReader *reader = [[GSRemoteReader alloc] initWithServer:server
                                                                   path:@"/Photos/c.png"
                                                                   size:0];
        NSData *whole = [NSData dataWithContentsOfFile:png];
        for (NSArray *range in @[
                 @[ @0, @10 ], @[ @(piece - 5), @10 ], @[ @(3 * piece + 7), @(2 * piece) ],
                 @[ @(whole.length - 3), @100 ]
             ]) {
            long long at = [range[0] longLongValue];
            NSUInteger length = [range[1] unsignedIntegerValue];
            NSData *got = [reader readAt:at length:length];
            NSRange want = NSMakeRange((NSUInteger)at, MIN(length, whole.length - (NSUInteger)at));
            assert([got isEqualToData:[whole subdataWithRange:want]]);
        }
        assert(reader.size == (long long)whole.length);
        [NSFileManager.defaultManager removeItemAtPath:directory error:nil];
        NSLog(@"PASS remote thumbnails: embedded previews, whole small photos, movies with the "
              @"index first or last, failures, cancel, exact pieces");
    }
    return 0;
}
