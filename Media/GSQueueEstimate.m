#import "GSQueueEstimate.h"
#import "../Shared/GSLocalization.h"
// Uploads completed within this window measure the current speed.
static const NSTimeInterval GSEstimateWindow = 30 * 60;
static long long GSNumber(NSDictionary *job, NSString *key) {
    id value = job[key];
    return [value isKindOfClass:NSNumber.class] ? [value longLongValue] : 0;
}
NSDictionary *GSQueueEstimate(NSArray<NSDictionary *> *jobs, NSTimeInterval now,
                              NSInteger concurrent) {
    NSSet *unfinished =
        [NSSet setWithArray:@[ @"pending", @"preparing", @"uploading", @"committing" ]];
    long long bytes = 0, recentBytes = 0;
    NSUInteger items = 0, recentCount = 0;
    double firstStart = 0, lastEnd = 0;
    // Fallback: average speed of single uploads (durationMs), times parallel uploads.
    double singleBytes = 0, singleSeconds = 0;
    for (NSDictionary *job in jobs) {
        if (![job isKindOfClass:NSDictionary.class])
            continue;
        NSString *state = job[@"state"];
        long long total = GSNumber(job, @"total"), uploaded = GSNumber(job, @"uploaded");
        if ([unfinished containsObject:state ?: @""]) {
            items++;
            bytes += MAX(total - uploaded, 0);
            continue;
        }
        if (![state isEqual:@"completed"])
            continue;
        double completed = GSNumber(job, @"completed"),
               started = GSNumber(job, @"startedMs") / 1000.0,
               duration = GSNumber(job, @"durationMs") / 1000.0;
        if (total <= 0 || duration <= 0)
            continue;
        singleBytes += total;
        singleSeconds += duration;
        if (completed > 0 && started > 0 && now - completed <= GSEstimateWindow) {
            recentBytes += total;
            recentCount++;
            firstStart = firstStart > 0 ? MIN(firstStart, started) : started;
            lastEnd = MAX(lastEnd, completed);
        }
    }
    if (!items)
        return nil;
    double rate = 0;
    if (recentCount >= 2 && lastEnd - firstStart >= 10)
        rate = recentBytes / (lastEnd - firstStart);
    else if (singleSeconds > 0)
        rate = singleBytes / singleSeconds * MAX(MIN(concurrent, (NSInteger)items), 1);
    NSMutableDictionary *estimate = [@{@"items" : @(items), @"bytes" : @(bytes)} mutableCopy];
    if (rate > 0) {
        estimate[@"bytesPerSecond"] = @(rate);
        estimate[@"seconds"] = @(bytes / rate);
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
