#import "../Media/GSFileItems.h"
#include <assert.h>

static NSDate *Date(NSString *xmp) {
    return GSXMPCaptureDate([xmp dataUsingEncoding:NSUTF8StringEncoding]);
}
static NSTimeInterval UTC(NSInteger y, NSInteger mo, NSInteger d, NSInteger h, NSInteger mi,
                          NSInteger s, NSInteger offset) {
    NSCalendar *calendar = [NSCalendar calendarWithIdentifier:NSCalendarIdentifierGregorian];
    calendar.timeZone = [NSTimeZone timeZoneForSecondsFromGMT:offset];
    NSDateComponents *c = [NSDateComponents new];
    c.year = y;
    c.month = mo;
    c.day = d;
    c.hour = h;
    c.minute = mi;
    c.second = s;
    return [calendar dateFromComponents:c].timeIntervalSince1970;
}
// Local wall-clock time on that date (daylight saving time included).
static NSTimeInterval Local(NSInteger y, NSInteger mo, NSInteger d, NSInteger h, NSInteger mi,
                            NSInteger sec) {
    NSCalendar *calendar = [NSCalendar calendarWithIdentifier:NSCalendarIdentifierGregorian];
    calendar.timeZone = NSTimeZone.localTimeZone;
    NSDateComponents *c = [NSDateComponents new];
    c.year = y;
    c.month = mo;
    c.day = d;
    c.hour = h;
    c.minute = mi;
    c.second = sec;
    return [calendar dateFromComponents:c].timeIntervalSince1970;
}
static NSURL *Write(NSString *dir, NSString *name, NSString *text) {
    NSURL *url = [NSURL fileURLWithPath:[dir stringByAppendingPathComponent:name]];
    assert([text writeToURL:url atomically:YES encoding:NSUTF8StringEncoding error:nil]);
    return url;
}
int main(void) {
    @autoreleasepool {
        // Attribute form (Lightroom, darktable) with a time zone.
        NSString *lightroom =
            @"<x:xmpmeta xmlns:x=\"adobe:ns:meta/\"><rdf:RDF><rdf:Description "
            @"xmp:CreateDate=\"2020-01-01T00:00:00\" "
            @"exif:DateTimeOriginal=\"2023-05-06T14:30:12.45+02:00\"/></rdf:RDF></x:xmpmeta>";
        assert(Date(lightroom).timeIntervalSince1970 == UTC(2023, 5, 6, 14, 30, 12, 7200));
        // Element form, Z, and the priority order (DateTimeOriginal first).
        NSString *element = @"<rdf:Description><photoshop:DateCreated>2019-07-04T08:00:00Z"
                            @"</photoshop:DateCreated><exif:DateTimeOriginal>2018-02-03T04:05:06Z"
                            @"</exif:DateTimeOriginal></rdf:Description>";
        assert(Date(element).timeIntervalSince1970 == UTC(2018, 2, 3, 4, 5, 6, 0));
        // Without a time zone it is local time; EXIF colons; date only; old xap prefix.
        assert(Date(@"<a exif:DateTimeOriginal='2021:12:24 18:00:00'/>").timeIntervalSince1970 ==
               Local(2021, 12, 24, 18, 0, 0));
        assert(Date(@"<a photoshop:DateCreated=\"2015-08-09\"/>").timeIntervalSince1970 ==
               Local(2015, 8, 9, 0, 0, 0));
        assert(Date(@"<a xap:CreateDate=\"2010-01-02T03:04:05-05:00\"/>").timeIntervalSince1970 ==
               UTC(2010, 1, 2, 3, 4, 5, -18000));
        assert(Date(@"<a exif:DateTimeOriginal=\"2016-12-31T23:59:60Z\"/>").timeIntervalSince1970 ==
               UTC(2016, 12, 31, 23, 59, 59, 0));
        // Invalid, impossible, ancient and future dates are ignored, falling back in order.
        for (NSString *bad in @[
                 @"", @"<a exif:DateTimeOriginal=\"\"/>",
                 @"<a exif:DateTimeOriginal=\"0000:00:00 00:00:00\"/>",
                 @"<a exif:DateTimeOriginal=\"2023-02-30T10:00:00\"/>",
                 @"<a exif:DateTimeOriginal=\"2023-13-01\"/>",
                 @"<a exif:DateTimeOriginal=\"1700-01-01\"/>",
                 @"<a exif:DateTimeOriginal=\"2999-01-01\"/>",
                 @"<a exif:DateTimeOriginal=\"2023-01-01T10:00:00+25:00\"/>",
                 @"<a exif:DateTimeOriginalX=\"2023-01-01\"/>", @"not xml at all"
             ])
            assert(!Date(bad));
        assert(Date(@"<a exif:DateTimeOriginal=\"2023-02-30\" xmp:CreateDate=\"2022-03-04\"/>")
                   .timeIntervalSince1970 == Local(2022, 3, 4, 0, 0, 0));
        assert(!GSXMPCaptureDate(nil) &&
               !GSXMPCaptureDate([NSMutableData dataWithLength:(1 << 20) + 1]));

        assert(GSIsMediaFileName(@"IMG_1.HEIC") && GSIsMediaFileName(@"clip.mov") &&
               GSIsMediaFileName(@"a.MP4") && GSIsMediaFileName(@"raw.DNG") &&
               !GSIsMediaFileName(@"._IMG_1.HEIC") && !GSIsMediaFileName(@"notes.txt") &&
               !GSIsMediaFileName(@"IMG_1.HEIC.xmp") && !GSIsMediaFileName(@"noext"));
        assert(GSIsSidecarFile([NSURL fileURLWithPath:@"/a/IMG_1.HEIC.XMP"]) &&
               GSIsSidecarFile([NSURL fileURLWithPath:@"/a/IMG_1.xmp"]) &&
               !GSIsSidecarFile([NSURL fileURLWithPath:@"/a/._IMG_1.xmp"]) &&
               !GSIsSidecarFile([NSURL fileURLWithPath:@"/a/IMG_1.HEIC"]));

        NSString *root =
            [NSTemporaryDirectory() stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
        NSString *other = [root stringByAppendingPathComponent:@"other"];
        assert([NSFileManager.defaultManager createDirectoryAtPath:other
                                       withIntermediateDirectories:YES
                                                        attributes:nil
                                                             error:nil]);
        NSURL *still = Write(root, @"IMG_1.HEIC", @"s"), *video = Write(root, @"img_1.mov", @"v"),
              *lone = Write(root, @"IMG_2.JPG", @"s"), *clip = Write(root, @"IMG_3.MOV", @"v"),
              *notLive = Write(root, @"IMG_4.JPG", @"s"),
              *notLiveVideo = Write(root, @"IMG_4.MOV", @"v"),
              *twinA = Write(root, @"IMG_5.JPG", @"s"), *twinB = Write(root, @"IMG_5.PNG", @"s"),
              *twinVideo = Write(root, @"IMG_5.MOV", @"v"),
              *elsewhere = Write(other, @"IMG_1.MOV", @"v"), *raw = Write(root, @"IMG_6.DNG", @"r"),
              *rawVideo = Write(root, @"IMG_6.MOV", @"v");
        NSURL *sidecarFull =
            Write(root, @"IMG_1.HEIC.xmp", @"<a exif:DateTimeOriginal=\"2001-02-03T04:05:06Z\"/>");
        NSURL *sidecarStem =
            Write(root, @"IMG_2.xmp", @"<a xmp:CreateDate=\"2002-03-04T05:06:07Z\"/>");
        NSURL *sidecarVideo = Write(root, @"IMG_3.MOV.xmp", @"<a xmp:CreateDate=\"bad\"/>");
        NSArray *media = @[
            still, lone, video, clip, notLive, notLiveVideo, twinA, twinB, twinVideo, elsewhere,
            raw, rawVideo
        ];
        NSMutableArray *asked = [NSMutableArray array];
        NSUInteger pairs = 0, dated = 0;
        NSArray<GSFileItem *> *items = GSGroupFiles(
            media, @[ sidecarFull, sidecarStem, sidecarVideo ],
            ^BOOL(NSURL *s, NSURL *v) {
                [asked addObject:@[ s.lastPathComponent, v.lastPathComponent ]];
                return ![s isEqual:notLive];
            },
            &pairs, &dated);
        // Only unambiguous still/video name matches in the same folder are checked; a RAW
        // is not a Live Photo still.
        assert(asked.count == 2 && [asked containsObject:(@[ @"IMG_1.HEIC", @"img_1.mov" ])] &&
               [asked containsObject:(@[ @"IMG_4.JPG", @"IMG_4.MOV" ])]);
        assert(pairs == 1 && dated == 2);
        // Order follows the selection; the paired video is absorbed into its still.
        NSArray *expected = @[
            @[ still, video ], @[ lone ], @[ clip ], @[ notLive ], @[ notLiveVideo ], @[ twinA ],
            @[ twinB ], @[ twinVideo ], @[ elsewhere ], @[ raw ], @[ rawVideo ]
        ];
        assert(items.count == expected.count);
        for (NSUInteger i = 0; i < items.count; i++)
            assert([items[i].files isEqual:expected[i]]);
        assert(items[0].date.timeIntervalSince1970 == UTC(2001, 2, 3, 4, 5, 6, 0));
        assert(items[1].date.timeIntervalSince1970 == UTC(2002, 3, 4, 5, 6, 7, 0));
        for (NSUInteger i = 2; i < items.count; i++)
            assert(!items[i].date); // Unreadable sidecar and files without one.
        // No checker: nothing is paired.
        items = GSGroupFiles(media, @[], nil, &pairs, &dated);
        assert(items.count == media.count && pairs == 0 && dated == 0);
        [NSFileManager.defaultManager removeItemAtPath:root error:nil];
        NSLog(@"PASS XMP sidecar dates (attribute, element, zones, EXIF, fallbacks, invalid) and "
              @"Files Live Photo grouping");
    }
    return 0;
}
