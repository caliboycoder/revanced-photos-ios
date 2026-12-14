// Upload queue time estimate text (Media/GSQueueEstimate.m). The speed itself is
// computed by the core (internal/service/stats.go, TestQueueStatsAndRecentPage).
#import "../Media/GSQueueEstimate.h"
#include <assert.h>
int main(void) {
    @autoreleasepool {
        assert(!GSQueueEstimateFromStats(nil));
        assert(!GSQueueEstimateFromStats(@{@"items" : @0, @"bytes" : @0}));
        assert(!GSQueueEstimateFromStats((NSDictionary *)@[]));
        NSDictionary *unknown = GSQueueEstimateFromStats(@{@"items" : @2, @"bytes" : @1000});
        assert([unknown[@"items"] isEqual:@2] && !unknown[@"seconds"]);
        assert([GSQueueEstimateText(unknown) containsString:@"\n"]);
        NSDictionary *known = GSQueueEstimateFromStats(
            @{@"items" : @2,
              @"bytes" : @15000000,
              @"bytesPerSecond" : @500000});
        assert(fabs([known[@"seconds"] doubleValue] - 30) < 0.01);
        NSString *text = GSQueueEstimateText(known);
        assert([text containsString:@"4.0 Mbps"] && [text containsString:@"2 items left"]);
        NSLog(@"PASS queue estimate: no work, unknown speed, known speed, text");
    }
    return 0;
}
