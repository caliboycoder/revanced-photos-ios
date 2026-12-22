#import <AVFoundation/AVFoundation.h>
#import <ImageIO/ImageIO.h>
#import <CoreImage/CoreImage.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
// Writes <out>/<stem>.JPG and <out>/<stem>.MOV sharing an Apple Live Photo content
// identifier (argv[3]; "none" writes no identifier), like the Camera app does.
static CVPixelBufferRef Frame(int i) {
    CVPixelBufferRef buffer = NULL;
    NSDictionary *attrs = @{(id)kCVPixelBufferIOSurfacePropertiesKey : @{}};
    CVPixelBufferCreate(NULL, 64, 64, kCVPixelFormatType_32BGRA, (__bridge CFDictionaryRef)attrs, &buffer);
    CVPixelBufferLockBaseAddress(buffer, 0);
    memset(CVPixelBufferGetBaseAddress(buffer), i * 40, CVPixelBufferGetDataSize(buffer));
    CVPixelBufferUnlockBaseAddress(buffer, 0);
    return buffer;
}
int main(int argc, char **argv) {
    @autoreleasepool {
        NSString *dir = @(argv[1]), *stem = @(argv[2]), *ident = @(argv[3]);
        BOOL still = argc < 5 || strcmp(argv[4], "nostill");
        NSURL *jpg = [NSURL fileURLWithPath:[dir stringByAppendingPathComponent:[stem stringByAppendingString:@".JPG"]]];
        NSURL *mov = [NSURL fileURLWithPath:[dir stringByAppendingPathComponent:[stem stringByAppendingString:@".MOV"]]];
        [NSFileManager.defaultManager removeItemAtURL:mov error:nil];
        CIImage *image = [CIImage imageWithColor:[CIColor colorWithRed:0.2 green:0.5 blue:0.8]];
        CGImageRef cg = [[CIContext context] createCGImage:image fromRect:CGRectMake(0, 0, 64, 64)];
        CGImageDestinationRef d = CGImageDestinationCreateWithURL((__bridge CFURLRef)jpg, (__bridge CFStringRef)UTTypeJPEG.identifier, 1, NULL);
        NSMutableDictionary *props = [NSMutableDictionary dictionary];
        if (![ident isEqual:@"none"])
            props[(id)kCGImagePropertyMakerAppleDictionary] = @{@"17" : ident};
        CGImageDestinationAddImage(d, cg, (__bridge CFDictionaryRef)props);
        if (!CGImageDestinationFinalize(d)) { fprintf(stderr, "jpeg failed\n"); return 1; }
        NSError *error = nil;
        AVAssetWriter *w = [AVAssetWriter assetWriterWithURL:mov fileType:AVFileTypeQuickTimeMovie error:&error];
        if (![ident isEqual:@"none"]) {
            AVMutableMetadataItem *item = [AVMutableMetadataItem metadataItem];
            item.keySpace = AVMetadataKeySpaceQuickTimeMetadata;
            item.key = @"com.apple.quicktime.content.identifier";
            item.value = ident;
            item.dataType = (__bridge NSString *)kCMMetadataBaseDataType_UTF8;
            w.metadata = @[ item ];
        }
        AVAssetWriterInput *video = [AVAssetWriterInput assetWriterInputWithMediaType:AVMediaTypeVideo outputSettings:@{AVVideoCodecKey : AVVideoCodecTypeH264, AVVideoWidthKey : @64, AVVideoHeightKey : @64}];
        video.expectsMediaDataInRealTime = NO;
        AVAssetWriterInputPixelBufferAdaptor *adaptor = [AVAssetWriterInputPixelBufferAdaptor assetWriterInputPixelBufferAdaptorWithAssetWriterInput:video sourcePixelBufferAttributes:nil];
        [w addInput:video];
        AVAssetWriterInputMetadataAdaptor *meta = nil;
        if (still) {
            NSDictionary *spec = @{
                (id)kCMMetadataFormatDescriptionMetadataSpecificationKey_Identifier : @"mdta/com.apple.quicktime.still-image-time",
                (id)kCMMetadataFormatDescriptionMetadataSpecificationKey_DataType : (id)kCMMetadataBaseDataType_SInt8
            };
            CMFormatDescriptionRef desc = NULL;
            CMMetadataFormatDescriptionCreateWithMetadataSpecifications(NULL, kCMMetadataFormatType_Boxed, (__bridge CFArrayRef)@[ spec ], &desc);
            AVAssetWriterInput *mi = [AVAssetWriterInput assetWriterInputWithMediaType:AVMediaTypeMetadata outputSettings:nil sourceFormatHint:desc];
            meta = [AVAssetWriterInputMetadataAdaptor assetWriterInputMetadataAdaptorWithAssetWriterInput:mi];
            [w addInput:mi];
        }
        if (![w startWriting]) { fprintf(stderr, "writer: %s\n", w.error.description.UTF8String); return 1; }
        [w startSessionAtSourceTime:kCMTimeZero];
        if (meta) {
            AVMutableMetadataItem *s = [AVMutableMetadataItem metadataItem];
            s.key = @"com.apple.quicktime.still-image-time";
            s.keySpace = AVMetadataKeySpaceQuickTimeMetadata;
            s.value = @(-1);
            s.dataType = (__bridge NSString *)kCMMetadataBaseDataType_SInt8;
            AVTimedMetadataGroup *g = [[AVTimedMetadataGroup alloc] initWithItems:@[ s ] timeRange:CMTimeRangeMake(CMTimeMake(0, 30), CMTimeMake(1, 30))];
            while (!meta.assetWriterInput.readyForMoreMediaData) usleep(1000);
            if (![meta appendTimedMetadataGroup:g]) { fprintf(stderr, "meta append failed\n"); return 1; }
            [meta.assetWriterInput markAsFinished];
        }
        for (int i = 0; i < 10; i++) {
            while (!video.readyForMoreMediaData) usleep(1000);
            CVPixelBufferRef f = Frame(i);
            [adaptor appendPixelBuffer:f withPresentationTime:CMTimeMake(i, 30)];
            CVPixelBufferRelease(f);
        }
        [video markAsFinished];
        dispatch_semaphore_t done = dispatch_semaphore_create(0);
        [w finishWritingWithCompletionHandler:^{ dispatch_semaphore_signal(done); }];
        dispatch_semaphore_wait(done, DISPATCH_TIME_FOREVER);
        if (w.status != AVAssetWriterStatusCompleted) { fprintf(stderr, "finish: %s\n", w.error.description.UTF8String); return 1; }
        printf("%s %s\n", jpg.path.UTF8String, mov.path.UTF8String);
    }
    return 0;
}
