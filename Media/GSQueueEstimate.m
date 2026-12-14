#import "GSQueueEstimate.h"
#import "../Shared/GSLocalization.h"
static double GSNumberValue(NSDictionary *stats, NSString *key) {
    id value = stats[key];
    return [value isKindOfClass:NSNumber.class] ? [value doubleValue] : 0;
}
NSDictionary *GSQueueEstimateFromStats(NSDictionary *stats) {
    if (![stats isKindOfClass:NSDictionary.class])
        return nil;
    long long items = (long long)GSNumberValue(stats, @"items"),
              bytes = (long long)GSNumberValue(stats, @"bytes");
    double rate = GSNumberValue(stats, @"bytesPerSecond");
    if (items <= 0)
        return nil;
    NSMutableDictionary *estimate =
        [@{@"items" : @(items),
           @"bytes" : @(MAX(bytes, 0))} mutableCopy];
    if (rate > 0) {
        estimate[@"bytesPerSecond"] = @(rate);
        estimate[@"seconds"] = @(MAX(bytes, 0) / rate);
    }
    return estimate;
}
static NSString *GSDurationLeft(NSTimeInterval seconds) {
    NSDateComponentsFormatter *formatter = [NSDateComponentsFormatter new];
    formatter.unitsStyle = NSDateComponentsFormatterUnitsStyleShort;
    formatter.maximumUnitCount = 2;
    formatter.allowedUnits = seconds >= 86400  ? NSCalendarUnitDay | NSCalendarUnitHour
                             : seconds >= 3600 ? NSCalendarUnitHour | NSCalendarUnitMinute
                                               : NSCalendarUnitMinute;
    // Round up to whole minutes: "1 min" rather than "0 min" for a short wait.
    return [formatter stringFromTimeInterval:MAX(ceil(seconds / 60) * 60, 60)] ?: @"";
}
NSString *GSQueueEstimateText(NSDictionary *estimate) {
    if (!estimate)
        return nil;
    NSString *size = [NSByteCountFormatter stringFromByteCount:[estimate[@"bytes"] longLongValue]
                                                    countStyle:NSByteCountFormatterCountStyleFile];
    NSString *first = [NSString stringWithFormat:GSL(@"%lu items left · %@ to upload"),
                                                 [estimate[@"items"] unsignedLongValue], size];
    if (!estimate[@"seconds"])
        return [first stringByAppendingFormat:@"\n%@", GSL(@"Estimating time left…")];
    double mbps = [estimate[@"bytesPerSecond"] doubleValue] * 8 / 1e6;
    NSString *speed = [NSString stringWithFormat:mbps >= 10 ? @"%.0f Mbps" : @"%.1f Mbps", mbps];
    return [first
        stringByAppendingFormat:@"\n%@",
                                [NSString stringWithFormat:GSL(@"About %@ remaining at %@"),
                                                           GSDurationLeft(
                                                               [estimate[@"seconds"] doubleValue]),
                                                           speed]];
}
