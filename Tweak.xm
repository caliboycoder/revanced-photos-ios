#import "UI/GSAccountMenu.h"
#import <UIKit/UIKit.h>
#import "UI/GSPanel.h"
#import "UI/GSLibraryTools.h"
#import "Native/GSPromoFilter.h"
#import "Native/GSNativeAccount.h"
#import "Native/GSNativeRelay.h"
#import "Native/GSAccountConnection.h"
#import "Native/GSUploadMonitor.h"

%hook UIWindow
- (void)becomeKeyWindow {
    %orig;
    GSInstallButton(self);
}
%end

%hook UIActivityViewController
- (instancetype)initWithActivityItems:(NSArray *)items applicationActivities:(NSArray *)activities {
    NSMutableArray *all = activities ? [activities mutableCopy] : [NSMutableArray array];
    GSUploadActivity *upload = [GSUploadActivity new];
    if ([upload canPerformWithActivityItems:items])
        [all addObject:upload];
    GSDetailsActivity *details = [GSDetailsActivity new];
    if ([details canPerformWithActivityItems:items])
        [all addObject:details];
    return %orig(items, all);
}
%end

%ctor {
    %init;
    dispatch_async(dispatch_get_main_queue(), ^{
        GSInstallNativeAccount();
        GSInstallAccountMenu();
        if (![[NSBundle.mainBundle objectForInfoDictionaryKey:@"CFBundleExecutable"]
                isEqual:@"GooglePhotos"])
            return;
        GSInstallPromoFilter(); // Before the first promo is chosen; off by default.
        GSStartAccountConnection();
        GSStartBackupIntegration();
        [NSTimer scheduledTimerWithTimeInterval:60 repeats:YES block:^(NSTimer *timer) {
            GSRefreshDaemonAccount();
        }];
        [NSNotificationCenter.defaultCenter
            addObserverForName:UIApplicationDidBecomeActiveNotification
                        object:nil
                         queue:NSOperationQueue.mainQueue
                    usingBlock:^(NSNotification *note) {
                        GSResumeAccountConnection();
                    }];
    });
}
