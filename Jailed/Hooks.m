#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import "../UI/GSPanel.h"
#import "../UI/GSAccountMenu.h"
#import "../UI/GSLibraryTools.h"
#import "../Native/GSPromoFilter.h"
#import "../Native/GSNativeRouting.h"
#import "../Native/GSPhotosIntegration.h"
#import "../Native/GSAccountConnection.h"
#import "../Native/GSUploadMonitor.h"
#import "SideloadKeychain.h"
#import "SideloadIdentity.h"

// Independent Objective-C hooks; the deb also ships Substrate for injector compatibility.
// An initializer consumes the receiver and returns +1 (issue #77).
static id
    __attribute__((ns_returns_retained)) (*GSOriginalActivityInit)(__attribute__((ns_consumed)) id,
                                                                   SEL, NSArray *, NSArray *);
static id __attribute__((ns_returns_retained))
GSActivityInit(__attribute__((ns_consumed)) id object, SEL selector, NSArray *items,
               NSArray *activities) {
    NSMutableArray *all = activities ? [activities mutableCopy] : [NSMutableArray array];
    GSUploadActivity *upload = [GSUploadActivity new];
    if ([upload canPerformWithActivityItems:items])
        [all addObject:upload];
    GSDetailsActivity *details = [GSDetailsActivity new];
    if ([details canPerformWithActivityItems:items])
        [all addObject:details];
    return GSOriginalActivityInit(object, selector, items, all);
}
__attribute__((constructor)) static void GSLoadJailed(void) {
    @autoreleasepool {
        GSInstallSideloadIdentity();
        GSInstallSideloadKeychain(); // SSO reads its Keychain mode during initialization.
        // LC's guest bundle is resolved lazily on the main queue, after guest setup.
        dispatch_async(dispatch_get_main_queue(), ^{
            NSString *executable =
                [NSBundle.mainBundle objectForInfoDictionaryKey:@"CFBundleExecutable"];
            if (![executable isEqualToString:@"GooglePhotos"])
                return;
            GSInstallPromoFilter(); // Before the first promo is chosen; off by default.
            // Recheck after host frameworks / the LiveContainer guest have initialized.
            GSInstallSideloadIdentity();
            GSInstallSideloadKeychain();
            GSStartAccountConnection();
            [NSNotificationCenter.defaultCenter
                addObserverForName:UIApplicationDidBecomeActiveNotification
                            object:nil
                             queue:NSOperationQueue.mainQueue
                        usingBlock:^(NSNotification *note) {
                            GSResumeAccountConnection();
                        }];
            GSInstallAccountMenu();
            GSStartBackupIntegration();
            Method activity = class_getInstanceMethod(UIActivityViewController.class,
                                                      @selector(initWithActivityItems:
                                                                applicationActivities:));
            if (activity)
                GSOriginalActivityInit =
                    (void *)method_setImplementation(activity, (IMP)GSActivityInit);
        });
    }
}
