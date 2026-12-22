#import "GSFileItems.h"
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>

@implementation GSFileItem
@end

#pragma mark - XMP sidecar dates
// ISO 8601 as XMP writes it ("2023-05-06T14:30:12.5+02:00"), or EXIF style
// ("2023:05:06 14:30:12"). A full calendar date is required; the time is optional.
static NSDate *GSParseXMPDate(NSString *text) {
    static NSRegularExpression *pattern;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        pattern =
            [NSRegularExpression regularExpressionWithPattern:
                                     @"^(\\d{4})[-:](\\d{2})[-:](\\d{2})(?:[T ](\\d{2}):(\\d{2})"
                                     @"(?::(\\d{2})(?:[.,]\\d+)?)?)?\\s*(Z|[+-]\\d{2}:?\\d{2})?$"
                                                      options:0
                                                        error:nil];
    });
    text = [text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if (!text.length || text.length > 64)
        return nil;
    NSTextCheckingResult *match = [pattern firstMatchInString:text
                                                      options:0
                                                        range:NSMakeRange(0, text.length)];
    if (!match)
        return nil;
    NSInteger (^number)(NSUInteger) = ^NSInteger(NSUInteger group) {
        NSRange range = [match rangeAtIndex:group];
        return range.location == NSNotFound ? -1 : [text substringWithRange:range].integerValue;
    };
    NSInteger year = number(1), month = number(2), day = number(3), hour = number(4),
              minute = number(5), second = number(6);
    if (hour < 0)
        hour = minute = 0;
    if (second < 0)
        second = 0;
    if (month < 1 || month > 12 || day < 1 || day > 31 || hour > 23 || minute > 59 || second > 60)
        return nil;
    if (second == 60)
        second = 59; // A leap second.
    NSTimeZone *zone = NSTimeZone.localTimeZone;
    NSRange zoneRange = [match rangeAtIndex:7];
    if (zoneRange.location != NSNotFound) {
        NSString *z =
            [[text substringWithRange:zoneRange] stringByReplacingOccurrencesOfString:@":"
                                                                           withString:@""];
        if ([z isEqual:@"Z"])
            zone = [NSTimeZone timeZoneForSecondsFromGMT:0];
        else {
            NSInteger hours = [z substringWithRange:NSMakeRange(1, 2)].integerValue,
                      minutes = [z substringWithRange:NSMakeRange(3, 2)].integerValue;
            if (hours > 14 || minutes > 59)
                return nil;
            NSInteger offset = (hours * 3600 + minutes * 60) * ([z hasPrefix:@"-"] ? -1 : 1);
            zone = [NSTimeZone timeZoneForSecondsFromGMT:offset];
        }
    }
    NSCalendar *calendar = [NSCalendar calendarWithIdentifier:NSCalendarIdentifierGregorian];
    calendar.timeZone = zone;
    NSDateComponents *parts = [NSDateComponents new];
    parts.year = year;
    parts.month = month;
    parts.day = day;
    parts.hour = hour;
    parts.minute = minute;
    parts.second = second;
    NSDate *date = [calendar dateFromComponents:parts];
    if (!date)
        return nil;
    // Reject dates the calendar moved (February 30 becomes March 2).
    NSDateComponents *check =
        [calendar components:NSCalendarUnitYear | NSCalendarUnitMonth | NSCalendarUnitDay
                    fromDate:date];
    if (check.year != year || check.month != month || check.day != day)
        return nil;
    if (year < 1826 || date.timeIntervalSinceNow > 24 * 60 * 60)
        return nil;
    return date;
}

NSDate *GSXMPCaptureDate(NSData *xmp) {
    if (!xmp.length || xmp.length > (1 << 20))
        return nil;
    NSString *text = [[NSString alloc] initWithData:xmp encoding:NSUTF8StringEncoding]
                         ?: [[NSString alloc] initWithData:xmp encoding:NSISOLatin1StringEncoding];
    if (!text.length)
        return nil;
    for (NSString *property in @[
             @"exif:DateTimeOriginal", @"photoshop:DateCreated", @"xmp:CreateDate",
             @"xap:CreateDate", @"exif:DateTimeDigitized"
         ]) {
        NSString *name = [NSRegularExpression escapedPatternForString:property];
        // Attribute form (name="value") or element form (<name>value</name>).
        for (NSString *form in @[
                 [NSString stringWithFormat:@"[\\s<]%@\\s*=\\s*([\"'])(.*?)\\1", name],
                 [NSString stringWithFormat:@"<%@(?:\\s[^>]*)?>([^<]*)</%@>", name, name]
             ]) {
            NSRegularExpression *pattern = [NSRegularExpression regularExpressionWithPattern:form
                                                                                     options:0
                                                                                       error:nil];
            NSTextCheckingResult *match = [pattern firstMatchInString:text
                                                              options:0
                                                                range:NSMakeRange(0, text.length)];
            if (!match)
                continue;
            NSRange value = [match rangeAtIndex:match.numberOfRanges - 1];
            NSDate *date = GSParseXMPDate([text substringWithRange:value]);
            if (date)
                return date;
        }
    }
    return nil;
}

BOOL GSIsMediaFileName(NSString *name) {
    // "._name.MOV" files are macOS metadata that external drives often carry, not media.
    if ([name hasPrefix:@"._"])
        return NO;
    UTType *type = [UTType typeWithFilenameExtension:name.pathExtension];
    return type && ([type conformsToType:UTTypeImage] || [type conformsToType:UTTypeMovie] ||
                    [type conformsToType:UTTypeAudiovisualContent]);
}

