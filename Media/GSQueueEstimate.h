#pragma once
#import <Foundation/Foundation.h>
// Time left for the upload queue, from the core's "queue_stats" reply (items,
// bytes, bytesPerSecond; the speed is measured there from recent uploads, so it
// includes per-item overhead and parallel uploads). Keys: items, bytes, and when the
// speed is known, bytesPerSecond and seconds. Returns nil when nothing is waiting.
FOUNDATION_EXPORT NSDictionary *GSQueueEstimateFromStats(NSDictionary *stats);
// Two lines for the status row, e.g. "120 items left · 4.2 GB to upload" and
// "About 1 hr 20 min remaining at 35 Mbps". nil when nothing is waiting.
FOUNDATION_EXPORT NSString *GSQueueEstimateText(NSDictionary *estimate);
