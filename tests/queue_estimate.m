// Upload queue time estimate (Media/GSQueueEstimate.m).
#import "../Media/GSQueueEstimate.h"
#include <assert.h>
static NSDictionary *Done(long long bytes, double startedSeconds, double completedSeconds) {
    return @{
        @"state" : @"completed",
        @"total" : @(bytes),
        @"uploaded" : @(bytes),
        @"startedMs" : @((long long)(startedSeconds * 1000)),
        @"completed" : @((long long)completedSeconds),
        @"durationMs" : @((long long)((completedSeconds - startedSeconds) * 1000))
    };
}
static NSDictionary *Waiting(NSString *state, long long total, long long uploaded) {
    return @{@"state" : state, @"total" : @(total), @"uploaded" : @(uploaded)};
}
int main(void) {
    @autoreleasepool {
        double now = 1800000000;
        assert(!GSQueueEstimate(@[], now, 1));
        assert(!GSQueueEstimate(@[ Done(10, now - 20, now - 10) ], now, 1));
        // No speed yet: counts only.
        NSDictionary *first = GSQueueEstimate(@[ Waiting(@"pending", 1000, 0) ], now, 1);
        assert([first[@"items"] isEqual:@1] && [first[@"bytes"] isEqual:@1000] &&
               !first[@"seconds"]);
        assert([GSQueueEstimateText(first) containsString:@"\n"]);
        // Recent uploads: 30 MB finished over 60 s of wall time = 0.5 MB/s, whatever the
        // per-upload durations; 15 MB left (one upload half sent) = 30 s.
        NSArray *jobs = @[
            Done(10000000, now - 100, now - 80), Done(10000000, now - 80, now - 60),
            Done(10000000, now - 60, now - 40), Waiting(@"uploading", 10000000, 5000000),
            Waiting(@"pending", 10000000, 0), Waiting(@"failed", 999, 0),
            Waiting(@"cancelled", 999, 0)
        ];
        NSDictionary *recent = GSQueueEstimate(jobs, now, 1);
        assert([recent[@"items"] isEqual:@2] && [recent[@"bytes"] isEqual:@15000000]);
        assert(fabs([recent[@"bytesPerSecond"] doubleValue] - 500000) < 1);
        assert(fabs([recent[@"seconds"] doubleValue] - 30) < 0.01);
        NSString *text = GSQueueEstimateText(recent);
        assert([text containsString:@"4 Mbps"] || [text containsString:@"4.0 Mbps"]);
        // Only old uploads: per-upload speed times parallel uploads (2), capped by the
        // number of waiting items.
        NSArray *old = @[
            Done(1000000, now - 9000, now - 8999), Waiting(@"pending", 4000000, 0),
            Waiting(@"pending", 4000000, 0)
        ];
        NSDictionary *fallback = GSQueueEstimate(old, now, 4);
        assert(fabs([fallback[@"bytesPerSecond"] doubleValue] - 2000000) < 1);
        assert(fabs([fallback[@"seconds"] doubleValue] - 4) < 0.01);
        NSLog(@"PASS queue estimate: counts, recent wall-clock speed, per-upload fallback, text");
    }
    return 0;
}
