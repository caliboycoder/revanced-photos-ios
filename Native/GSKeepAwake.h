#pragma once
#import <Foundation/Foundation.h>

// Screen adapter implemented by GSBackupLifecycle.m. Called on the main thread.
FOUNDATION_EXPORT BOOL GSHostIdleTimerDisabled(void);
FOUNDATION_EXPORT void GSSetHostIdleTimerDisabled(BOOL disabled);
FOUNDATION_EXPORT double GSHostBrightness(void);
FOUNDATION_EXPORT void GSSetHostBrightness(double brightness);
FOUNDATION_EXPORT BOOL GSShowDimOverlay(void);
FOUNDATION_EXPORT void GSHideDimOverlay(BOOL animated);

// Main-thread inputs. Keeps the screen on while uploads run in the foreground and,
// when the user opts in, dims it after a period without touches.
FOUNDATION_EXPORT void GSKeepAwakeUpdate(BOOL foreground, BOOL active, BOOL backupRunning);
FOUNDATION_EXPORT void GSKeepAwakeUserActivity(void);
// Other long work that needs the screen on (Library checks): counted holds, released
// with NO. One owner of the idle timer, so neither hands it back under the other.
FOUNDATION_EXPORT void GSKeepAwakeHold(BOOL hold);
FOUNDATION_EXPORT BOOL GSBackupDimmingEnabled(void);
FOUNDATION_EXPORT void GSSetBackupDimming(BOOL enabled);
