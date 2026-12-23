#pragma once
#import <Foundation/Foundation.h>

// UIKit lifecycle adapter, installed when Google Photos launches in either build.
FOUNDATION_EXPORT void GSStartBackupIntegration(void);
// Main-thread lifecycle input; the monitor itself uses only Foundation.
FOUNDATION_EXPORT void GSSetUploadHostForeground(BOOL foreground);
// Nonblocking snapshots, including while daemon/embedded requests are waiting.
FOUNDATION_EXPORT BOOL GSUploadHostForeground(void);
// Uploads in flight for the signed-in account while online and in the foreground.
FOUNDATION_EXPORT BOOL GSUploadQueueActive(void);
// Posted on the main thread after each poll and foreground change.
FOUNDATION_EXPORT NSNotificationName const GSUploadMonitorDidUpdateNotification;
FOUNDATION_EXPORT NSDictionary *GSUploadMonitorSnapshot(void);
