#pragma once
#import <Foundation/Foundation.h>
// Time left for the upload queue, from the jobs returned by the "list" request.
// Keys: items (unfinished jobs), bytes (bytes still to send), and when the speed is
// known, bytesPerSecond and seconds. Returns nil when nothing is waiting.
// The speed is measured from recent uploads, so it includes per-item overhead
// (preparing, committing) and parallel uploads.
FOUNDATION_EXPORT NSDictionary *GSQueueEstimate(NSArray<NSDictionary *> *jobs, NSTimeInterval now,
                                                NSInteger concurrent);
// Two lines for the status row, e.g. "120 items left · 4.2 GB to upload" and
// "About 1 hr 20 min remaining at 35 Mbps". nil when nothing is waiting.
FOUNDATION_EXPORT NSString *GSQueueEstimateText(NSDictionary *estimate);