BOOL GSIsSidecarFile(NSURL *url) {
    return [url.pathExtension.lowercaseString isEqual:@"xmp"] &&
           ![url.lastPathComponent hasPrefix:@"._"];
}

#pragma mark - Grouping
typedef NS_ENUM(NSInteger, GSFileKind) { GSFileOther, GSFileStill, GSFileVideo };
static GSFileKind GSKindOfFile(NSURL *url) {
    UTType *type = [UTType typeWithFilenameExtension:url.pathExtension];
    if (!type)
        return GSFileOther;
    if ([type conformsToType:UTTypeMovie])
        return GSFileVideo;
    if ([type conformsToType:UTTypeImage] && ![type conformsToType:UTTypeRAWImage])
        return GSFileStill;
    return GSFileOther;
}
// Folder + lower-case name, the key files and sidecars are matched by.
static NSString *GSFolderKey(NSURL *url, NSString *name) {
    return [[url.URLByDeletingLastPathComponent.path stringByAppendingString:@"/"]
        stringByAppendingString:name.lowercaseString];
}
static NSDate *GSReadSidecar(NSURL *url) {
    NSNumber *size = nil;
    if (![url getResourceValue:&size forKey:NSURLFileSizeKey error:nil] ||
        size.longLongValue <= 0 || size.longLongValue > (1 << 20))
        return nil;
    NSData *data = [NSData dataWithContentsOfURL:url options:0 error:nil];
    return GSXMPCaptureDate(data);
}

NSArray<GSFileItem *> *GSGroupFiles(NSArray<NSURL *> *media, NSArray<NSURL *> *sidecars,
                                    BOOL (^isLivePair)(NSURL *, NSURL *), NSUInteger *livePairs,
                                    NSUInteger *datedBySidecar) {
    // Sidecars by "folder/IMG_1.heic" (for IMG_1.HEIC.xmp) or "folder/img_1" (IMG_1.xmp).
    NSMutableDictionary<NSString *, NSURL *> *sidecarByKey = [NSMutableDictionary dictionary];
    for (NSURL *url in sidecars)
        if (GSIsSidecarFile(url))
            sidecarByKey[GSFolderKey(url, url.lastPathComponent.stringByDeletingPathExtension)] =
                url;
    NSMutableDictionary<NSString *, NSMutableArray<NSNumber *> *> *stills =
        [NSMutableDictionary dictionary];
    NSMutableDictionary<NSString *, NSMutableArray<NSNumber *> *> *videos =
        [NSMutableDictionary dictionary];
    for (NSUInteger i = 0; i < media.count; i++) {
        NSURL *url = media[i];
        GSFileKind kind = GSKindOfFile(url);
        if (kind == GSFileOther)
            continue;
        NSString *key = GSFolderKey(url, url.lastPathComponent.stringByDeletingPathExtension);
        NSMutableDictionary *target = kind == GSFileStill ? stills : videos;
        if (!target[key])
            target[key] = [NSMutableArray array];
        [target[key] addObject:@(i)];
    }
    // Pair only an unambiguous still and video; the queue checks the pair again.
    NSMutableDictionary<NSNumber *, NSNumber *> *partner = [NSMutableDictionary dictionary];
    NSMutableSet<NSNumber *> *consumed = [NSMutableSet set];
    NSUInteger pairs = 0;
    for (NSString *key in stills) {
        NSArray *s = stills[key], *v = videos[key];
        if (s.count != 1 || v.count != 1 || !isLivePair)
            continue;
        @autoreleasepool {
            if (!isLivePair(media [[s [0] unsignedIntegerValue]],
                            media [[v [0] unsignedIntegerValue]]))
                continue;
        }
        partner[s[0]] = v[0];
        [consumed addObject:v[0]];
        pairs++;
    }
    NSMutableDictionary<NSString *, id> *dates = [NSMutableDictionary dictionary];
    NSDate * (^sidecarDate)(NSURL *) = ^NSDate *(NSURL *file) {
        for (NSString *key in @[
                 GSFolderKey(file, file.lastPathComponent),
                 GSFolderKey(file, file.lastPathComponent.stringByDeletingPathExtension)
             ]) {
            NSURL *sidecar = sidecarByKey[key];
            if (!sidecar)
                continue;
            id cached = dates[sidecar.path];
            if (!cached) {
                cached = GSReadSidecar(sidecar) ?: (id)NSNull.null;
                dates[sidecar.path] = cached;
            }
            if ([cached isKindOfClass:NSDate.class])
                return cached;
        }
        return nil;
    };
    NSMutableArray<GSFileItem *> *items = [NSMutableArray arrayWithCapacity:media.count];
    NSUInteger dated = 0;
    for (NSUInteger i = 0; i < media.count; i++) {
        @autoreleasepool {
            if ([consumed containsObject:@(i)])
                continue;
            GSFileItem *item = [GSFileItem new];
            NSNumber *video = partner[@(i)];
            item.files = video ? @[ media[i], media[video.unsignedIntegerValue] ] : @[ media[i] ];
            for (NSURL *file in item.files) {
                item.date = sidecarDate(file);
                if (item.date)
                    break;
            }
            if (item.date)
                dated++;
            [items addObject:item];
        }
    }
    if (livePairs)
        *livePairs = pairs;
    if (datedBySidecar)
        *datedBySidecar = dated;
    return items;
}
