#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import "GSKeepAwake.h"
#import "GSUploadMonitor.h"
#import "GSNativeRouting.h"
#import "GSPhotosIntegration.h"
#import "../Media/GSBatchImport.h"
#import "../Shared/GSLocalization.h"

@interface GSDimOverlay : UIView
@property (nonatomic, strong) UILabel *label;
@end
@implementation GSDimOverlay
- (instancetype)initWithFrame:(CGRect)frame {
    if (!(self = [super initWithFrame:frame]))
        return nil;
    self.backgroundColor = UIColor.blackColor;
    self.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    self.label = [UILabel new];
    self.label.textColor = [UIColor colorWithWhite:1 alpha:0.3];
    self.label.font = [UIFont preferredFontForTextStyle:UIFontTextStyleFootnote];
    self.label.textAlignment = NSTextAlignmentCenter;
    self.label.numberOfLines = 0;
    self.label.translatesAutoresizingMaskIntoConstraints = NO;
    [self addSubview:self.label];
    [NSLayoutConstraint activateConstraints:@[
        [self.label.centerXAnchor constraintEqualToAnchor:self.centerXAnchor],
        [self.label.bottomAnchor constraintEqualToAnchor:self.safeAreaLayoutGuide.bottomAnchor
                                                constant:-40],
        [self.label.leadingAnchor constraintGreaterThanOrEqualToAnchor:self.leadingAnchor
                                                              constant:20],
        [self.label.trailingAnchor constraintLessThanOrEqualToAnchor:self.trailingAnchor
                                                            constant:-20]
    ]];
    return self;
}
@end

static GSDimOverlay *GSOverlay;
static __weak UIScreen *GSDimmedScreen;

static UIWindow *GSActiveWindow(void) {
    UIWindow *fallback = nil;
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if (scene.activationState != UISceneActivationStateForegroundActive ||
            ![scene isKindOfClass:UIWindowScene.class])
            continue;
        for (UIWindow *window in ((UIWindowScene *)scene).windows) {
            if (window.isKeyWindow)
                return window;
            fallback = fallback ?: window;
        }
    }
    return fallback;
}
static BOOL GSHostActive(void) {
    NSSet<UIScene *> *scenes = UIApplication.sharedApplication.connectedScenes;
    if (!scenes.count)
        return UIApplication.sharedApplication.applicationState == UIApplicationStateActive;
    for (UIScene *scene in scenes)
        if (scene.activationState == UISceneActivationStateForegroundActive)
            return YES;
    return NO;
}

BOOL GSHostIdleTimerDisabled(void) {
    return UIApplication.sharedApplication.idleTimerDisabled;
}
void GSSetHostIdleTimerDisabled(BOOL disabled) {
    UIApplication.sharedApplication.idleTimerDisabled = disabled;
}
double GSHostBrightness(void) {
    return GSDimmedScreen.brightness;
}
void GSSetHostBrightness(double brightness) {
    GSDimmedScreen.brightness = brightness;
}
BOOL GSShowDimOverlay(void) {
    UIWindow *window = GSActiveWindow();
    if (!window.windowScene.screen)
        return NO;
    GSDimmedScreen = window.windowScene.screen;
    if (!GSOverlay)
        GSOverlay = [[GSDimOverlay alloc] initWithFrame:window.bounds];
    GSOverlay.label.text = GSL(@"Backing up · Tap anywhere to wake");
    GSOverlay.frame = window.bounds;
    [window addSubview:GSOverlay];
    GSOverlay.alpha = 0;
    [UIView animateWithDuration:0.5
                          delay:0
                        options:UIViewAnimationOptionBeginFromCurrentState
                     animations:^{
                         GSOverlay.alpha = 1;
                     }
                     completion:nil];
    return YES;
}
void GSHideDimOverlay(BOOL animated) {
    if (!GSOverlay.superview)
        return;
    if (!animated) {
        GSOverlay.alpha = 0;
        [GSOverlay removeFromSuperview];
        return;
    }
    [UIView animateWithDuration:0.25
        delay:0
        options:UIViewAnimationOptionBeginFromCurrentState
        animations:^{
            GSOverlay.alpha = 0;
        }
        completion:^(BOOL finished) {
            if (GSOverlay.alpha == 0)
                [GSOverlay removeFromSuperview];
        }];
}

static void GSUpdateKeepAwake(BOOL leaving) {
    BOOL running = GSUploadQueueActive() || [GSBatchImportSnapshot()[@"active"] boolValue];
    GSKeepAwakeUpdate(GSUploadHostForeground(), !leaving && GSHostActive(), running);
}
static void (*GSOriginalSendEvent)(UIApplication *, SEL, UIEvent *);
static void GSSendEvent(UIApplication *application, SEL selector, UIEvent *event) {
    GSOriginalSendEvent(application, selector, event);
    // After dispatch, so the touch that wakes the screen lands on the opaque overlay.
    if (event.type == UIEventTypeTouches)
        GSKeepAwakeUserActivity();
}

static void GSSampleHost(BOOL leaving) {
    BOOL foreground =
        UIApplication.sharedApplication.applicationState != UIApplicationStateBackground;
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes)
        if (scene.activationState == UISceneActivationStateForegroundActive ||
            scene.activationState == UISceneActivationStateForegroundInactive) {
            foreground = YES;
            break;
        }
    GSSetUploadHostForeground(foreground);
    GSUpdateKeepAwake(leaving);
}
void GSStartBackupIntegration(void) {
    if (!GSIsGooglePhotos())
        return;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        GSInstallNativeRouting();
        GSInstallPhotosIntegration();
        Method sendEvent = class_getInstanceMethod(UIApplication.class, @selector(sendEvent:));
        GSOriginalSendEvent = (void *)method_setImplementation(sendEvent, (IMP)GSSendEvent);
        NSArray *leaving = @[
            UIApplicationWillResignActiveNotification, UIApplicationDidEnterBackgroundNotification,
            UISceneWillDeactivateNotification, UISceneDidEnterBackgroundNotification
        ];
        for (NSString *name in [leaving arrayByAddingObjectsFromArray:@[
                 UIApplicationDidBecomeActiveNotification,
                 UIApplicationWillEnterForegroundNotification, UISceneDidActivateNotification,
                 UISceneWillEnterForegroundNotification
             ]])
            [NSNotificationCenter.defaultCenter
                addObserverForName:name
                            object:nil
                             queue:NSOperationQueue.mainQueue
                        usingBlock:^(NSNotification *note) {
                            GSSampleHost([leaving containsObject:name]);
                        }];
        [NSNotificationCenter.defaultCenter addObserverForName:GSUploadMonitorDidUpdateNotification
                                                        object:nil
                                                         queue:NSOperationQueue.mainQueue
                                                    usingBlock:^(NSNotification *note) {
                                                        GSUpdateKeepAwake(NO);
                                                    }];
        GSSampleHost(NO);
    });
}
