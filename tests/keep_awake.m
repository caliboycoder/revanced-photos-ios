#import <Foundation/Foundation.h>
#import "../Native/GSKeepAwake.h"
#include <assert.h>

static BOOL idleTimerDisabled, overlayVisible, windowAvailable = YES;
static double brightness = 0.6;

BOOL GSHostIdleTimerDisabled(void) {
    assert(NSThread.isMainThread);
    return idleTimerDisabled;
}
void GSSetHostIdleTimerDisabled(BOOL disabled) {
    assert(NSThread.isMainThread);
    idleTimerDisabled = disabled;
}
double GSHostBrightness(void) {
    return brightness;
}
void GSSetHostBrightness(double value) {
    assert(NSThread.isMainThread);
    brightness = value;
}
BOOL GSShowDimOverlay(void) {
    if (!windowAvailable)
        return NO;
    overlayVisible = YES;
    return YES;
}
void GSHideDimOverlay(BOOL animated) {
    overlayVisible = NO;
}

static const NSTimeInterval DimDelay = GS_DIM_DELAY;
static void Spin(NSTimeInterval seconds) {
    [NSRunLoop.currentRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:seconds]];
}
static BOOL Dimmed(void) {
    return overlayVisible && brightness == 0;
}
// A macro, so a failure names the step that failed.
#define AssertAwake(expectedBrightness)                                                            \
    do {                                                                                           \
        if (overlayVisible || brightness != (expectedBrightness)) {                                \
            NSLog(@"FAIL line %d: overlay %d, brightness %.2f", __LINE__, overlayVisible,          \
                  brightness);                                                                     \
            abort();                                                                               \
        }                                                                                          \
    } while (0)
static void Backup(BOOL foreground, BOOL active, BOOL running) {
    GSKeepAwakeUpdate(foreground, active, running);
}

int main(void) {
    @autoreleasepool {
        [NSUserDefaults.standardUserDefaults removeObjectForKey:@"GSBackupDimmingEnabled"];

        // Keep-awake alone: no dimming unless the user opts in.
        assert(!GSBackupDimmingEnabled());
        Backup(YES, YES, YES);
        assert(idleTimerDisabled);
        Spin(DimDelay * 4);
        AssertAwake(0.6);
        Backup(YES, YES, NO);
        assert(!idleTimerDisabled);

        // The host owned the idle timer before the backup: keep its value afterwards.
        idleTimerDisabled = YES;
        Backup(YES, YES, YES);
        Backup(YES, YES, NO);
        assert(idleTimerDisabled);
        idleTimerDisabled = NO;

        // The host re-enabled the idle timer mid-backup: take it back, release at the end.
        Backup(YES, YES, YES);
        idleTimerDisabled = NO;
        Backup(YES, YES, YES);
        assert(idleTimerDisabled);
        Backup(NO, NO, YES);
        assert(!idleTimerDisabled);

        // Opt in: dims after the inactivity delay, never before.
        GSSetBackupDimming(YES);
        Backup(YES, YES, YES);
        Spin(DimDelay / 3);
        AssertAwake(0.6);
        Spin(DimDelay * 3);
        assert(Dimmed());

        // Repeated monitor updates while dimmed keep the brightness to restore.
        Backup(YES, YES, YES);
        Spin(DimDelay * 3);
        Backup(YES, YES, YES);
        GSKeepAwakeUserActivity();
        AssertAwake(0.6);

        // Touches keep postponing the dim.
        for (int i = 0; i < 6; i++) {
            Spin(DimDelay / 2);
            GSKeepAwakeUserActivity();
            AssertAwake(0.6);
        }
        Spin(DimDelay * 3);
        assert(Dimmed());

        // Losing active state wakes at once and stays awake until active again.
        Backup(YES, NO, YES);
        AssertAwake(0.6);
        assert(idleTimerDisabled);
        Spin(DimDelay * 4);
        AssertAwake(0.6);
        Backup(YES, YES, YES);
        Spin(DimDelay * 3);
        assert(Dimmed());

        // The brightness restored is the one the user had when the screen dimmed.
        GSKeepAwakeUserActivity();
        brightness = 0.25;
        Spin(DimDelay * 3);
        assert(Dimmed());

        // The backup finishing wakes, releases the idle timer and never dims again.
        Backup(YES, YES, NO);
        AssertAwake(0.25);
        assert(!idleTimerDisabled);
        Spin(DimDelay * 4);
        AssertAwake(0.25);

        // Moving to the background wakes and releases.
        Backup(YES, YES, YES);
        Spin(DimDelay * 3);
        assert(Dimmed());
        Backup(NO, NO, YES);
        AssertAwake(0.25);
        assert(!idleTimerDisabled);

        // Turning dimming off wakes at once; turning it back on dims again.
        Backup(YES, YES, YES);
        Spin(DimDelay * 3);
        assert(Dimmed());
        GSSetBackupDimming(NO);
        AssertAwake(0.25);
        assert(idleTimerDisabled);
        Spin(DimDelay * 4);
        AssertAwake(0.25);
        GSSetBackupDimming(YES);
        Spin(DimDelay * 3);
        assert(Dimmed());
        GSKeepAwakeUserActivity();

        // Without a window for the overlay, the brightness is never lowered.
        windowAvailable = NO;
        Spin(DimDelay * 4);
        AssertAwake(0.25);
        windowAvailable = YES;
        Backup(YES, YES, NO);
        assert(!idleTimerDisabled);

        // Library checks hold the screen on too: the backup ending does not release it
        // under a check, and a check ending does not release it under a backup.
        GSKeepAwakeHold(YES);
        assert(idleTimerDisabled);
        Backup(YES, YES, YES);
        Backup(YES, YES, NO);
        assert(idleTimerDisabled);
        Backup(YES, YES, YES);
        GSKeepAwakeHold(NO);
        assert(idleTimerDisabled);
        Backup(YES, YES, NO);
        assert(!idleTimerDisabled);
        GSKeepAwakeHold(YES);
        GSKeepAwakeHold(YES);
        GSKeepAwakeHold(NO);
        assert(idleTimerDisabled);
        GSKeepAwakeHold(NO);
        GSKeepAwakeHold(NO); // An extra release does not go below zero.
        assert(!idleTimerDisabled);
        GSKeepAwakeHold(YES);
        assert(idleTimerDisabled);
        GSKeepAwakeHold(NO);
        assert(!idleTimerDisabled);
        // A host that had the idle timer off keeps it off after a check.
        idleTimerDisabled = YES;
        GSKeepAwakeHold(YES);
        GSKeepAwakeHold(NO);
        assert(idleTimerDisabled);
        idleTimerDisabled = NO;
        [NSUserDefaults.standardUserDefaults removeObjectForKey:@"GSBackupDimmingEnabled"];
        NSLog(@"PASS keep-awake only while uploads run in the foreground, host idle-timer "
              @"ownership, opt-in dimming after inactivity, touch, resign, background, "
              @"completion and opt-out wake with exact brightness restoration, no dim "
              @"without an overlay window, shared holds for Library checks");
    }
    return 0;
}
