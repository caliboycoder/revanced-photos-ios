#import "GSKeepAwake.h"

#ifndef GS_DIM_DELAY
#define GS_DIM_DELAY 30.0
#endif

static NSString *const GSDimmingPreference = @"GSBackupDimmingEnabled";
static BOOL GSForeground, GSActive, GSBackupRunning;
static BOOL GSHoldsIdleTimer, GSDimmed;
static NSInteger GSHolders;
static double GSRestoreBrightness;
static NSTimer *GSDimTimer;

BOOL GSBackupDimmingEnabled(void) {
    return [NSUserDefaults.standardUserDefaults boolForKey:GSDimmingPreference];
}
static BOOL GSShouldKeepAwake(void) {
    return GSForeground && GSBackupRunning;
}
static BOOL GSMayDim(void) {
    return GSShouldKeepAwake() && GSActive && GSBackupDimmingEnabled();
}
static void GSWake(BOOL animated) {
    [GSDimTimer invalidate];
    GSDimTimer = nil;
    if (!GSDimmed)
        return;
    GSDimmed = NO;
    GSSetHostBrightness(GSRestoreBrightness);
    GSHideDimOverlay(animated);
}
static void GSDim(void) {
    GSDimTimer = nil;
    if (GSDimmed || !GSMayDim() || !GSShowDimOverlay())
        return;
    GSRestoreBrightness = GSHostBrightness();
    GSDimmed = YES;
    GSSetHostBrightness(0);
}
static void GSScheduleDim(void) {
    if (GSDimmed || !GSMayDim()) {
        [GSDimTimer invalidate];
        GSDimTimer = nil;
        return;
    }
    NSDate *fire = [NSDate dateWithTimeIntervalSinceNow:GS_DIM_DELAY];
    if (GSDimTimer) {
        GSDimTimer.fireDate = fire;
        return;
    }
    GSDimTimer = [NSTimer scheduledTimerWithTimeInterval:GS_DIM_DELAY
                                                 repeats:NO
                                                   block:^(NSTimer *timer) {
                                                       GSDim();
                                                   }];
}
static void GSApplyIdleTimer(void) {
    if (GSShouldKeepAwake() || GSHolders > 0) {
        // Only a value this module changed is handed back to the host later.
        if (!GSHostIdleTimerDisabled()) {
            GSSetHostIdleTimerDisabled(YES);
            GSHoldsIdleTimer = YES;
        }
    } else if (GSHoldsIdleTimer) {
        GSHoldsIdleTimer = NO;
        GSSetHostIdleTimerDisabled(NO);
    }
}
void GSKeepAwakeHold(BOOL hold) {
    NSCAssert(NSThread.isMainThread, @"Keep-awake must run on main");
    GSHolders = MAX(0, GSHolders + (hold ? 1 : -1));
    GSApplyIdleTimer();
}
void GSKeepAwakeUpdate(BOOL foreground, BOOL active, BOOL backupRunning) {
    NSCAssert(NSThread.isMainThread, @"Keep-awake must run on main");
    GSForeground = foreground;
    GSActive = active;
    GSBackupRunning = backupRunning;
    GSApplyIdleTimer();
    if (!GSMayDim())
        GSWake(NO);
    else if (!GSDimmed && !GSDimTimer)
        GSScheduleDim();
}
void GSKeepAwakeUserActivity(void) {
    NSCAssert(NSThread.isMainThread, @"Keep-awake must run on main");
    if (GSDimmed)
        GSWake(YES);
    GSScheduleDim();
}
void GSSetBackupDimming(BOOL enabled) {
    NSCAssert(NSThread.isMainThread, @"Keep-awake must run on main");
    [NSUserDefaults.standardUserDefaults setBool:enabled forKey:GSDimmingPreference];
    if (enabled)
        GSScheduleDim();
    else
        GSWake(YES);
}
