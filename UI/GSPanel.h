#pragma once
#import <UIKit/UIKit.h>
#import <Photos/Photos.h>
@interface GSPanel : UITableViewController
@property (nonatomic) BOOL settingsMode;
- (void)importAssets:(NSArray<PHAsset *> *)assets;
- (void)importURLs:(NSArray<NSURL *> *)urls;
@end
FOUNDATION_EXPORT void GSPresentSettings(UIViewController *host);
FOUNDATION_EXPORT void GSPresent(UIViewController *host);
FOUNDATION_EXPORT void GSInstallButton(UIWindow *window);
@interface GSUploadActivity : UIActivity
@end

FOUNDATION_EXPORT UIBarButtonItem *GSPanelDoneButton(UIViewController *controller);
// Done for pages pushed above the panel (album pickers): closes the whole panel.
FOUNDATION_EXPORT UIBarButtonItem *GSPanelDoneButton(UIViewController *controller);
