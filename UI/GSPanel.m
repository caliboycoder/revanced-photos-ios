#import "../Shared/GSLocalization.h"
#import "GSPanel.h"
#import "GSPhotosGlass.h"
#import "GSDeveloperLinks.h"
#import "../Media/GSExporter.h"
#import "../Media/GSBatchImport.h"
#import "../Media/GSBatchPlan.h"
#import "../Media/GSFileItems.h"
#import "GSNetworkImport.h"
#import "GSAlbumPicker.h"
#import "GSAlbumManagement.h"
#import "GSAlbumStatus.h"
#import "GSCloudAlbumPicker.h"
#import "../Native/GSNativeAccount.h"
#import "../Native/GSAccountConnection.h"
#if !GS_JAILED
#import "../Native/GSNativeRelay.h"
#else
#import "../Jailed/SideloadIdentity.h"
#endif
#import "../Native/GSNativeRouting.h"
#import "../Native/GSUploadDiagnostics.h"
#import "../Native/GSUnlimitedStorage.h"
#import "../Native/GSBackupRequests.h"
#import "../Native/GSPhotosIntegration.h"
#import "../Native/GSUploadMonitor.h"
#import "../Native/GSKeepAwake.h"
#import "../Native/GSPromoFilter.h"
#import "GSLibraryTools.h"
#import "../Media/GSQueueEstimate.h"
#if GS_JAILED
#import "../Native/GSUpdater.h"
#endif
#import "../Shared/IPCProtocol.h"
#import <PhotosUI/PhotosUI.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#import <objc/runtime.h>
#define GS_BACKUP_TITLE GSL(@"Route manual and automatic backups through Pixel")
#define GS_ACCOUNT_HELP GSL(@"Connect or refresh your account.")
#if GS_JAILED
#define GS_BACKUP_HELP                                                                             \
    GSL(@"Enable Google Photos backup for automatic uploads. Pixel controls the quality. Keep "    \
        @"the app in the foreground.")
#define GS_QUEUED_HELP GSL(@"Keep the app open while uploading. Pending uploads resume next time.")
#define GS_AUTH_HELP                                                                               \
    GSL(@"Paste an EmbeddedSetup oauth_token or complete gotohp credential. Stored privately in "  \
        @"this app, sent to Google, and hidden after saving.")
#else
#define GS_BACKUP_HELP                                                                             \
    GSL(@"Enable Google Photos backup for automatic uploads. Pixel controls the quality. Keep "    \
        @"the app open until the originals are queued; the daemon then uploads while "             \
        @"authorization is available.")
#define GS_QUEUED_HELP                                                                             \
    GSL(@"Queued uploads continue while authorization is available. Reopen Google Photos to "      \
        @"refresh authorization when needed.")
#define GS_AUTH_HELP                                                                               \
    GSL(@"Paste an EmbeddedSetup oauth_token or complete gotohp credential. Sent only to gotohpd " \
        @"and Google, and hidden after saving.")
#endif
@interface GSPanel () <UIDocumentPickerDelegate>
@property (nonatomic, strong) NSArray *jobs;
@property (nonatomic, strong) NSDictionary *accounts;
// Google Photos album destination of the selected account (Uploads page only).
@property (nonatomic, strong) NSDictionary *albumSnapshot;
@property (nonatomic, strong) NSMutableDictionary *options;
@property (nonatomic, strong) NSTimer *timer;
@property (nonatomic) BOOL busy;
@property (nonatomic) BOOL refreshing;
@property (nonatomic) NSUInteger stateGeneration;
@property (nonatomic) BOOL nativeAuthorizationFailed;
@property (nonatomic, strong) NSArray *sharedItems;
@property (nonatomic, copy) void (^activityCompletion)(void);
@property (nonatomic, copy) NSString *statusText;
@property (nonatomic, copy) NSString *statusLanguage;
// Queue summary from "queue_stats": total jobs, items/bytes left, problems, speed.
@property (nonatomic, strong) NSDictionary *stats;
// Security-scoped folders picked in Files; released when their import finishes.
@property (nonatomic, strong) NSArray<NSURL *> *scopedURLs;
@property (nonatomic) BOOL checkingUpdate;
@property (nonatomic, copy) NSString *tableLanguage;
@property (nonatomic, strong) NSIndexPath *sheetSourcePath;
// Uploads page: resumes an upload iOS stopped in the background once the app is back.
@property (nonatomic, strong) id activeObserver;
@end
static NSString *GSDurationText(NSTimeInterval seconds) {
    NSDateComponentsFormatter *formatter = [NSDateComponentsFormatter new];
    formatter.unitsStyle = NSDateComponentsFormatterUnitsStyleAbbreviated;
    formatter.allowedUnits = seconds >= 3600 ? NSCalendarUnitHour | NSCalendarUnitMinute
                             : seconds >= 60 ? NSCalendarUnitMinute | NSCalendarUnitSecond
                                             : NSCalendarUnitSecond;
    return [formatter stringFromTimeInterval:MAX(seconds, 1)] ?: @"";
}
static const NSUInteger GSHistoryShown = 100;
@implementation GSPanel
- (void)viewDidLoad {
    [super viewDidLoad];
    GSInstallPhotosGlass();
    GSInstallNativeRouting();
    GSInstallUploadDiagnostics();
    GSInstallUnlimitedStorage();
    self.title = self.settingsMode ? GSL(@"Pixel settings") : @"Pixel";
    self.jobs = @[];
    self.statusText = GSL(@"Checking the connection…");
    self.statusLanguage = GSLanguage();
    self.navigationItem.leftBarButtonItem =
        [[UIBarButtonItem alloc] initWithTitle:GSL(@"Done")
                                         style:UIBarButtonItemStylePlain
                                        target:self
                                        action:@selector(close)];
    self.navigationItem.rightBarButtonItem =
        [[UIBarButtonItem alloc] initWithTitle:self.settingsMode ? GSL(@"Reconnect") : GSL(@"Add")
                                         style:UIBarButtonItemStylePlain
                                        target:self
                                        action:@selector(primary)];
#if GS_JAILED
    self.navigationItem.prompt = nil;
#endif
    if (self.settingsMode && GSIsGooglePhotos()) {
        UIBarButtonItem *upload =
            [[UIBarButtonItem alloc] initWithTitle:GSL(@"Uploads")
                                             style:UIBarButtonItemStylePlain
                                            target:self
                                            action:@selector(openUploadPanel)];
        self.navigationItem.rightBarButtonItems =
            @[ self.navigationItem.rightBarButtonItem, upload ];
    }
    if (!self.settingsMode && GSIsGooglePhotos()) {
        UIBarButtonItem *settings =
            [[UIBarButtonItem alloc] initWithTitle:GSL(@"Settings")
                                             style:UIBarButtonItemStylePlain
                                            target:self
                                            action:@selector(openEmbeddedSettings)];
        self.navigationItem.rightBarButtonItems =
            @[ self.navigationItem.rightBarButtonItem, settings ];
    }
    self.tableView.rowHeight = UITableViewAutomaticDimension;
    self.tableView.estimatedRowHeight = 72;
    self.tableView.backgroundColor = UIColor.systemGroupedBackgroundColor;
    self.tableView.tintColor = [UIColor colorWithRed:0.10 green:0.45 blue:0.91 alpha:1];
    self.navigationController.navigationBar.tintColor = self.tableView.tintColor;
    if (!self.settingsMode) {
        __weak GSPanel *weak = self;
        self.activeObserver = [NSNotificationCenter.defaultCenter
            addObserverForName:UIApplicationDidBecomeActiveNotification
                        object:nil
                         queue:NSOperationQueue.mainQueue
                    usingBlock:^(NSNotification *note) {
                        [weak resumeAfterBackground];
                    }];
    }
    [self refresh];
}
- (void)dealloc {
    if (_activeObserver)
        [NSNotificationCenter.defaultCenter removeObserver:_activeObserver];
}
- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [self updateNavigationLabels];
    [self reloadTablePreservingPosition];
}
- (void)updateNavigationLabels {
    self.navigationItem.leftBarButtonItem.title = GSL(@"Done");
    self.navigationItem.rightBarButtonItem.title =
        self.settingsMode ? GSL(@"Reconnect") : GSL(@"Add");
    if (self.navigationItem.rightBarButtonItems.count > 1)
        self.navigationItem.rightBarButtonItems[1].title =
            self.settingsMode ? GSL(@"Uploads") : GSL(@"Settings");
}
#pragma mark - Google Photos album destination
- (void)saveAlbumDestination:(NSDictionary *)settings account:(NSString *)account {
    if (self.busy || ![self.accounts[@"selected"] isEqual:account])
        return;
    [self request:@{@"op" : @"album_configure", @"account" : account, @"album" : settings}];
}
- (void)chooseAlbumDestination {
    NSString *account = self.accounts[@"selected"];
    if (!account.length) {
        [self message:GS_ACCOUNT_HELP];
        return;
    }
    if (!self.albumSnapshot) {
        [self message:GSL(@"Album status is unavailable. Try again shortly.")];
        return;
    }
    NSDictionary *settings = self.albumSnapshot[@"settings"] ?: @{};
    UIAlertController *sheet = [UIAlertController
        alertControllerWithTitle:GSL(@"Album destination")
                         message:
                             GSL(@"New destinations apply to newly queued media. Disabling album "
                                 @"assignment pauses pending album tasks; uploads continue.")
                  preferredStyle:UIAlertControllerStyleActionSheet];
    __weak GSPanel *weakSelf = self;
    [sheet addAction:[UIAlertAction
                         actionWithTitle:GSL(@"Do not add to an album")
                                   style:UIAlertActionStyleDefault
                                 handler:^(UIAlertAction *action) {
                                     NSMutableDictionary *disabled = [settings mutableCopy];
                                     disabled[@"enabled"] = @NO;
                                     [weakSelf saveAlbumDestination:disabled account:account];
                                 }]];
    [sheet addAction:[UIAlertAction
                         actionWithTitle:GSL(@"Existing Album")
                                   style:UIAlertActionStyleDefault
                                 handler:^(UIAlertAction *action) {
                                     GSPanel *panel = weakSelf;
                                     if (!panel)
                                         return;
                                     NSString *selectedKey = settings[@"albumKey"];
                                     if (!selectedKey.length)
                                         selectedKey =
                                             panel.albumSnapshot[@"resolvedAlbumKey"] ?: @"";
                                     GSCloudAlbumPicker *picker = [[GSCloudAlbumPicker alloc]
                                         initWithAccount:account
                                              selectedID:selectedKey
                                               selection:^(NSString *key, NSString *name) {
                                                   [weakSelf saveAlbumDestination:@{
                                                       @"enabled" : @YES,
                                                       @"mode" : @"existing",
                                                       @"albumKey" : key,
                                                       @"name" : name ?: @""
                                                   }
                                                                          account:account];
                                               }];
                                     [panel.navigationController pushViewController:picker
                                                                           animated:YES];
                                 }]];
    [sheet addAction:[UIAlertAction actionWithTitle:GSL(@"Create New Album")
                                              style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction *action) {
                                                [weakSelf createAlbumDestinationForAccount:account];
                                            }]];
    [sheet addAction:[UIAlertAction actionWithTitle:GSL(@"Cancel")
                                              style:UIAlertActionStyleCancel
                                            handler:nil]];
    [self sheet:sheet];
}
- (void)createAlbumDestinationForAccount:(NSString *)account {
    UIAlertController *alert =
        [UIAlertController alertControllerWithTitle:GSL(@"Create New Album")
                                            message:GSL(@"Will be created after uploads finish.")
                                     preferredStyle:UIAlertControllerStyleAlert];
    [alert addTextFieldWithConfigurationHandler:^(UITextField *field) {
        field.placeholder = GSL(@"New album name");
    }];
    [alert addAction:[UIAlertAction actionWithTitle:GSL(@"Cancel")
                                              style:UIAlertActionStyleCancel
                                            handler:nil]];
    __weak GSPanel *weakSelf = self;
    __weak UIAlertController *weakAlert = alert;
    [alert
        addAction:
            [UIAlertAction
                actionWithTitle:GSL(@"Save")
                          style:UIAlertActionStyleDefault
                        handler:^(UIAlertAction *save) {
                            NSString *name =
                                [weakAlert.textFields.firstObject.text
                                    stringByTrimmingCharactersInSet:
                                        NSCharacterSet.whitespaceAndNewlineCharacterSet]
                                    ?: @"";
                            NSMutableCharacterSet *invalid =
                                [NSMutableCharacterSet characterSetWithCharactersInString:@"\n\r"];
                            [invalid addCharactersInRange:NSMakeRange(0, 1)];
                            if (!name.length ||
                                [name lengthOfBytesUsingEncoding:NSUTF8StringEncoding] > 200 ||
                                [name rangeOfCharacterFromSet:invalid].location != NSNotFound) {
                                [weakSelf
                                    message:GSL(@"Enter a short album name without line breaks.")];
                                return;
                            }
                            [weakSelf saveAlbumDestination:@{
                                @"enabled" : @YES,
                                @"mode" : @"create",
                                @"name" : name
                            }
                                                   account:account];
                        }]];
    [self presentViewController:alert animated:YES completion:nil];
}
- (void)chooseLanguage {
    UIAlertController *sheet =
        [UIAlertController alertControllerWithTitle:GSL(@"Language")
                                            message:nil
                                     preferredStyle:UIAlertControllerStyleActionSheet];
    NSArray *codes = @[ @"system", @"ja", @"zh-hans", @"vi", @"en" ], *names = @[
        GSL(@"System default"), GSL(@"Japanese"), GSL(@"Simplified Chinese"), GSL(@"Vietnamese"),
        @"English"
    ];
    for (NSUInteger i = 0; i < codes.count; i++) {
        NSString *code = codes[i];
        NSString *title = [code isEqual:GSLanguageOverride()]
                              ? [@"✓ " stringByAppendingString:names[i]]
                              : names[i];
        [sheet addAction:[UIAlertAction actionWithTitle:title
                                                  style:UIAlertActionStyleDefault
                                                handler:^(UIAlertAction *action) {
                                                    GSSetLanguage(code);
                                                    [self updateNavigationLabels];
                                                    [self reloadTablePreservingPosition];
                                                    [self refresh];
                                                }]];
    }
    [sheet addAction:[UIAlertAction actionWithTitle:GSL(@"Cancel")
                                              style:UIAlertActionStyleCancel
                                            handler:nil]];
    [self sheet:sheet];
}
- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];
#if GS_JAILED
    if (self.settingsMode) {
        __weak GSPanel *weakPanel = self;
        GSUpdaterCheckIfDue(^{
            [weakPanel reloadTablePreservingPosition];
        });
    }
#endif
    __weak GSPanel *weak = self;
    self.timer = [NSTimer scheduledTimerWithTimeInterval:2
                                                 repeats:YES
                                                   block:^(NSTimer *t) {
                                                       [weak refresh];
                                                   }];
}
- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    [self.timer invalidate];
    self.timer = nil;
}
- (void)openUploadPanel {
    if (self.busy)
        return;
    GSPanel *panel = [[GSPanel alloc] initWithStyle:UITableViewStyleInsetGrouped];
    [self.navigationController pushViewController:panel animated:YES];
}
- (void)openEmbeddedSettings {
    if (self.busy)
        return;
    GSPanel *settings = [[GSPanel alloc] initWithStyle:UITableViewStyleInsetGrouped];
    settings.settingsMode = YES;
    [self.navigationController pushViewController:settings animated:YES];
}
- (void)close {
    // Closing the screen does not cancel queued work or wait for authentication.
    if (self.navigationController.viewControllers.count > 1) {
        [self.navigationController popViewControllerAnimated:YES];
        return;
    }
    if (self.activityCompletion)
        self.activityCompletion();
    else
        [self dismissViewControllerAnimated:YES completion:nil];
}
// Closes the whole flow from any pushed page (GSPanelDoneButton).
- (void)closeAll {
    if (self.activityCompletion)
        self.activityCompletion();
    else
        [self dismissViewControllerAnimated:YES completion:nil];
}
- (BOOL)isInteractingWithTable {
    return self.tableView.tracking || self.tableView.dragging || self.tableView.decelerating;
}
- (void)reloadTablePreservingPosition {
    UITableView *table = self.tableView;
    NSIndexPath *anchor = table.indexPathsForVisibleRows.firstObject;
    CGFloat delta =
        anchor ? table.contentOffset.y - [table rectForRowAtIndexPath:anchor].origin.y : 0;
    CGPoint offset = table.contentOffset;
    NSInteger queue = self.queueSection;
    // A group other than the history can change its row count (Album status appears
    // once a destination is set). Reconfiguring rows then throws "Invalid update", so
    // reload everything when that happens.
    BOOL rowsChanged = table.numberOfSections != [self numberOfSectionsInTableView:table];
    for (NSInteger section = 0; !rowsChanged && section < table.numberOfSections; section++)
        if (section != queue && [table numberOfRowsInSection:section] !=
                                    [self tableView:table numberOfRowsInSection:section])
            rowsChanged = YES;
    if (![self.tableLanguage isEqual:GSLanguage()] || rowsChanged) {
        [table reloadData];
        self.tableLanguage = GSLanguage();
    } else {
        // Reconfigure existing cells so an in-flight UISwitch animation survives status polls.
        if ([table numberOfRowsInSection:queue] != [self tableView:table
                                                       numberOfRowsInSection:queue])
            [UIView performWithoutAnimation:^{
                [table reloadSections:[NSIndexSet indexSetWithIndex:queue]
                     withRowAnimation:UITableViewRowAnimationNone];
            }];
        NSMutableArray *paths = [NSMutableArray array];
        for (NSInteger section = 0; section < table.numberOfSections; section++)
            for (NSInteger row = 0; row < [table numberOfRowsInSection:section]; row++)
                [paths addObject:[NSIndexPath indexPathForRow:row inSection:section]];
        [table reconfigureRowsAtIndexPaths:paths];
        [table headerViewForSection:queue].textLabel.text = [self tableView:table
                                                    titleForHeaderInSection:queue];
    }
    [table layoutIfNeeded];
    if (anchor && anchor.section < [table numberOfSections] &&
        anchor.row < [table numberOfRowsInSection:anchor.section])
        offset.y = [table rectForRowAtIndexPath:anchor].origin.y + delta;
    CGFloat minimum = -table.adjustedContentInset.top;
    CGFloat maximum = MAX(minimum, table.contentSize.height - table.bounds.size.height +
                                       table.adjustedContentInset.bottom);
    [table setContentOffset:CGPointMake(offset.x, MIN(MAX(offset.y, minimum), maximum))
                   animated:NO];
}
- (void)message:(NSString *)message {
    BOOL changed =
        ![self.statusText isEqual:message] || ![self.statusLanguage isEqual:GSLanguage()];
    self.statusText = message;
    self.statusLanguage = GSLanguage();
    if (changed && !self.presentedViewController)
        [self reloadTablePreservingPosition];
}
- (void)refresh {
    // Presented sheets keep their popover anchor; reloading the table under them can drop the source view (issue #50).
    if (self.busy || self.refreshing || self.nativeAuthorizationFailed ||
        [self isInteractingWithTable] || self.presentedViewController)
        return;
    self.refreshing = YES;
    NSUInteger generation = self.stateGeneration;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        NSError *error = nil;
        NSDictionary *accounts = GSRequest(@{@"op" : @"accounts"}, &error);
        NSDictionary *options = accounts ? GSRequest(@{@"op" : @"options"}, &error) : nil;
        NSMutableArray *jobs = [NSMutableArray array];
        NSInteger cursor = 0;
        NSDictionary *page = nil;
        // The history shown is the newest 100 jobs; counts and the time estimate come
        // from one summary. Fetching thousands of jobs every two seconds held the queue
        // up and slowed uploads down on large libraries.
        NSDictionary *stats = options ? GSRequest(@{@"op" : @"queue_stats"}, nil) : nil;
        if (options)
            do {
                page = GSRequest(@{@"op" : @"recent", @"cursor" : @(cursor)}, &error);
                if (!page)
                    break;
                NSArray *pageJobs = page[@"jobs"];
                if ([pageJobs isKindOfClass:NSArray.class])
                    [jobs addObjectsFromArray:pageJobs];
                // A missing or non-advancing cursor ends the loop (issue #77).
                id next = page[@"next"];
                NSInteger following =
                    [next isKindOfClass:NSNumber.class] ? [next integerValue] : -1;
                cursor = following > cursor && jobs.count < GSHistoryShown ? following : -1;
            } while (cursor >= 0);
        // Album status is optional: a failed album query must not hide upload status.
        NSString *albumAccount = accounts[@"selected"];
        NSDictionary *album =
            !self.settingsMode && options && [albumAccount length]
                ? GSRequest(@{@"op" : @"album_status", @"account" : albumAccount}, nil)
                : nil;
        dispatch_async(dispatch_get_main_queue(), ^{
            self.refreshing = NO;
            // A poll completing during a gesture is superseded by the next idle poll.
            // Do not change the data source count or invalidate self-sizing rows mid-scroll.
            if ([self isInteractingWithTable])
                return;
            if (generation != self.stateGeneration) {
                [self refresh];
                return;
            }
            if (error) {
                [self message:error.localizedDescription];
                return;
            }
            BOOL changed = ![self.accounts isEqual:accounts] || ![self.options isEqual:options] ||
                           ![self.jobs isEqual:jobs] || ![self.stats isEqual:stats] ||
                           (self.albumSnapshot != album && ![self.albumSnapshot isEqual:album]);
            self.stats = [stats isKindOfClass:NSDictionary.class] ? stats : nil;
            self.albumSnapshot = [album isKindOfClass:NSDictionary.class] ? album : nil;
            NSString *previousStatus = self.statusText, *previousLanguage = self.statusLanguage;
            self.accounts = accounts;
            self.options = [options mutableCopy];
            self.jobs = jobs;
            NSString *readiness = GSL(@"Ready to upload");
            if ([options[@"paused"] boolValue])
                readiness = GSL(@"Uploads paused");
            else if (![page[@"online"] boolValue])
                readiness = GSL(@"Waiting for a connection or app launch");
            else if ([options[@"wifiOnly"] boolValue] && ![page[@"wifi"] boolValue])
                readiness = GSL(@"Waiting for Wi-Fi");
            else if ([options[@"chargingOnly"] boolValue] && ![page[@"charging"] boolValue])
                readiness = GSL(@"Waiting for charging");
            NSString *authorization = GSL(@"Account configured");
#if !GS_JAILED
            if ([accounts[@"nativeAuthorization"] isEqual:@"ready"])
                authorization = GSL(@"Authenticated");
            else if ([accounts[@"nativeAuthorization"] isEqual:@"waiting"])
                readiness = GSL(@"Open Google Photos and reconnect to refresh authorization.");
#endif
#if GS_JAILED
            NSDictionary *runtime = GSEmbeddedRuntimeSnapshot();
            if ([runtime[@"authorization"] isEqual:@"validated"])
                authorization = GSL(@"Authenticated");
            if (![options[@"paused"] boolValue]) {
                if (![runtime[@"conditionsAccepted"] boolValue])
                    readiness = GSL(@"Could not apply upload conditions (check diagnostics)");
                else if (![runtime[@"foreground"] boolValue])
                    readiness = GSL(@"Waiting for the app to enter the foreground");
                else if ([runtime[@"path"] isEqual:@"unknown"])
                    readiness = GSL(@"Checking network status");
                else if (![runtime[@"networkOnline"] boolValue])
                    readiness = GSL(@"Waiting for a network connection");
            }
#endif
            self.statusText = [accounts[@"selected"] length]
                                  ? [NSString stringWithFormat:@"%@ · %@", authorization, readiness]
                                  : GSL(@"Connect an account to continue");
            NSString *importError = GSNativeRoutingSnapshot()[@"lastError"];
            if (importError)
                self.statusText = importError;
            self.statusLanguage = GSLanguage();
            NSDictionary *batch = GSBatchImportSnapshot();
            if ([batch[@"total"] unsignedIntegerValue])
                self.statusText =
                    [self.statusText stringByAppendingFormat:@"\n%@", [self batchStatus:batch]];
            if ((changed || ![previousStatus isEqual:self.statusText] ||
                 ![previousLanguage isEqual:self.statusLanguage]) &&
                !self.presentedViewController)
                [self reloadTablePreservingPosition];
        });
    });
}
// Uploads page rows; Resume upload (37) appears while a stopped upload can continue.
- (NSArray *)uploadRows {
#if GS_JAILED
    // Links and network servers are downloaded by the embedded core.
    NSMutableArray *rows = [@[ @14, @20, @32, @33, @17 ] mutableCopy];
#else
    NSMutableArray *rows = [@[ @14, @20, @17 ] mutableCopy];
#endif
    if ([self stoppedBatch])
        [rows addObject:@37];
    [rows addObject:@18];
    return rows;
}
// The stopped upload of the selected account, while nothing else is being prepared.
- (NSDictionary *)stoppedBatch {
    NSDictionary *stopped = GSStoppedBatch();
    NSString *account = self.accounts[@"selected"];
    if (!stopped || !account.length || ![stopped[@"account"] isEqual:account] ||
        [GSBatchImportSnapshot()[@"active"] boolValue])
        return nil;
    return stopped;
}
// Settings order: Connection status, Account, Appearance, Google Photos integration,
// Library, Upload settings, Queue management, Upload history, Updates, Diagnostics,
// Developer. controlSections are the groups before the upload history.
- (NSArray<NSDictionary *> *)controlSections {
    if (!self.settingsMode) {
        // Album status appears once a destination is set or album work needs attention.
        BOOL albumStatus = [self.albumSnapshot[@"settings"][@"enabled"] boolValue] ||
                           (self.albumSnapshot && GSAlbumHasIssues(self.albumSnapshot));
        return @[
            @{
                @"title" : GSL(@"Uploads"),
                @"rows" : [self uploadRows],
                @"footer" :
                    [GSL(@"Choose any number of photos and videos at once, or a whole album.\n")
                        stringByAppendingString:GS_QUEUED_HELP]
            },
            @{
                @"title" : GSL(@"Album"),
                @"rows" : albumStatus ? @[ @29, @30 ] : @[ @29 ],
                @"footer" : GSL(@"The destination applies to newly queued media. Existing tasks "
                                @"keep their original album.")
            }
        ];
    }
    NSMutableArray *groups = [NSMutableArray array];
    NSArray *accountRows = @[ @13, @6, @7 ];
    if (GSIsGooglePhotos())
        accountRows = @[ @13 ];
    [groups addObject:@{@"title" : GSL(@"Account"), @"rows" : accountRows}];
    [groups addObject:@{
        @"title" : GSL(@"Appearance"),
        @"rows" : GSIsGooglePhotos() ? @[ @15, @16, @26, @19 ] : @[ @15 ],
        @"footer" : GSIsGooglePhotos()
            ? GSL(@"Reopen the profile menu to apply changes. Unlimited storage affects only the "
                  @"display; account limits and upload quality stay unchanged.")
            : GSL(@"Reopen the profile menu to update its language.")
    }];
    if (GSIsGooglePhotos())
        [groups addObject:@{
            @"title" : GSL(@"Google Photos integration"),
            @"rows" : @[ @10, @36 ],
            @"footer" : GS_BACKUP_HELP
        }];
    [groups addObject:@{
        @"title" : GSL(@"Library"),
        @"rows" : @[ @21, @28, @22, @23, @31 ],
        @"footer" : GSL(@"Free up space lists only items Pixel uploaded in original quality or "
                        @"that Check with Google found. Deleted items go to Recently Deleted.")
    }];
    [groups addObject:@{
        @"title" : GSL(@"Upload settings"),
#if GS_JAILED
        @"rows" : @[ @0, @1, @2, @3, @4, @5, @25 ],
#else
        @"rows" : @[ @0, @1, @2, @3, @4, @5 ],
#endif
        @"footer" :
            [GSL(@"Pixel 1 requests original quality without storage usage (Pixel XL). Quality is "
                 @"fixed when queued. Verify storage usage and original data in Google Photos.\n")
                stringByAppendingString:GS_QUEUED_HELP]
    }];
    [groups addObject:@{@"title" : GSL(@"Queue management"), @"rows" : @[ @8, @34, @9, @35, @24 ]}];
    return groups;
}
// Groups after the upload history (settings only).
- (NSArray<NSDictionary *> *)trailingSections {
    if (!self.settingsMode)
        return @[];
    NSMutableArray *groups = [NSMutableArray array];
#if GS_JAILED
    [groups addObject:@{
        @"title" : GSL(@"Updates"),
        @"rows" : @[ @27 ],
        @"footer" : [NSString stringWithFormat:GSL(@"This version: %@"), GSUpdaterCurrentVersion()]
    }];
#endif
    if (GSIsGooglePhotos())
        [groups addObject:@{
            @"title" : GSL(@"Diagnostics"),
            @"rows" : @[ @11, @12 ],
            @"footer" : GSL(@"Troubleshoot compatibility. Tokens and media are never recorded.")
        }];
    return groups;
}
- (NSInteger)queueSection {
    return self.controlSections.count + 1;
}
- (NSInteger)developerSection {
    return self.settingsMode ? self.queueSection + 1 + self.trailingSections.count : -1;
}
- (NSDictionary *)groupForSection:(NSInteger)section {
    NSArray *leading = self.controlSections, *trailing = self.trailingSections;
    if (section >= 1 && section <= (NSInteger)leading.count)
        return leading[section - 1];
    NSInteger index = section - self.queueSection - 1;
    if (index >= 0 && index < (NSInteger)trailing.count)
        return trailing[index];
    return nil;
}
- (NSInteger)controlAtPath:(NSIndexPath *)path {
    NSArray *rows = [self groupForSection:path.section][@"rows"];
    return path.row < (NSInteger)rows.count ? [rows[path.row] integerValue] : -1;
}
- (NSString *)qualityTitle:(NSString *)quality {
    return @{
        @"original" : GSL(@"Original quality · Pixel 1"),
        @"saver" : GSL(@"Storage saver · Pixel 2"),
        @"quota" : GSL(@"Original quality · Uses account storage")
    }[quality ?: @""]
               ?: GSL(@"Not configured");
}
- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
    return self.queueSection + 1 + self.trailingSections.count + (self.settingsMode ? 1 : 0);
}
- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    if (section == self.developerSection)
        return 1; // GitHub only.
    if (section == 0)
        return 1;
    if (section == self.queueSection)
        return MAX(self.jobs.count, 1);
    return [[self groupForSection:section][@"rows"] count];
}
- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    if (section == self.developerSection)
        return GSL(@"Developer");
    if (section == 0)
        return GSL(@"Connection status");
    if (section == self.queueSection)
        return [NSString
            stringWithFormat:GSL(@"Upload history (%lu)"), (unsigned long)[self historyTotal]];
    return [self groupForSection:section][@"title"];
}
- (NSUInteger)historyTotal {
    return MAX([self.stats[@"total"] unsignedIntegerValue], self.jobs.count);
}
- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section {
    if (section == self.queueSection && self.historyTotal > self.jobs.count)
        return [NSString stringWithFormat:GSL(@"Newest %lu shown. Problems lists every failed "
                                              @"upload."),
                                          (unsigned long)self.jobs.count];
    return [self groupForSection:section][@"footer"];
}
- (BOOL)switchValueForControl:(NSInteger)control {
    if (control == 10)
        return GSNativeRoutingEnabled();
    if (control == 11)
        return GSUploadDiagnosticsEnabled();
    if (control == 16)
        return GSUnlimitedStorageEnabled();
    if (control == 19)
        return GSPhotosGlassEnabled();
    if (control == 26)
        return GSPromoFilterEnabled();
    if (control == 36)
        return GSBackupDimmingEnabled();
#if GS_JAILED
    if (control == 25)
        return GSBackgroundUploadsEnabled();
#endif
    return [self.options[@[ @"wifiOnly", @"chargingOnly", @"paused" ][control - 3]] boolValue];
}
- (void)controlSwitchChanged:(UISwitch *)toggle {
    NSInteger control = toggle.tag;
    BOOL desired = toggle.on;
    if (control == 19) {
        GSSetPhotosGlass(desired);
        [self reloadTablePreservingPosition];
        return;
    }
    if (control == 16) {
        GSSetUnlimitedStorage(desired);
        [self reloadTablePreservingPosition];
        return;
    }
    if (control == 26) {
        GSSetPromoFilter(desired);
        [self reloadTablePreservingPosition];
        return;
    }
    if (control == 36) {
        GSSetBackupDimming(desired);
        [self reloadTablePreservingPosition];
        return;
    }
#if GS_JAILED
    if (control == 25) {
        GSSetBackgroundUploads(desired);
        [self reloadTablePreservingPosition];
        return;
    }
#endif
    if (self.busy) {
        [toggle setOn:[self switchValueForControl:control] animated:YES];
        return;
    }
    if (control == 10) {
        // Enabling backup routing requires confirmation before changing the saved value.
        if (desired)
            [toggle setOn:[self switchValueForControl:control] animated:YES];
        [self toggleNativeRouting];
        return;
    }
    if (control == 11) {
        GSSetUploadDiagnostics(desired);
        [self reloadTablePreservingPosition];
        return;
    }
    NSMutableDictionary *options = [self.options mutableCopy];
    if (!options) {
        [toggle setOn:[self switchValueForControl:control] animated:YES];
        return;
    }
    options[@[ @"wifiOnly", @"chargingOnly", @"paused" ][control - 3]] = @(desired);
    [self request:@{@"op" : @"configure", @"options" : options}];
}
- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)path {
    if (path.section == self.developerSection)
        return [self developerCellForRow:path.row];
    NSInteger control = [self controlAtPath:path];
    NSString *identifier = path.section == 0 ? @"status"
                           : control >= 0
                               ? [NSString stringWithFormat:@"control-%ld", (long)control]
                               : @"job";
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:identifier];
    if (!cell)
        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle
                                      reuseIdentifier:identifier];
    cell.textLabel.textColor = UIColor.labelColor;
    cell.detailTextLabel.text = nil;
    cell.selectionStyle = UITableViewCellSelectionStyleDefault;
    cell.accessoryType = UITableViewCellAccessoryNone;
    if (![cell.accessoryView isKindOfClass:UISwitch.class])
        cell.accessoryView = nil;
    cell.textLabel.numberOfLines = 0;
    cell.detailTextLabel.numberOfLines = 0;
    cell.textLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleBody];
    cell.detailTextLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleSubheadline];
    cell.textLabel.adjustsFontForContentSizeCategory = YES;
    cell.detailTextLabel.adjustsFontForContentSizeCategory = YES;
    cell.detailTextLabel.textColor = UIColor.secondaryLabelColor;
    cell.imageView.tintColor = tableView.tintColor;
    if (path.section == 0) {
        cell.textLabel.text = [self.accounts[@"selected"] length] ? self.accounts[@"selected"]
                                                                  : GSL(@"Google Photos account");
        NSString *status = GSLocalizedStatus(self.statusText, self.statusLanguage);
        // Time left for the queue, measured from recent uploads.
        NSString *estimate = GSQueueEstimateText(GSQueueEstimateFromStats(self.stats));
        if (estimate && [self.options[@"paused"] boolValue])
            estimate = [estimate stringByAppendingFormat:@"\n%@", GSL(@"Uploads are paused.")];
        cell.detailTextLabel.text =
            estimate ? [NSString stringWithFormat:@"%@\n%@", status ?: @"", estimate] : status;
        cell.imageView.image = [UIImage systemImageNamed:@"person.crop.circle"];
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
        if (self.busy) {
            UIActivityIndicatorView *spinner = [[UIActivityIndicatorView alloc]
                initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleMedium];
            [spinner startAnimating];
            cell.accessoryView = spinner;
        }
        return cell;
    }
    if (control >= 0) {
        NSArray *titles = @[
            GSL(@"Quality"),
            GSL(@"Concurrent uploads"),
            GSL(@"Retry limit"),
            GSL(@"Wi-Fi only"),
            GSL(@"Charging only"),
            GSL(@"Pause uploads"),
            GSL(@"Destination account"),
            GSL(@"Remove account from Pixel"),
            GSL(@"Retry failed uploads"),
            GSL(@"Clear completed history"),
            GS_BACKUP_TITLE,
            GSL(@"Upload diagnostics"),
            GSL(@"Export diagnostics"),
            GSL(@"Connect or refresh account"),
            GSL(@"Choose photos and videos"),
            GSL(@"Language"),
            GSL(@"Show unlimited storage"),
            GSL(@"Choose album"),
            GSL(@"Stop preparing"),
            @"Google Photos · Liquid Glass",
            GSL(@"Choose from Files"),
            GSL(@"Not backed up"),
            GSL(@"Free up space"),
            GSL(@"Duplicate photos"),
            GSL(@"Problems"),
            GSL(@"Keep uploading in the background"),
            GSL(@"Hide storage offers"),
            GSL(@"Check for updates"),
            GSL(@"Not uploaded by Pixel"),
            GSL(@"Album destination"),
            GSL(@"Album status"),
            GSL(@"Integrity report"),
            GSL(@"Upload from links"),
            GSL(@"Network servers"),
            GSL(@"Clear failed uploads"),
            GSL(@"Clear all tasks"),
            GSL(@"Auto-dim screen"),
            GSL(@"Resume upload")
        ];
        NSArray *icons = @[
            @"photo",
            @"square.stack.3d.up",
            @"arrow.clockwise",
            @"wifi",
            @"battery.100.bolt",
            @"pause.circle",
            @"person.crop.circle.badge.checkmark",
            @"person.crop.circle.badge.minus",
            @"arrow.clockwise.circle",
            @"checkmark.circle",
            @"arrow.triangle.branch",
            @"waveform.path.ecg",
            @"square.and.arrow.up",
            @"person.crop.circle.badge.checkmark",
            @"plus.circle",
            @"globe",
            @"cloud",
            @"rectangle.stack",
            @"stop.circle",
            @"rectangle.bottomhalf.inset.filled",
            @"folder",
            @"icloud.slash",
            @"trash",
            @"square.on.square",
            @"exclamationmark.triangle",
            @"arrow.up.circle",
            @"eye.slash",
            @"arrow.down.circle",
            @"arrow.triangle.2.circlepath.icloud",
            @"rectangle.stack.badge.plus",
            @"waveform.path.ecg",
            @"checkmark.shield",
            @"link",
            @"server.rack",
            @"xmark.circle",
            @"trash.circle",
            @"sun.min",
            @"play.circle"
        ];
        cell.textLabel.text = titles[control];
        cell.imageView.image = [UIImage systemImageNamed:icons[control]];
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
        if (control == 17)
            cell.detailTextLabel.text =
                GSL(@"Upload an entire album; browse folders to choose an album.");
        if (control == 29) {
            NSDictionary *settings = self.albumSnapshot[@"settings"];
            cell.detailTextLabel.text =
                !self.albumSnapshot ? GSL(@"Album status is unavailable. Try again shortly.")
                : ![settings[@"enabled"] boolValue]
                    ? GSL(@"Do not add to an album")
                    : [NSString stringWithFormat:@"%@ - %@",
                                                 ([settings[@"mode"] isEqual:@"create"] &&
                                                  ![self.albumSnapshot[@"resolvedAlbumKey"] length])
                                                     ? GSL(@"Create New Album")
                                                     : GSL(@"Existing Album"),
                                                 [settings[@"name"] length]
                                                     ? settings[@"name"]
                                                     : GSL(@"Selected album")];
        }
        if (control == 30) {
            NSDictionary *statuses = @{
                @"Disabled" : GSL(@"Disabled"),
                @"Waiting" : GSL(@"Waiting"),
                @"Uploading" : GSL(@"Uploading"),
                @"Adding to album" : GSL(@"Adding to album"),
                @"Completed" : GSL(@"Completed"),
                @"Failed" : GSL(@"Needs attention")
            };
            cell.detailTextLabel.text = statuses[self.albumSnapshot[@"status"]] ?: GSL(@"Loading…");
        }
        if (control == 37) {
            NSDictionary *stopped = [self stoppedBatch];
            cell.detailTextLabel.text =
                [NSString stringWithFormat:GSL(@"%@ · %lu of %lu left"), stopped[@"title"] ?: @"",
                                           [stopped[@"left"] unsignedLongValue],
                                           [stopped[@"total"] unsignedLongValue]];
        }
        if (control == 18) {
            BOOL active = [GSBatchImportSnapshot()[@"active"] boolValue];
            cell.textLabel.textColor =
                active ? UIColor.systemRedColor : UIColor.secondaryLabelColor;
            cell.accessoryType = UITableViewCellAccessoryNone;
            cell.detailTextLabel.text =
                GSL(@"Stop after the current item. Queued uploads continue.");
        }
        if (control == 15) {
            NSString *code = GSLanguageOverride();
            NSDictionary *names = @{
                @"system" : GSL(@"System default"),
                @"ja" : GSL(@"Japanese"),
                @"zh-hans" : GSL(@"Simplified Chinese"),
                @"vi" : GSL(@"Vietnamese"),
                @"en" : @"English"
            };
            cell.detailTextLabel.text = names[code] ?: @"English";
        }
        if (control == 0)
            cell.detailTextLabel.text = [self qualityTitle:self.options[@"quality"]];
        if (control == 1)
            cell.detailTextLabel.text = [NSString
                stringWithFormat:GSL(@"Concurrent uploads: %@"), self.options[@"concurrent"] ?: @1];
        if (control == 2)
            cell.detailTextLabel.text =
                [NSString stringWithFormat:GSL(@"Retry limit: %@"), self.options[@"retries"] ?: @3];
        if (control == 6)
            cell.detailTextLabel.text = self.accounts[@"selected"];
        if (control == 13)
            cell.detailTextLabel.text = GSL(@"Check the connection for the signed-in account");
        if (control == 7 || control == 35)
            cell.textLabel.textColor = UIColor.systemRedColor;
        if (control == 36)
            cell.detailTextLabel.text = GSL(
                @"While uploads run, lower the brightness and cover the screen with black after "
                @"30 seconds without touches. Tap anywhere to wake.");
        if (control == 20)
            cell.detailTextLabel.text = GSL(@"Photos and videos from Files, including whole "
                                            @"folders. For an external drive in LiveContainer, "
                                            @"turn on Fix File Picker in LiveContainer's settings "
                                            @"for Google Photos if Open does nothing.");
        if (control == 21)
            cell.detailTextLabel.text =
                GSL(@"Items with no Pixel upload. Check them with Google or upload them.");
        if (control == 28)
            cell.detailTextLabel.text = GSL(@"In Google Photos but uploaded another way, for "
                                            @"example by Google Photos' own backup.");
        if (control == 32)
            cell.detailTextLabel.text = GSL(@"Photos and videos from web links, including "
                                            @"Dropbox and Google Drive file links.");
        if (control == 33)
            cell.detailTextLabel.text = GSL(@"Browse a NAS or computer over SMB or WebDAV and "
                                            @"upload its photos and videos.");
        if (control == 31)
            cell.detailTextLabel.text = GSL(@"Uploads Google Photos no longer has, and queue "
                                            @"files that are damaged or left over.");
        if (control == 22)
            cell.detailTextLabel.text = GSL(@"Delete items from this iPhone that are safely in "
                                            @"Google Photos.");
        if (control == 23)
            cell.detailTextLabel.text = GSL(@"Similar photos taken within two minutes, found on "
                                            @"this iPhone.");
        if (control == 24) {
            NSUInteger problems = self.stats ? [self.stats[@"problems"] unsignedIntegerValue]
                                             : GSProblemCount(self.jobs);
            cell.detailTextLabel.text =
                problems ? [NSString stringWithFormat:GSL(@"%lu uploads need attention"),
                                                      (unsigned long)problems]
                         : GSL(@"No failed uploads");
            if (problems)
                cell.imageView.tintColor = UIColor.systemOrangeColor;
        }
        if (control == 25)
            cell.detailTextLabel.text =
                GSL(@"Continue while Google Photos is in the background, for as long as iOS or "
                    @"LiveContainer's multitasking window keeps it running.");
        if (control == 26)
            cell.detailTextLabel.text =
                GSPromoFilterEnabled() != GSPromoFilterInstalledState()
                    ? GSL(@"Restart Google Photos to apply.")
                    : GSL(@"Hide Google One low-storage and upgrade banners. Storage limits are "
                          @"unchanged.");
#if GS_JAILED
        if (control == 27) {
            cell.accessoryType = UITableViewCellAccessoryNone;
            NSDictionary *last = GSUpdaterLastResult();
            if (self.checkingUpdate) {
                UIActivityIndicatorView *spinner = [[UIActivityIndicatorView alloc]
                    initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleMedium];
                [spinner startAnimating];
                cell.accessoryView = spinner;
                cell.detailTextLabel.text = GSL(@"Checking GitHub…");
            } else if (GSUpdaterInstalledPendingRestart())
                cell.detailTextLabel.text =
                    GSL(@"Update installed. Close Google Photos and open it again.");
            else if ([last[@"available"] boolValue])
                cell.detailTextLabel.text = GSL(@"Update available");
            else
                cell.detailTextLabel.text = GSUpdaterCurrentVersion();
        }
#endif
        if ((control >= 3 && control <= 5) || control == 10 || control == 11 || control == 16 ||
            control == 19 || control == 25 || control == 26 || control == 36) {
            UISwitch *toggle = (UISwitch *)cell.accessoryView;
            if (!toggle) {
                toggle = [UISwitch new];
                toggle.on = [self switchValueForControl:control];
                [toggle addTarget:self
                              action:@selector(controlSwitchChanged:)
                    forControlEvents:UIControlEventValueChanged];
                cell.accessoryView = toggle;
            } else if (toggle.on != [self switchValueForControl:control])
                [toggle setOn:[self switchValueForControl:control] animated:toggle.window != nil];
            toggle.tag = control;
            toggle.accessibilityLabel = titles[control];
            toggle.onTintColor = tableView.tintColor;
            toggle.enabled = control == 19 ? GSPhotosGlassAvailable()
                             : (control == 25 || control == 26 || control == 36) ? YES
                             : control == 16
                                 ? GSUnlimitedStorageAvailable()
                                 : !self.busy && (control == 10   ? GSNativeRoutingAvailable()
                                                  : control == 11 ? GSUploadDiagnosticsAvailable()
                                                                  : self.options != nil);
            cell.selectionStyle = UITableViewCellSelectionStyleNone;
        }
        if (control == 19) {
            NSDictionary *glass = GSPhotosGlassSnapshot();
            cell.detailTextLabel.text =
                !GSPhotosGlassAvailable() ? GSL(@"Unavailable in this version")
                : [glass[@"restartRequired"] boolValue]
                    ? GSL(@"Restart Google Photos to apply the Liquid Glass change.")
                    : GSL(@"Liquid Glass for the bottom bar and search button. Requires iOS 26 or "
                          @"later.");
        }
        if (control == 16 && !GSUnlimitedStorageAvailable())
            cell.detailTextLabel.text = GSL(@"Unavailable in this version");
        if (control == 10 && !GSNativeRoutingAvailable())
            cell.detailTextLabel.text = GSL(@"Unavailable in this version");
        return cell;
    }
    if (!self.jobs.count) {
        cell.textLabel.text = GSL(@"No uploads yet");
        cell.detailTextLabel.text = GSL(@"Use Choose photos and videos to add items.");
        cell.imageView.image = [UIImage systemImageNamed:@"tray"];
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
        return cell;
    }
    NSDictionary *job = self.jobs[path.row];
    NSArray *resources = job[@"resources"];
    NSString *state = job[@"state"];
    NSDictionary *states = @{
        @"pending" : GSL(@"Pending"),
        @"preparing" : GSL(@"Preparing"),
        @"uploading" : GSL(@"Uploading"),
        @"committing" : GSL(@"Committing"),
        @"completed" : GSL(@"Completed"),
        @"failed" : GSL(@"Failed"),
        @"cancelled" : GSL(@"Cancelled")
    };
    cell.textLabel.text = resources.firstObject[@"name"] ?: GSL(@"Media");
    long long uploaded = [job[@"uploaded"] longLongValue], total = [job[@"total"] longLongValue];
    NSString *sizes =
        [NSString stringWithFormat:@"%@ / %@",
                                   [NSByteCountFormatter
                                       stringFromByteCount:uploaded
                                                countStyle:NSByteCountFormatterCountStyleFile],
                                   [NSByteCountFormatter
                                       stringFromByteCount:total
                                                countStyle:NSByteCountFormatterCountStyleFile]];
    // Transfer time and speed: shows whether an upload is slow or keeps restarting.
    long long started = [job[@"startedMs"] longLongValue],
              duration = [job[@"durationMs"] longLongValue];
    if ([state isEqual:@"uploading"] && started > 0 && uploaded > 0)
        duration = (long long)(NSDate.date.timeIntervalSince1970 * 1000) - started;
    if (duration > 0 && (uploaded > 0 || [state isEqual:@"completed"])) {
        long long bytes = [state isEqual:@"completed"] ? total : uploaded;
        double mbps = bytes * 8.0 / 1000.0 / (double)duration; // bits per ms / 1000 = Mbit/s
        sizes = [sizes
            stringByAppendingFormat:@" · %@ · %.1f Mbps", GSDurationText(duration / 1000.0), mbps];
    }
    NSInteger interrupted = [job[@"interrupted"] integerValue];
    if (interrupted > 0)
        sizes = [sizes
            stringByAppendingFormat:@"\n%@",
                                    [NSString stringWithFormat:GSL(@"Restarted %ld times (app left "
                                                                   @"or network lost)"),
                                                               (long)interrupted]];
    cell.detailTextLabel.text =
        [NSString stringWithFormat:@"%@ · %@\n%@", states[state ?: @""] ?: GSL(@"Checking status"),
                                   [self qualityTitle:job[@"quality"]], sizes];
    cell.imageView.image =
        [UIImage systemImageNamed:[state isEqual:@"completed"] ? @"checkmark.circle.fill"
                                  : [state isEqual:@"failed"]  ? @"exclamationmark.circle"
                                                               : @"icloud.and.arrow.up"];
    if ([state isEqual:@"failed"]) {
        cell.imageView.tintColor = UIColor.systemRedColor;
        cell.detailTextLabel.text =
            [cell.detailTextLabel.text stringByAppendingString:GSL(@"\nTap to retry")];
    } else if ([state isEqual:@"completed"])
        cell.imageView.tintColor = UIColor.systemGreenColor;
    cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
    return cell;
}
- (void)chooseValueForControl:(NSInteger)control {
    NSString *key = @[ @"quality", @"concurrent", @"retries" ][control];
    UIAlertController *sheet = [UIAlertController
        alertControllerWithTitle:@[
            GSL(@"Quality"), GSL(@"Concurrent uploads"), GSL(@"Retry limit")
        ][control]
                         message:control == 1 ? GSL(@"More parallel uploads finish many "
                                                    @"small photos sooner. Quality is the "
                                                    @"same. If uploads start failing, "
                                                    @"choose fewer.")
                                              : nil
                  preferredStyle:UIAlertControllerStyleActionSheet];
    NSArray *values = control == 0   ? @[ @"original", @"saver", @"quota" ]
                      : control == 1 ? @[ @1, @2, @3, @4, @6, @8 ]
                                     : @[ @0, @1, @2, @3, @4, @5, @6, @7, @8, @9, @10 ];
    for (id value in values) {
        NSString *title = control == 0 ? [self qualityTitle:value]
                                       : [NSString stringWithFormat:@"%@ %@", value,
                                                                    control == 1 ? GSL(@"uploads")
                                                                                 : GSL(@"retries")];
        if ([value isEqual:self.options[key]])
            title = [@"✓ " stringByAppendingString:title];
        [sheet addAction:[UIAlertAction
                             actionWithTitle:title
                                       style:UIAlertActionStyleDefault
                                     handler:^(UIAlertAction *action) {
                                         NSMutableDictionary *options = [self.options mutableCopy];
                                         if (!options)
                                             return;
                                         options[key] = value;
                                         [self
                                             request:@{@"op" : @"configure", @"options" : options}];
                                     }]];
    }
    [sheet addAction:[UIAlertAction actionWithTitle:GSL(@"Cancel")
                                              style:UIAlertActionStyleCancel
                                            handler:nil]];
    [self sheet:sheet];
}
- (void)request:(NSDictionary *)request {
    if (self.busy)
        return;
    self.stateGeneration++;
    self.busy = YES;
    NSMutableDictionary *previousOptions = self.options;
    if ([request[@"op"] isEqual:@"configure"])
        self.options = [request[@"options"] mutableCopy];
    [self message:GSL(@"Applying settings…")];
    self.navigationItem.rightBarButtonItem.enabled = NO;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        NSError *error = nil;
        GSRequest(request, &error);
        dispatch_async(dispatch_get_main_queue(), ^{
            self.busy = NO;
            self.navigationItem.rightBarButtonItem.enabled = YES;
            if (error) {
                self.options = previousOptions;
                [self message:error.localizedDescription];
                [self reloadTablePreservingPosition];
            } else
                [self refresh];
        });
    });
}
- (BOOL)isValidSheetAnchorPath:(NSIndexPath *)path {
    if (!path)
        return NO;
    NSInteger sections = self.tableView.numberOfSections;
    if (path.section < 0 || path.section >= sections || path.row < 0)
        return NO;
    return path.row < [self.tableView numberOfRowsInSection:path.section];
}
- (void)configureSheetPopover:(UIViewController *)controller {
    UIPopoverPresentationController *popover = controller.popoverPresentationController;
    // UIKit only creates a popover controller once modalPresentationStyle is Popover; action
    // sheets default to a managed style, so popover stays nil and the anchor below was never
    // applied. Opt action sheets into Popover on iOS 26+, where Liquid Glass anchors them to
    // sourceView/sourceRect; earlier systems keep the stock bottom sheet untouched.
    if (!popover && [controller isKindOfClass:UIAlertController.class] &&
        ((UIAlertController *)controller).preferredStyle == UIAlertControllerStyleActionSheet) {
        if (@available(iOS 26.0, *)) {
            controller.modalPresentationStyle = UIModalPresentationPopover;
            popover = controller.popoverPresentationController;
        }
    }
    if (!popover)
        return;
    // iOS 26/27 Liquid Glass anchors action sheets to sourceView/sourceRect. A fixed top
    // offset made menus appear above the tapped row and let tall sheets (Language) fail to show.
    UIView *source = nil;
    CGRect rect = CGRectZero;
    NSIndexPath *path = self.sheetSourcePath;
    if ([self isValidSheetAnchorPath:path]) {
        UITableViewCell *cell = [self.tableView cellForRowAtIndexPath:path];
        if (cell) {
            source = cell;
            rect = cell.bounds;
        } else {
            CGRect row = [self.tableView rectForRowAtIndexPath:path];
            if (!CGRectIsNull(row) && !CGRectIsEmpty(row) && CGRectGetHeight(row) > 1) {
                source = self.tableView;
                rect = CGRectMake(CGRectGetMidX(row), CGRectGetMaxY(row) - 2, 1, 1);
            }
        }
    }
    if (!source || CGRectIsEmpty(rect) || CGRectIsNull(rect)) {
        source = self.tableView;
        CGRect bounds = source.bounds;
        if (CGRectIsEmpty(bounds) || CGRectIsNull(bounds)) {
            source = self.view;
            bounds = self.view.bounds;
        }
        rect = CGRectMake(CGRectGetMidX(bounds), CGRectGetMidY(bounds), 1, 1);
    }
    popover.sourceView = source;
    popover.sourceRect = rect;
    popover.permittedArrowDirections = UIPopoverArrowDirectionAny;
}
- (void)sheet:(UIAlertController *)sheet {
    [self configureSheetPopover:sheet];
    [self presentViewController:sheet animated:YES completion:nil];
}
- (void)primary {
    if (self.busy)
        return;
    if (self.settingsMode)
        [self addAccount];
    else if (self.sharedItems.count) {
        NSArray *items = self.sharedItems;
        self.sharedItems = nil;
        if ([items.firstObject isKindOfClass:PHAsset.class])
            [self importAssets:items];
        else
            [self importURLs:items];
    } else
        [self choose];
}
- (void)connectNativeAccount {
    NSDictionary *account = GSNativeAccountSummary();
    if (!account) {
        [self
            message:GSL(@"Could not retrieve the Google Photos account. Reopen the profile menu.")];
        return;
    }
    self.stateGeneration++;
    self.nativeAuthorizationFailed = NO;
    self.busy = YES;
    [self message:GSL(@"Checking the signed-in Google Photos account…")];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        NSError *error = nil;
#if GS_JAILED
        GSRequest(@{
            @"op" : @"account_native",
            @"account" : account[@"email"],
            @"nativeID" : account[@"identifier"]
        },
                  &error);
#else
  GSConnectDaemonAccount(account,&error);
#endif
        dispatch_async(dispatch_get_main_queue(), ^{
            self.busy = NO;
            if (error) {
                self.nativeAuthorizationFailed = YES;
                [self message:GSL(@"Google Photos authorization failed. Check your sign-in, then "
                                  @"tap Reconnect.")];
                return;
            }
            [self refresh];
        });
    });
}
- (void)addAccount {
    if (GSIsGooglePhotos()) {
        [self connectNativeAccount];
        return;
    }
    UIAlertController *a = [UIAlertController alertControllerWithTitle:GSL(@"Add Google account")
                                                               message:GS_AUTH_HELP
                                                        preferredStyle:UIAlertControllerStyleAlert];
    [a addTextFieldWithConfigurationHandler:^(UITextField *f) {
        f.secureTextEntry = YES;
        f.autocorrectionType = UITextAutocorrectionTypeNo;
        f.autocapitalizationType = UITextAutocapitalizationTypeNone;
        f.placeholder = @"oauth_token / credential";
    }];
    [a addAction:[UIAlertAction actionWithTitle:GSL(@"Cancel")
                                          style:UIAlertActionStyleCancel
                                        handler:nil]];
    [a addAction:[UIAlertAction
                     actionWithTitle:GSL(@"Connect")
                               style:UIAlertActionStyleDefault
                             handler:^(UIAlertAction *action) {
                                 NSString *secret = a.textFields.firstObject.text;
                                 a.textFields.firstObject.text = @"";
                                 [self
                                     request:@{@"op" : @"account_add", @"secret" : secret ?: @""}];
                             }]];
    [self sheet:a];
}
- (void)exportUploadDiagnostics {
    NSMutableDictionary *snapshot = [GSUploadDiagnosticsSnapshot() mutableCopy];
    snapshot[@"manualRouting"] = GSNativeRoutingSnapshot();
    snapshot[@"batchImport"] = GSBatchImportSnapshot();
    snapshot[@"unlimitedStorage"] = GSUnlimitedStorageSnapshot();
    snapshot[@"bottomBarGlass"] = GSPhotosGlassSnapshot();
    snapshot[@"accountConnection"] = GSAccountConnectionSnapshot();
    snapshot[@"backupRouting"] = GSBackupRequestsSnapshot();
    snapshot[@"photosIntegration"] = GSPhotosIntegrationSnapshot();
    snapshot[@"completionMonitor"] = GSUploadMonitorSnapshot();
#if !GS_JAILED
    snapshot[@"ipc"] = GSIPCDiagnosticsSnapshot();
    snapshot[@"nativeAuthentication"] = GSNativeRelaySnapshot();
#endif
#if GS_JAILED
    snapshot[@"runtime"] = GSEmbeddedRuntimeSnapshot();
    snapshot[@"sideloadIdentity"] = GSSideloadIdentitySnapshot();
#endif
    NSString *account = [self.accounts[@"selected"] copy];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSDictionary *album =
            account.length ? GSRequest(@{@"op" : @"album_status", @"account" : account}, nil) : nil;
        snapshot[@"album"] =
            album
                ? @{@"available" : @YES,
                    @"report" : GSAlbumDiagnosticReport(album)}
                : @{@"available" : @NO};
        dispatch_async(dispatch_get_main_queue(), ^{
            if (self.viewIfLoaded.window && !self.presentedViewController)
                [self shareUploadDiagnostics:snapshot];
        });
    });
}
- (void)shareUploadDiagnostics:(NSDictionary *)snapshot {
    NSData *json = [NSJSONSerialization dataWithJSONObject:snapshot
                                                   options:NSJSONWritingPrettyPrinted
                                                     error:nil];
    NSURL *file = [NSURL
        fileURLWithPath:[NSTemporaryDirectory()
                            stringByAppendingPathComponent:@"gotohp-upload-diagnostics.json"]];
    if (!json || ![json writeToURL:file options:NSDataWritingAtomic error:nil]) {
        [self message:GSL(@"Could not export diagnostics.")];
        return;
    }
    UIActivityViewController *share =
        [[UIActivityViewController alloc] initWithActivityItems:@[ file ]
                                          applicationActivities:nil];
    [self configureSheetPopover:share];
    [self presentViewController:share animated:YES completion:nil];
}
// Clear failed uploads / Clear all tasks, after a confirmation. Clear all also stops a
// running import so it does not queue more right after the queue was emptied.
- (void)confirmQueueClear:(BOOL)all {
    NSString *title = all ? GSL(@"Clear all tasks") : GSL(@"Clear failed uploads");
    UIAlertController *a = [UIAlertController
        alertControllerWithTitle:title
                         message:all ? GSL(@"Stop current uploads and remove every queued, failed "
                                           @"and completed task with its prepared files? Items "
                                           @"already saved in Google Photos stay there.")
                                     : GSL(@"Remove all failed uploads and their prepared files? "
                                           @"They can no longer be retried.")
                  preferredStyle:UIAlertControllerStyleActionSheet];
    [a addAction:[UIAlertAction
                     actionWithTitle:title
                               style:UIAlertActionStyleDestructive
                             handler:^(UIAlertAction *action) {
                                 if (all) {
                                     GSStopBatchImport(NO);
                                     GSDiscardStoppedBatch();
                                 }
                                 [self request:@{@"op" : all ? @"clear_all" : @"clear_failed"}];
                             }]];
    [a addAction:[UIAlertAction actionWithTitle:GSL(@"Cancel")
                                          style:UIAlertActionStyleCancel
                                        handler:nil]];
    [self sheet:a];
}
- (void)toggleNativeRouting {
    if (GSNativeRoutingEnabled()) {
        GSSetNativeRouting(NO, nil);
        [self reloadTablePreservingPosition];
        return;
    }
    if (!GSBackupRequestsAvailable()) {
        [self message:GSL(@"Backup integration is unavailable in this version. Choose photos from "
                          @"Uploads.")];
        return;
    }
    if (!GSNativeRoutingAvailable()) {
        [self message:GSL(@"Backup integration is unavailable in this version. Choose photos from "
                          @"Uploads.")];
        return;
    }
    NSString *account = self.accounts[@"selected"];
    if (!account.length) {
        [self message:GS_ACCOUNT_HELP];
        return;
    }
    UIAlertController *a = [UIAlertController
        alertControllerWithTitle:GS_BACKUP_TITLE
                         message:[NSString
                                     stringWithFormat:
                                         GSL(@"Destination: %@\n%@\nCheck failures and retries in "
                                             @"the Pixel queue. No native upload fallback."),
                                         account, GS_BACKUP_HELP]
                  preferredStyle:UIAlertControllerStyleAlert];
    [a addAction:[UIAlertAction actionWithTitle:GSL(@"Cancel")
                                          style:UIAlertActionStyleCancel
                                        handler:nil]];
    [a addAction:[UIAlertAction actionWithTitle:GSL(@"Enable")
                                          style:UIAlertActionStyleDefault
                                        handler:^(UIAlertAction *action) {
                                            GSSetNativeRouting(YES, account);
                                            [self reloadTablePreservingPosition];
                                        }]];
    [self sheet:a];
}
- (void)accountAction:(BOOL)remove {
    UIAlertController *a = [UIAlertController
        alertControllerWithTitle:remove ? GSL(@"Remove account") : GSL(@"Destination account")
                         message:remove ? GSL(@"Cancel this account's unfinished jobs first.") : nil
                  preferredStyle:UIAlertControllerStyleActionSheet];
    for (NSDictionary *account in self.accounts[@"accounts"]) {
        NSString *email = account[@"email"];
        [a addAction:[UIAlertAction
                         actionWithTitle:email
                                   style:remove ? UIAlertActionStyleDestructive
                                                : UIAlertActionStyleDefault
                                 handler:^(UIAlertAction *action) {
                                     [self request:@{
                                         @"op" : remove ? @"account_remove" : @"account_select",
                                         @"account" : email
                                     }];
                                 }]];
    }
    [a addAction:[UIAlertAction actionWithTitle:GSL(@"Cancel")
                                          style:UIAlertActionStyleCancel
                                        handler:nil]];
    [self sheet:a];
}
- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)path {
    [tableView deselectRowAtIndexPath:path animated:YES];
    if (path.section == self.developerSection) {
        [self openDeveloperProfileAtRow:path.row];
        return;
    }
    self.sheetSourcePath = path;
    NSInteger control = [self controlAtPath:path];
    if (control == 12) {
        [self exportUploadDiagnostics];
        return;
    }
    if (control == 16 || control == 19 || control == 25 || control == 26 || control == 36)
        return;
    UIViewController *tool = control == 21   ? [GSNotBackedUpController new]
                             : control == 28 ? [GSOtherUploadsController new]
                             : control == 22 ? [GSFreeUpSpaceController new]
                             : control == 23 ? [GSDuplicatesController new]
                             : control == 24 ? [GSProblemsController new]
                             : control == 31 ? [GSIntegrityController new]
                                             : nil;
    if (tool) {
        [self.navigationController pushViewController:tool animated:YES];
        return;
    }
#if GS_JAILED
    if (control == 27) {
        [self checkForUpdates];
        return;
    }
#endif
    if (control == 18) {
        GSStopBatchImport(NO);
        return;
    }
    if (self.busy)
        return;
    if (control >= 0) {
        if (control == 15) {
            [self chooseLanguage];
            return;
        }
        if (control == 14) {
            [self choose];
            return;
        }
        if (control == 17) {
            [self chooseAlbum];
            return;
        }
        if (control == 29) {
            [self chooseAlbumDestination];
            return;
        }
        if (control == 32 || control == 33) {
            [self chooseNetwork:control == 33];
            return;
        }
        if (control == 37) {
            [self chooseResume];
            return;
        }
        if (control == 30) {
            NSString *account = self.accounts[@"selected"];
            if (account.length)
                [self.navigationController
                    pushViewController:[GSAlbumManagement diagnosticsForAccount:account]
                              animated:YES];
            return;
        }
        if (control == 20) {
            [self chooseFiles];
            return;
        }
        if (control == 13) {
            [self addAccount];
            return;
        }
        if (control == 10) {
            [self toggleNativeRouting];
            return;
        }
        if (control == 11) {
            GSSetUploadDiagnostics(!GSUploadDiagnosticsEnabled());
            [self reloadTablePreservingPosition];
            return;
        }
        if (control < 3) {
            [self chooseValueForControl:control];
            return;
        }
        if (control < 6)
            return; // Use the visible switch; no hidden value cycling.
        if (control == 6 || control == 7)
            [self accountAction:control == 7];
        else if (control == 34 || control == 35)
            [self confirmQueueClear:control == 35];
        else
            [self request:@{@"op" : control == 8 ? @"retry_failed" : @"clear_completed"}];
    } else if (path.section == self.queueSection && path.row < self.jobs.count) {
        NSDictionary *j = self.jobs[path.row];
        NSString *state = j[@"state"];
        UIAlertController *a =
            [UIAlertController alertControllerWithTitle:[j[@"resources"] firstObject][@"name"]
                                                message:j[@"error"]
                                         preferredStyle:UIAlertControllerStyleActionSheet];
        if ([state isEqual:@"failed"])
            [a addAction:[UIAlertAction
                             actionWithTitle:GSL(@"Retry")
                                       style:UIAlertActionStyleDefault
                                     handler:^(UIAlertAction *action) {
                                         [self request:@{@"op" : @"retry", @"id" : j[@"id"]}];
                                     }]];
        if (![state isEqual:@"completed"] && ![state isEqual:@"cancelled"])
            [a addAction:[UIAlertAction
                             actionWithTitle:GSL(@"Cancel upload")
                                       style:UIAlertActionStyleDestructive
                                     handler:^(UIAlertAction *action) {
                                         [self request:@{@"op" : @"cancel", @"id" : j[@"id"]}];
                                     }]];
        [a addAction:[UIAlertAction actionWithTitle:GSL(@"Close")
                                              style:UIAlertActionStyleCancel
                                            handler:nil]];
        [self sheet:a];
    }
}
- (void)choose {
    if (![self.accounts[@"selected"] length]) {
        [self message:GS_ACCOUNT_HELP];
        return;
    }
    if (![NSBundle.mainBundle objectForInfoDictionaryKey:@"NSPhotoLibraryUsageDescription"]) {
        [self message:GSL(@"This app cannot request access to your photos.")];
        return;
    }
    [PHPhotoLibrary
        requestAuthorizationForAccessLevel:PHAccessLevelReadWrite
                                   handler:^(PHAuthorizationStatus status) {
                                       dispatch_async(dispatch_get_main_queue(), ^{
                                           if (status != PHAuthorizationStatusAuthorized &&
                                               status != PHAuthorizationStatusLimited) {
                                               [self
                                                   message:
                                                       GSL(@"Allow access to your photo library.")];
                                               return;
                                           }
                                           [self showPhotoPicker];
                                       });
                                   }];
}
- (void)chooseAlbum {
    if (![self.accounts[@"selected"] length]) {
        [self message:GS_ACCOUNT_HELP];
        return;
    }
    if (![NSBundle.mainBundle objectForInfoDictionaryKey:@"NSPhotoLibraryUsageDescription"]) {
        [self message:GSL(@"This app cannot request access to your photos.")];
        return;
    }
    [PHPhotoLibrary
        requestAuthorizationForAccessLevel:PHAccessLevelReadWrite
                                   handler:^(PHAuthorizationStatus status) {
                                       dispatch_async(dispatch_get_main_queue(), ^{
                                           if (status != PHAuthorizationStatusAuthorized &&
                                               status != PHAuthorizationStatusLimited) {
                                               [self
                                                   message:
                                                       GSL(@"Allow access to your photo library.")];
                                               return;
                                           }
                                           GSAlbumPicker *albums = [[GSAlbumPicker alloc]
                                               initWithStyle:UITableViewStyleInsetGrouped];
                                           __weak GSPanel *weak = self;
                                           albums.selection = ^(PHFetchResult<PHAsset *> *assets) {
                                               [weak startImportCount:assets.count
                                                               source:@"album"
                                                               assets:YES
                                                             provider:^id(NSUInteger index) {
                                                                 return
                                                                     [assets objectAtIndex:index];
                                                             }];
                                           };
                                           [self presentViewController:
                                                     [[UINavigationController alloc]
                                                         initWithRootViewController:albums]
                                                              animated:YES
                                                            completion:nil];
                                       });
                                   }];
}
// The whole library without a selection limit (the system picker allowed 100). The
// chosen items go through the same batch import as an album.
- (void)showPhotoPicker {
    __weak GSPanel *weak = self;
    GSPhotoPickerController *picker = [[GSPhotoPickerController alloc]
        initWithUpload:^(PHFetchResult<PHAsset *> *library, NSArray<NSNumber *> *indexes) {
            GSPanel *panel = weak;
            if (!panel || !indexes.count)
                return;
            // Back to Uploads, where the batch shows its progress.
            if (panel.navigationController.topViewController != panel)
                [panel.navigationController popToViewController:panel animated:YES];
            NSArray<NSNumber *> *selection = [indexes copy];
            [panel startImportCount:selection.count
                             source:@"picker"
                             assets:YES
                           provider:^id(NSUInteger index) {
                               NSUInteger item = index < selection.count
                                                     ? selection[index].unsignedIntegerValue
                                                     : NSNotFound;
                               return item < library.count ? library[item] : nil;
                           }];
        }];
    [self.navigationController pushViewController:picker animated:YES];
}
- (NSString *)batchStatus:(NSDictionary *)state {
    NSString *counts = [NSString
        stringWithFormat:GSL(@"Queued %lu / %lu · Failed %lu · Remaining %lu"),
                         [state[@"queued"] unsignedLongValue], [state[@"total"] unsignedLongValue],
                         [state[@"failed"] unsignedLongValue],
                         [state[@"remaining"] unsignedLongValue]];
    if ([state[@"skipped"] unsignedIntegerValue])
        counts = [counts
            stringByAppendingFormat:@"\n%@",
                                    [NSString
                                        stringWithFormat:GSL(@"Already uploaded or in the queue: "
                                                             @"%lu"),
                                                         [state[@"skipped"] unsignedLongValue]]];
    NSString *reason = state[@"stopReason"], *help = nil;
    if ([state[@"active"] boolValue] && [state[@"waiting"] boolValue])
        help = GSL(@"Waiting for uploads to catch up before preparing more, so the queue does "
                   @"not fill this iPhone's storage. Keep the app open.");
    else if ([state[@"active"] boolValue] && [state[@"retrying"] unsignedIntegerValue])
        help = [NSString stringWithFormat:GSL(@"Trying again to download %lu items from iCloud. "
                                              @"Keep the app open."),
                                          [state[@"retrying"] unsignedLongValue]];
    else if ([state[@"active"] boolValue] && [state[@"stage"] isEqual:@"retrying_network"])
        help = GSL(@"Lost the connection to the server. Trying again… Keep the app open.");
    else if ([state[@"active"] boolValue] && ([state[@"stage"] isEqual:@"fetching"] ||
                                              [state[@"stage"] isEqual:@"retrying_download"]))
        help =
            state[@"download"]
                ? [NSString stringWithFormat:GSL(@"Downloading… %ld%%. Keep the app open."),
                                             (long)lround(100 * [state[@"download"] doubleValue])]
                : [NSString
                      stringWithFormat:GSL(@"Downloading… %@. Keep the app open."),
                                       [NSByteCountFormatter
                                           stringFromByteCount:[state[@"downloadBytes"]
                                                                   longLongValue]
                                                    countStyle:NSByteCountFormatterCountStyleFile]];
    else if ([state[@"active"] boolValue] && [state[@"stage"] isEqual:@"downloading"])
        help =
            [NSString stringWithFormat:GSL(@"Downloading from iCloud… %ld%%. Keep the app open."),
                                       (long)lround(100 * [state[@"download"] doubleValue])];
    else if ([state[@"active"] boolValue])
        help = GSL(@"Preparing originals. Keep the app open.");
    else if ([reason isEqual:@"account_changed"])
        help = GSL(@"Preparation stopped because the account changed. Reconnect and select the "
                   @"remaining items.");
    else if ([reason isEqual:@"local_storage"])
        help = GSL(@"Preparation stopped: not enough free space on this iPhone. Pixel keeps a "
                   @"copy of each file until it is uploaded. Free up space, then select the "
                   @"remaining items.");
    else if ([reason isEqual:@"remote_auth"])
        help = GSL(@"Preparation stopped: the server refused the user name or password, or its "
                   @"certificate. Edit the server in Network servers, then select the remaining "
                   @"items.");
    else if ([reason isEqual:@"remote_unavailable"])
        help = GSL(@"Preparation stopped: could not reach the server. Check that this iPhone is on "
                   @"the same network (for a server at home, allow Local Network for LiveContainer "
                   @"in iOS Settings > Privacy & Security > Local Network), then select the "
                   @"remaining items.");
    else if ([reason isEqual:@"queue_rejected"] || [reason isEqual:@"service_unavailable"]) {
        help = GSL(@"Preparation stopped. Check the connection, free space and queue, then select "
                   @"the remaining items.");
        // A short code for support: the failed step and the queue's reason word.
        if (state[@"rejectStep"] || state[@"rejectReason"])
            help = [help stringByAppendingFormat:@" (%@ %@%@%@)", GSL(@"Code:"),
                                                 state[@"rejectStep"] ?: @"-",
                                                 state[@"rejectReason"] ? @"/" : @"",
                                                 state[@"rejectReason"] ?: @""];
    } else if (reason)
        help = GSL(@"Preparation stopped. Items already queued are kept.");
    else if (![state[@"failed"] unsignedIntegerValue])
        help = GS_QUEUED_HELP;
    else {
        // Say which items were left out: empty files and refused items need no retry.
        NSDictionary *codes = [state[@"failureCodes"] isKindOfClass:NSDictionary.class]
                                  ? state[@"failureCodes"]
                                  : @{};
        NSUInteger empty = [codes[@"empty_file"] unsignedIntegerValue],
                   refused = [codes[@"invalid_request"] unsignedIntegerValue],
                   icloud = [codes[@"icloud_download"] unsignedIntegerValue],
                   notMedia = [codes[@"not_media"] unsignedIntegerValue] +
                              [codes[@"unsupported_link"] unsignedIntegerValue],
                   linkPrivate = [codes[@"link_private"] unsignedIntegerValue],
                   notFound = [codes[@"remote_not_found"] unsignedIntegerValue],
                   download = [codes[@"download_failed"] unsignedIntegerValue],
                   failed = [state[@"failed"] unsignedIntegerValue];
        NSMutableArray *parts = [NSMutableArray array];
        if (notMedia)
            [parts addObject:[NSString stringWithFormat:GSL(@"%lu links did not lead to a photo or "
                                                            @"video (for example a web page, album "
                                                            @"or folder). Use a direct link to the "
                                                            @"file."),
                                                        (unsigned long)notMedia]];
        if (linkPrivate)
            [parts addObject:[NSString stringWithFormat:GSL(@"%lu links need a sign-in or are not "
                                                            @"shared publicly."),
                                                        (unsigned long)linkPrivate]];
        if (notFound)
            [parts addObject:[NSString stringWithFormat:GSL(@"%lu items were not found (deleted "
                                                            @"or moved)."),
                                                        (unsigned long)notFound]];
        if (download)
            [parts addObject:[NSString stringWithFormat:GSL(@"%lu downloads failed. Check the "
                                                            @"connection and try them again."),
                                                        (unsigned long)download]];
        if (icloud)
            [parts addObject:[NSString stringWithFormat:GSL(@"%lu items could not be downloaded "
                                                            @"from iCloud, even after a retry. "
                                                            @"Check the connection, open them in "
                                                            @"the Photos app to download them, "
                                                            @"then select them again."),
                                                        (unsigned long)icloud]];
        if (empty)
            [parts addObject:[NSString stringWithFormat:GSL(@"Skipped %lu empty (0 KB) files: "
                                                            @"Google Photos cannot store them."),
                                                        (unsigned long)empty]];
        if (refused)
            [parts addObject:[NSString stringWithFormat:GSL(@"The queue refused %lu items (Code: "
                                                            @"invalid request)."),
                                                        (unsigned long)refused]];
        if (failed > empty + refused + icloud + notMedia + linkPrivate + notFound + download ||
            !parts.count)
            [parts addObject:GSL(@"Some originals could not be read. Check photo access and "
                                 @"iCloud downloads, then retry the selection.")];
        help = [parts componentsJoinedByString:@" "];
    }
    // A stopped upload from a server, links or Files continues from Resume upload.
    if (![state[@"active"] boolValue] && [state[@"resumable"] boolValue] &&
        (reason || [state[@"failed"] unsignedIntegerValue]) && [self stoppedBatch])
        help = [help stringByAppendingFormat:@" %@", GSL(@"Tap Resume upload to continue where it "
                                                         @"stopped.")];
    return [NSString stringWithFormat:@"%@\n%@", counts, help];
}
#pragma mark - Resume upload
- (void)chooseResume {
    NSDictionary *stopped = [self stoppedBatch];
    if (!stopped)
        return;
    UIAlertController *sheet = [UIAlertController
        alertControllerWithTitle:GSL(@"Resume upload")
                         message:[NSString stringWithFormat:GSL(@"%@ · %lu of %lu left"),
                                                            stopped[@"title"],
                                                            [stopped[@"left"] unsignedLongValue],
                                                            [stopped[@"total"] unsignedLongValue]]
                  preferredStyle:UIAlertControllerStyleActionSheet];
    [sheet addAction:[UIAlertAction actionWithTitle:GSL(@"Resume")
                                              style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction *action) {
                                                [self resumeStoppedBatch];
                                            }]];
    [sheet addAction:[UIAlertAction actionWithTitle:GSL(@"Discard")
                                              style:UIAlertActionStyleDestructive
                                            handler:^(UIAlertAction *action) {
                                                GSDiscardStoppedBatch();
                                                [self reloadTablePreservingPosition];
                                            }]];
    [sheet addAction:[UIAlertAction actionWithTitle:GSL(@"Cancel")
                                              style:UIAlertActionStyleCancel
                                            handler:nil]];
    [self sheet:sheet];
}
// Continues the stopped upload: its items again, skipping those already uploaded or queued.
- (void)resumeStoppedBatch {
    if (self.busy || [GSBatchImportSnapshot()[@"active"] boolValue]) {
        [self message:GSL(@"Wait for the operation to finish, then retry.")];
        return;
    }
    if (![self stoppedBatch])
        return;
    self.busy = YES;
    [self message:GSL(@"Reading the selected files…")];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSString *why = nil;
        GSBatchPlan *plan = GSLoadStoppedBatch(&why);
        dispatch_async(dispatch_get_main_queue(), ^{
            self.busy = NO;
            if (!plan) {
                [self message:[why isEqual:@"server_removed"]
                                  ? GSL(@"The server of this upload was removed from Network "
                                        @"servers. Add it again and upload the folder; files "
                                        @"already uploaded are skipped.")
                              : [why isEqual:@"files_unavailable"]
                                  ? GSL(@"Pixel can no longer open these files. Choose the same "
                                        @"files or folder again in Files; files already uploaded "
                                        @"are skipped.")
                                  : GSL(@"Could not read the stopped upload. Choose the items "
                                        @"again; files already uploaded are skipped.")];
                return;
            }
            self.scopedURLs = plan.roots;
            NSArray *items = plan.items;
            [self startImportCount:items.count
                            source:@"share"
                            assets:NO
                          provider:^id(NSUInteger index) {
                              return items[index];
                          }
                              plan:plan];
        });
    });
}
// An upload iOS stopped when the app left the foreground continues once it is back
// (once for each stop).
- (void)resumeAfterBackground {
    static NSDictionary *tried;
    NSDictionary *batch = GSBatchImportSnapshot();
    if (batch == tried || ![batch[@"stopReason"] isEqual:@"background_expired"] ||
        ![batch[@"resumable"] boolValue] || self.busy || ![self stoppedBatch])
        return;
    tried = batch;
    [self resumeStoppedBatch];
}
#pragma mark - Files (folders included)
- (void)chooseFiles {
    if (![self.accounts[@"selected"] length]) {
        [self message:GS_ACCOUNT_HELP];
        return;
    }
    UIDocumentPickerViewController *picker = [[UIDocumentPickerViewController alloc]
        initForOpeningContentTypes:@[ UTTypeImage, UTTypeMovie, UTTypeFolder ]
                            asCopy:NO];
    picker.allowsMultipleSelection = YES;
    picker.delegate = self;
    [self presentViewController:picker animated:YES completion:nil];
}
// Google Photos accepts photos and videos; other files in a folder are skipped.
static BOOL GSIsMediaFile(NSURL *url) {
    return GSIsMediaFileName(url.lastPathComponent);
}
static const NSUInteger GSMaxFolderFiles = 20000;
- (void)documentPicker:(UIDocumentPickerViewController *)controller
    didPickDocumentsAtURLs:(NSArray<NSURL *> *)urls {
    NSMutableArray<NSURL *> *scoped = [NSMutableArray array];
    for (NSURL *url in urls)
        if ([url startAccessingSecurityScopedResource])
            [scoped addObject:url];
    self.busy = YES;
    [self message:GSL(@"Reading the selected files…")];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSMutableArray<NSURL *> *files = [NSMutableArray array];
        NSMutableArray<NSURL *> *sidecars = [NSMutableArray array];
        NSUInteger skipped = 0;
        for (NSURL *url in urls) {
            NSNumber *directory = nil;
            [url getResourceValue:&directory forKey:NSURLIsDirectoryKey error:nil];
            if (!directory.boolValue) {
                if (GSIsSidecarFile(url))
                    [sidecars addObject:url];
                else if (GSIsMediaFile(url))
                    [files addObject:url];
                else
                    skipped++;
                continue;
            }
            NSDirectoryEnumerator *items = [NSFileManager.defaultManager
                           enumeratorAtURL:url
                includingPropertiesForKeys:@[ NSURLIsRegularFileKey ]
                                   options:NSDirectoryEnumerationSkipsHiddenFiles |
                                           NSDirectoryEnumerationSkipsPackageDescendants
                              errorHandler:nil];
            for (NSURL *item in items) {
                @autoreleasepool {
                    NSNumber *regular = nil;
                    [item getResourceValue:&regular forKey:NSURLIsRegularFileKey error:nil];
                    if (!regular.boolValue)
                        continue;
                    if (GSIsSidecarFile(item)) {
                        if (sidecars.count < GSMaxFolderFiles)
                            [sidecars addObject:item];
                        continue;
                    }
                    if (GSIsMediaFile(item) && files.count < GSMaxFolderFiles)
                        [files addObject:item];
                    else
                        skipped++;
                }
            }
        }
        [files sortUsingComparator:^NSComparisonResult(NSURL *a, NSURL *b) {
            return [a.path localizedStandardCompare:b.path];
        }];
        // A still and its video ("IMG_1.HEIC" + "IMG_1.MOV") upload as one Live Photo when
        // the queue confirms they belong together (the same check the upload makes). XMP
        // sidecars give files their capture date.
        NSUInteger livePhotos = 0, dated = 0;
        NSArray<GSFileItem *> *grouped = GSGroupFiles(
            files, sidecars,
            ^BOOL(NSURL *still, NSURL *video) {
                NSDictionary *reply = GSRequest(
                    @{@"op" : @"live_pair",
                      @"paths" : @[ still.path, video.path ]},
                    nil);
                return [reply[@"live"] boolValue];
            },
            &livePhotos, &dated);
        // What Pixel already has: uploaded or queued files are left out; files it has no
        // record of can be checked with Google first.
        NSMutableArray *remaining = [grouped mutableCopy], *checkable = [NSMutableArray array];
        NSString *account =
            grouped.count ? GSRequest(@{@"op" : @"accounts"}, nil)[@"selected"] : nil;
        NSArray<NSString *> *states = [account isKindOfClass:NSString.class] && account.length
                                          ? GSFileStatesForItems(grouped, account)
                                          : nil;
        if (states.count == grouped.count) {
            [remaining removeAllObjects];
            for (NSUInteger i = 0; i < grouped.count; i++) {
                if (![states[i] isEqual:@"uploaded"] && ![states[i] isEqual:@"queued"])
                    [remaining addObject:grouped[i]];
                if ([states[i] isEqual:@""] || [states[i] isEqual:@"failed"])
                    [checkable addObject:grouped[i]];
            }
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            self.busy = NO;
            if (!grouped.count) {
                for (NSURL *url in scoped)
                    [url stopAccessingSecurityScopedResource];
                [self message:GSL(@"No photos or videos were found in the selection.")];
                return;
            }
            if (skipped)
                NSLog(@"[Pixel] Files: %lu items skipped (not photos or videos)",
                      (unsigned long)skipped);
            if (livePhotos || dated)
                NSLog(@"[Pixel] Files: %lu Live Photos paired, %lu dates from sidecars",
                      (unsigned long)livePhotos, (unsigned long)dated);
            self.scopedURLs = scoped;
            NSUInteger have = grouped.count - remaining.count;
            if (!have && !checkable.count) {
                [self uploadFiles:remaining roots:urls];
                return;
            }
            [self confirmFiles:remaining
                     checkable:checkable
                          have:have
                         total:grouped.count
                         roots:urls
                       summary:nil];
        });
    });
}
// Queues Files items, saved with the picked roots so the upload can resume.
- (void)uploadFiles:(NSArray *)items roots:(NSArray<NSURL *> *)roots {
    NSArray *selection = [items copy];
    [self startImportCount:selection.count
                    source:@"files"
                    assets:NO
                  provider:^id(NSUInteger index) {
                      return selection[index];
                  }
                      plan:[GSBatchPlan planWithItems:selection title:GSL(@"Files") roots:roots]];
}
// Stops access to the picked files when their upload is not started.
- (void)releaseScopedURLs {
    for (NSURL *url in self.scopedURLs)
        [url stopAccessingSecurityScopedResource];
    self.scopedURLs = nil;
}
// Files picked: what Pixel already has, then Upload, Check with Google… or Cancel.
// summary: the result of a Check with Google, shown above.
- (void)confirmFiles:(NSArray *)remaining
           checkable:(NSArray *)checkable
                have:(NSUInteger)have
               total:(NSUInteger)total
               roots:(NSArray<NSURL *> *)roots
             summary:(NSString *)summary {
    NSMutableString *message = [NSMutableString
        stringWithFormat:GSL(@"%lu photos and videos from Files."), (unsigned long)total];
    if (summary.length)
        [message appendFormat:@"\n\n%@\n", summary];
    if (have && remaining.count)
        [message appendFormat:@" %@", [NSString stringWithFormat:GSL(@"%lu are already "
                                                                     @"uploaded or in the "
                                                                     @"queue and are "
                                                                     @"skipped."),
                                                                 (unsigned long)have]];
    else if (have)
        [message appendFormat:@" %@", [NSString stringWithFormat:GSL(@"All %lu are already "
                                                                     @"uploaded or in the "
                                                                     @"queue."),
                                                                 (unsigned long)have]];
    UIAlertController *confirm =
        [UIAlertController alertControllerWithTitle:GSL(@"Upload with Pixel")
                                            message:message
                                     preferredStyle:UIAlertControllerStyleAlert];
    __weak GSPanel *weak = self;
    if (!remaining.count) {
        [confirm addAction:[UIAlertAction actionWithTitle:GSL(@"OK")
                                                    style:UIAlertActionStyleCancel
                                                  handler:^(UIAlertAction *action) {
                                                      [weak releaseScopedURLs];
                                                  }]];
        [self presentViewController:confirm animated:YES completion:nil];
        return;
    }
    if (checkable.count)
        [confirm addAction:[UIAlertAction actionWithTitle:GSL(@"Check with Google…")
                                                    style:UIAlertActionStyleDefault
                                                  handler:^(UIAlertAction *action) {
                                                      [weak checkFiles:checkable
                                                             remaining:remaining
                                                                  have:have
                                                                 total:total
                                                                 roots:roots];
                                                  }]];
    [confirm addAction:[UIAlertAction actionWithTitle:GSL(@"Cancel")
                                                style:UIAlertActionStyleCancel
                                              handler:^(UIAlertAction *action) {
                                                  [weak releaseScopedURLs];
                                              }]];
    [confirm addAction:[UIAlertAction actionWithTitle:GSL(@"Upload")
                                                style:UIAlertActionStyleDefault
                                              handler:^(UIAlertAction *action) {
                                                  [weak uploadFiles:remaining roots:roots];
                                              }]];
    [self presentViewController:confirm animated:YES completion:nil];
}
static NSString *GSFilesCheckLine(NSDictionary *counts, NSUInteger total) {
    NSUInteger checked = [counts[@"checked"] unsignedIntegerValue],
               found = [counts[@"found"] unsignedIntegerValue],
               failed = [counts[@"failed"] unsignedIntegerValue];
    return [NSString
        stringWithFormat:GSL(@"Checked %lu of %lu · In Google Photos %lu · Not found %lu · Could "
                             @"not check %lu"),
                         (unsigned long)(checked + failed), (unsigned long)total,
                         (unsigned long)found, (unsigned long)(checked - found),
                         (unsigned long)failed];
}
// Check with Google for Files items, with its progress in an alert that can stop it;
// then the upload question again, without the files Google has.
- (void)checkFiles:(NSArray *)checkable
         remaining:(NSArray *)remaining
              have:(NSUInteger)have
             total:(NSUInteger)total
             roots:(NSArray<NSURL *> *)roots {
    __weak GSPanel *weak = self;
    UIAlertController *ask = [UIAlertController
        alertControllerWithTitle:GSL(@"Check with Google")
                         message:[NSString
                                     stringWithFormat:GSL(@"Pixel reads each of these %lu files on "
                                                          @"this iPhone and looks it up in Google "
                                                          @"Photos by its exact contents. Nothing "
                                                          @"is uploaded. Files found count as "
                                                          @"uploaded and are skipped. Keep the app "
                                                          @"open."),
                                                      (unsigned long)checkable.count]
                  preferredStyle:UIAlertControllerStyleAlert];
    [ask addAction:[UIAlertAction actionWithTitle:GSL(@"Cancel")
                                            style:UIAlertActionStyleCancel
                                          handler:^(UIAlertAction *action) {
                                              [weak confirmFiles:remaining
                                                       checkable:checkable
                                                            have:have
                                                           total:total
                                                           roots:roots
                                                         summary:nil];
                                          }]];
    [ask addAction:[UIAlertAction actionWithTitle:GSL(@"Check with Google")
                                            style:UIAlertActionStyleDefault
                                          handler:^(UIAlertAction *action) {
                                              [weak runFilesCheck:checkable
                                                        remaining:remaining
                                                             have:have
                                                            total:total
                                                            roots:roots];
                                          }]];
    [self presentViewController:ask animated:YES completion:nil];
}
- (void)runFilesCheck:(NSArray *)checkable
            remaining:(NSArray *)remaining
                 have:(NSUInteger)have
                total:(NSUInteger)total
                roots:(NSArray<NSURL *> *)roots {
    NSUInteger count = checkable.count;
    UIAlertController *progress =
        [UIAlertController alertControllerWithTitle:GSL(@"Check with Google")
                                            message:GSFilesCheckLine(@{}, count)
                                     preferredStyle:UIAlertControllerStyleAlert];
    // Read by the check's workers: set on main when Stop checking is tapped.
    NSMutableDictionary *flag = [NSMutableDictionary dictionary];
    [progress addAction:[UIAlertAction actionWithTitle:GSL(@"Stop checking")
                                                 style:UIAlertActionStyleCancel
                                               handler:^(UIAlertAction *action) {
                                                   @synchronized(flag) {
                                                       flag[@"stop"] = @YES;
                                                   }
                                               }]];
    self.busy = YES;
    GSKeepAwakeHold(YES); // Large folders take minutes: the screen stays on meanwhile.
    [self presentViewController:progress animated:YES completion:nil];
    __weak GSPanel *weak = self;
    __weak UIAlertController *weakProgress = progress;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSString *account = GSRequest(@{@"op" : @"accounts"}, nil)[@"selected"];
        NSDictionary *result =
            [account isKindOfClass:NSString.class] && account.length
                ? GSCheckFilesWithGoogle(
                      checkable, account,
                      ^(NSDictionary *counts) {
                          NSString *line = GSFilesCheckLine(counts, count);
                          dispatch_async(dispatch_get_main_queue(), ^{
                              weakProgress.message = line;
                          });
                      },
                      ^BOOL {
                          @synchronized(flag) {
                              return [flag[@"stop"] boolValue];
                          }
                      })
                : @{@"checked" : @0,
                    @"found" : @0,
                    @"failed" : @0,
                    @"stop" : @"operation_failed"};
        dispatch_async(dispatch_get_main_queue(), ^{
            GSKeepAwakeHold(NO);
            GSPanel *panel = weak;
            if (!panel)
                return;
            panel.busy = NO;
            // Files Google has are left out of the upload.
            NSIndexSet *found = result[@"indexes"];
            NSMutableSet *inGoogle = [NSMutableSet set];
            [found enumerateIndexesUsingBlock:^(NSUInteger i, BOOL *stop) {
                [inGoogle addObject:checkable[i]];
            }];
            NSMutableArray *left = [NSMutableArray array], *unchecked = [NSMutableArray array];
            for (id item in remaining)
                if (![inGoogle containsObject:item])
                    [left addObject:item];
            NSString *stop = result[@"stop"];
            NSMutableString *summary = [GSFilesCheckLine(result, count) mutableCopy];
            if ([stop isKindOfClass:NSString.class] && ![stop isEqual:@"cancelled"])
                [summary appendFormat:@"\n%@", GSL(@"Google Photos did not answer. Check the "
                                                   @"connection and the signed-in account, then "
                                                   @"try again.")];
            else if (found.count)
                [summary appendFormat:@"\n%@", GSL(@"Files found in Google Photos count as "
                                                   @"uploaded and are skipped.")];
            // Stopped early: the files not found so far can be checked again.
            if ([stop isKindOfClass:NSString.class])
                for (id item in checkable)
                    if (![inGoogle containsObject:item])
                        [unchecked addObject:item];
            void (^ask)(void) = ^{
                [weak confirmFiles:left
                         checkable:unchecked
                              have:have + inGoogle.count
                             total:total
                             roots:roots
                           summary:summary];
            };
            if (weakProgress.presentingViewController && !weakProgress.beingDismissed)
                [weakProgress dismissViewControllerAnimated:YES
                                                 completion:^{
                                                     [weak whenNothingPresented:ask];
                                                 }];
            else
                [panel whenNothingPresented:ask]; // Stop checking may still be closing it.
        });
    });
}
// Runs block once no alert is on screen (or after about 3 s).
- (void)whenNothingPresented:(void (^)(void))block {
    __block NSUInteger tries = 0;
    __weak GSPanel *weak = self;
    __block void (^attempt)(void);
    void (^run)(void) = ^{
        GSPanel *panel = weak;
        if (!panel) {
            attempt = nil; // Ends the block's reference to itself.
            return;
        }
        if (panel.presentedViewController && tries++ < 30) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC / 10),
                           dispatch_get_main_queue(), attempt);
            return;
        }
        attempt = nil;
        block();
    };
    attempt = run;
    run();
}
- (void)documentPickerWasCancelled:(UIDocumentPickerViewController *)controller {
}
#pragma mark - Links and network servers
- (void)chooseNetwork:(BOOL)servers {
    if (![self.accounts[@"selected"] length]) {
        [self message:GS_ACCOUNT_HELP];
        return;
    }
    __weak GSPanel *weak = self;
    GSRemoteUpload upload = ^(NSArray<GSRemoteItem *> *items, NSString *title) {
        GSPanel *panel = weak;
        if (!panel || !items.count)
            return;
        // Back to Uploads, where the batch shows its progress.
        if (panel.navigationController.topViewController != panel)
            [panel.navigationController popToViewController:panel animated:YES];
        NSArray *selection = [items copy];
        [panel startImportCount:selection.count
                         source:@"share"
                         assets:NO
                       provider:^id(NSUInteger index) {
                           return selection[index];
                       }
                           plan:[GSBatchPlan planWithItems:selection title:title roots:nil]];
    };
    if (servers) {
        [self.navigationController
            pushViewController:[[GSServersController alloc] initWithUpload:upload]
                      animated:YES];
        return;
    }
    UINavigationController *navigation = [[UINavigationController alloc]
        initWithRootViewController:[[GSLinksController alloc] initWithUpload:upload]];
    [self presentViewController:navigation animated:YES completion:nil];
}
#if GS_JAILED
#pragma mark - Check for updates
// Updater results are pop-ups: the status line is replaced by the next refresh.
- (void)updaterAlert:(NSString *)title message:(NSString *)message {
    UIAlertController *alert =
        [UIAlertController alertControllerWithTitle:title
                                            message:message
                                     preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:GSL(@"OK")
                                              style:UIAlertActionStyleCancel
                                            handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}
- (void)checkForUpdates {
    if (self.checkingUpdate)
        return;
    if (GSUpdaterInstalledPendingRestart()) {
        [self showRestartPrompt];
        return;
    }
    self.checkingUpdate = YES;
    [self reloadTablePreservingPosition];
    GSUpdaterCheck(^(NSDictionary *release, NSError *error) {
        self.checkingUpdate = NO;
        [self reloadTablePreservingPosition];
        if (error) {
            [self updaterAlert:GSL(@"Check for updates")
                       message:[NSString stringWithFormat:GSL(@"Could not check for updates: %@"),
                                                          error.localizedDescription]];
            return;
        }
        if (![release[@"available"] boolValue]) {
            [self updaterAlert:GSL(@"Up to date")
                       message:[NSString stringWithFormat:GSL(@"You have the latest version (%@)."),
                                                          GSUpdaterCurrentVersion()]];
            return;
        }
        [self offerUpdate:release];
    });
}
- (void)offerUpdate:(NSDictionary *)release {
    NSString *commit = release[@"commit"];
    NSDate *date = [NSDate dateWithTimeIntervalSince1970:[release[@"commitTime"] doubleValue]];
    NSString *when = [NSDateFormatter localizedStringFromDate:date
                                                    dateStyle:NSDateFormatterMediumStyle
                                                    timeStyle:NSDateFormatterShortStyle];
    NSString *size = [NSByteCountFormatter stringFromByteCount:[release[@"sizeBytes"] longLongValue]
                                                    countStyle:NSByteCountFormatterCountStyleFile];
    BOOL replaceable = GSUpdaterReplaceablePath() != nil;
    NSString *body =
        [NSString stringWithFormat:GSL(@"New version: %@ · %@ (%@)\nThis version: %@"),
                                   commit.length > 7 ? [commit substringToIndex:7] : commit, when,
                                   size, GSUpdaterCurrentVersion()];
    if (!replaceable)
        body = [body
            stringByAppendingFormat:@"\n\n%@", GSL(@"This copy cannot update itself. Download the "
                                                   @"new version from the release page.")];
    UIAlertController *alert =
        [UIAlertController alertControllerWithTitle:GSL(@"Update available")
                                            message:body
                                     preferredStyle:UIAlertControllerStyleAlert];
    if (replaceable)
        [alert addAction:[UIAlertAction actionWithTitle:GSL(@"Update")
                                                  style:UIAlertActionStyleDefault
                                                handler:^(UIAlertAction *action) {
                                                    [self installUpdate:release];
                                                }]];
    [alert addAction:[UIAlertAction actionWithTitle:GSL(@"Release page")
                                              style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction *action) {
                                                [UIApplication.sharedApplication
                                                              openURL:GSUpdaterReleasePage()
                                                              options:@{}
                                                    completionHandler:nil];
                                            }]];
    [alert addAction:[UIAlertAction actionWithTitle:GSL(@"Later")
                                              style:UIAlertActionStyleCancel
                                            handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}
- (void)installUpdate:(NSDictionary *)release {
    UIAlertController *progress =
        [UIAlertController alertControllerWithTitle:GSL(@"Downloading update…")
                                            message:@"0%"
                                     preferredStyle:UIAlertControllerStyleAlert];
    [self presentViewController:progress animated:YES completion:nil];
    self.checkingUpdate = YES;
    GSUpdaterInstall(
        release,
        ^(double fraction) {
            progress.message = [NSString stringWithFormat:@"%.0f%%", fraction * 100];
        },
        ^(NSError *error) {
            self.checkingUpdate = NO;
            [progress
                dismissViewControllerAnimated:YES
                                   completion:^{
                                       [self reloadTablePreservingPosition];
                                       if (error) {
                                           [self updaterAlert:GSL(@"Check for updates")
                                                      message:[NSString
                                                                  stringWithFormat:
                                                                      GSL(@"Update failed: %@"),
                                                                      error.localizedDescription]];
                                           return;
                                       }
                                       [self showRestartPrompt];
                                   }];
        });
}
- (void)showRestartPrompt {
    UIAlertController *alert = [UIAlertController
        alertControllerWithTitle:GSL(@"Update installed")
                         message:GSL(@"Close Google Photos completely and open it again from "
                                     @"LiveContainer to use the new version. Pending uploads "
                                     @"resume after the restart.")
                  preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:GSL(@"Later")
                                              style:UIAlertActionStyleCancel
                                            handler:nil]];
    [alert addAction:[UIAlertAction
                         actionWithTitle:GSL(@"Close Google Photos")
                                   style:UIAlertActionStyleDestructive
                                 handler:^(UIAlertAction *action) {
                                     // There is no API to relaunch an app; close it
                                     // so the next launch loads the new tweak.
                                     UIApplication *app = UIApplication.sharedApplication;
                                     SEL suspend = NSSelectorFromString(@"suspend");
                                     if ([app respondsToSelector:suspend])
                                         ((void (*)(id, SEL))[app methodForSelector:suspend])(
                                             app, suspend);
                                     dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                                                  (int64_t)(0.6 * NSEC_PER_SEC)),
                                                    dispatch_get_main_queue(), ^{
                                                        exit(0);
                                                    });
                                 }]];
    [self presentViewController:alert animated:YES completion:nil];
}
#endif
- (void)importAssets:(NSArray<PHAsset *> *)assets {
    NSArray *selection = [assets copy];
    [self startImportCount:selection.count
                    source:@"share"
                    assets:YES
                  provider:^id(NSUInteger index) {
                      return selection[index];
                  }];
}
- (void)importURLs:(NSArray<NSURL *> *)urls {
    NSArray *selection = [urls copy];
    [self startImportCount:selection.count
                    source:@"share"
                    assets:NO
                  provider:^id(NSUInteger index) {
                      return selection[index];
                  }];
}
- (void)startImportCount:(NSUInteger)count
                  source:(NSString *)source
                  assets:(BOOL)assets
                provider:(GSBatchItemProvider)provider {
    [self startImportCount:count source:source assets:assets provider:provider plan:nil];
}
// plan: the same items saved, so the batch can resume (Resume upload).
- (void)startImportCount:(NSUInteger)count
                  source:(NSString *)source
                  assets:(BOOL)assets
                provider:(GSBatchItemProvider)provider
                    plan:(GSBatchPlan *)plan {
    if (!count || self.busy || [GSBatchImportSnapshot()[@"active"] boolValue] ||
        ![self.accounts[@"selected"] length] ||
        (GSIsGooglePhotos() && ![GSNativeAccountSummary()[@"identifier"] length])) {
        for (NSURL *url in self.scopedURLs)
            [url stopAccessingSecurityScopedResource];
        self.scopedURLs = nil;
    }
    if (!count)
        return;
    if (self.busy || [GSBatchImportSnapshot()[@"active"] boolValue]) {
        [self message:GSL(@"Wait for the operation to finish, then retry.")];
        return;
    }
    NSString *account = self.accounts[@"selected"],
             *identity = GSNativeAccountSummary()[@"identifier"];
    if (!account.length || (GSIsGooglePhotos() && !identity.length)) {
        [self message:GS_ACCOUNT_HELP];
        return;
    }
    self.stateGeneration++;
    self.busy = YES;
    __weak GSPanel *weak = self;
    NSArray<NSURL *> *scoped = self.scopedURLs;
    self.scopedURLs = nil;
    void (^release)(void) = ^{
        for (NSURL *url in scoped)
            [url stopAccessingSecurityScopedResource];
    };
    __block UIBackgroundTaskIdentifier task = UIBackgroundTaskInvalid;
    task = [UIApplication.sharedApplication beginBackgroundTaskWithExpirationHandler:^{
        GSStopBatchImport(YES);
        if (task != UIBackgroundTaskInvalid) {
            [UIApplication.sharedApplication endBackgroundTask:task];
            task = UIBackgroundTaskInvalid;
        }
    }];
    BOOL started = GSStartBatchImportWithOptions(
        count, source, assets, provider, account, identity, plan ? @{@"plan" : plan} : nil,
        ^(NSDictionary *state) {
            [weak message:[weak batchStatus:state]];
        },
        ^(NSDictionary *state) {
            if (task != UIBackgroundTaskInvalid) {
                [UIApplication.sharedApplication endBackgroundTask:task];
                task = UIBackgroundTaskInvalid;
            }
            release();
            weak.busy = NO;
            [weak message:[weak batchStatus:state]];
            // iOS can suspend the app before the stop is handled; the batch then ends
            // after the app is back.
            if (UIApplication.sharedApplication.applicationState == UIApplicationStateActive)
                [weak resumeAfterBackground];
        });
    if (!started) {
        release();
        self.busy = NO;
        if (task != UIBackgroundTaskInvalid)
            [UIApplication.sharedApplication endBackgroundTask:task];
        [self message:GSL(@"Wait for the operation to finish, then retry.")];
    } else
        [self message:[self batchStatus:GSBatchImportSnapshot()]];
}
@end

UIBarButtonItem *GSPanelDoneButton(UIViewController *controller) {
    UIViewController *root = controller.navigationController.viewControllers.firstObject;
    if (![root isKindOfClass:GSPanel.class])
        return nil;
    return [[UIBarButtonItem alloc] initWithTitle:GSL(@"Done")
                                            style:UIBarButtonItemStyleDone
                                           target:root
                                           action:@selector(closeAll)];
}
void GSPresent(UIViewController *host) {
    if (!host)
        return;
    GSPanel *panel = [[GSPanel alloc] initWithStyle:UITableViewStyleInsetGrouped];
    UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:panel];
    [host presentViewController:nav animated:YES completion:nil];
}
static UIViewController *GSTopPresenter(UIViewController *hint) {
    UIViewController *host = hint;
    if (![host isKindOfClass:UIViewController.class] || !host.viewIfLoaded.window ||
        host.isBeingDismissed) {
        host = nil;
        for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
            if (scene.activationState != UISceneActivationStateForegroundActive ||
                ![scene isKindOfClass:UIWindowScene.class])
                continue;
            for (UIWindow *window in ((UIWindowScene *)scene).windows)
                if (window.isKeyWindow && window.windowLevel == UIWindowLevelNormal)
                    host = window.rootViewController;
        }
    }
    while (host.presentedViewController && !host.presentedViewController.isBeingDismissed)
        host = host.presentedViewController;
    return host;
}
void GSPresentSettings(UIViewController *hint) {
    dispatch_async(dispatch_get_main_queue(), ^{
        UIViewController *host = GSTopPresenter(hint);
        UIViewController *visible = [host isKindOfClass:UINavigationController.class]
                                        ? ((UINavigationController *)host).topViewController
                                        : host;
        if (!host || [visible isKindOfClass:GSPanel.class])
            return; // Repeated taps never stack settings.
        id<UIViewControllerTransitionCoordinator> transition = host.transitionCoordinator;
        if (transition && transition.isAnimated) {
            BOOL queued = [transition
                animateAlongsideTransition:nil
                                completion:^(
                                    id<UIViewControllerTransitionCoordinatorContext> context) {
                                    GSPresentSettings(nil);
                                }];
            if (queued)
                return;
        }
        GSPanel *panel = [[GSPanel alloc] initWithStyle:UITableViewStyleInsetGrouped];
        panel.settingsMode = YES;
        UINavigationController *nav =
            [[UINavigationController alloc] initWithRootViewController:panel];
        nav.modalPresentationStyle = UIModalPresentationPageSheet;
        [host presentViewController:nav animated:YES completion:nil];
    });
}
@interface GSLauncher : NSObject
+ (void)open:(UIButton *)button;
@end
@implementation GSLauncher
+ (void)open:(UIButton *)button {
    UIViewController *host = button.window.rootViewController;
    while (host.presentedViewController)
        host = host.presentedViewController;
    GSPresent(host);
}
@end
static char GSLauncherKey;
void GSInstallButton(UIWindow *window) {
    if (GSIsGooglePhotos())
        return;
    if (window.windowLevel != UIWindowLevelNormal || !window.rootViewController ||
        objc_getAssociatedObject(window, &GSLauncherKey))
        return;
    UIButton *button = [UIButton buttonWithType:UIButtonTypeSystem];
    [button setTitle:@"Pixel" forState:UIControlStateNormal];
    button.backgroundColor = UIColor.secondarySystemBackgroundColor;
    button.layer.cornerRadius = 18;
    button.accessibilityLabel = GSL(@"Open the Pixel upload queue");
    [button addTarget:GSLauncher.class
                  action:@selector(open:)
        forControlEvents:UIControlEventTouchUpInside];
    button.translatesAutoresizingMaskIntoConstraints = NO;
    [window addSubview:button];
    [NSLayoutConstraint activateConstraints:@[
        [button.trailingAnchor constraintEqualToAnchor:window.safeAreaLayoutGuide.trailingAnchor
                                              constant:-12],
        [button.bottomAnchor constraintEqualToAnchor:window.safeAreaLayoutGuide.bottomAnchor
                                            constant:-65],
        [button.widthAnchor constraintEqualToConstant:84],
        [button.heightAnchor constraintEqualToConstant:40]
    ]];
    objc_setAssociatedObject(window, &GSLauncherKey, button, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}
@interface GSUploadActivity ()
@property (nonatomic, strong) NSArray *items;
@end
@implementation GSUploadActivity
- (NSString *)activityType {
    return @"dev.tqmane.gunshot.upload";
}
- (NSString *)activityTitle {
    return GSL(@"Upload with Pixel");
}
- (UIImage *)activityImage {
    return [UIImage systemImageNamed:@"icloud.and.arrow.up"];
}
- (BOOL)canPerformWithActivityItems:(NSArray *)items {
    if (!items.count)
        return NO;
    BOOL assets = [items.firstObject isKindOfClass:PHAsset.class];
    for (id i in items)
        if (assets ? ![i isKindOfClass:PHAsset.class]
                   : !([i isKindOfClass:NSURL.class] && [i isFileURL]))
            return NO;
    return YES;
}
- (void)prepareWithActivityItems:(NSArray *)items {
    self.items = items;
}
- (UIViewController *)activityViewController {
    GSPanel *panel = [[GSPanel alloc] initWithStyle:UITableViewStyleInsetGrouped];
    panel.sharedItems = self.items;
    __weak GSUploadActivity *weak = self;
    panel.activityCompletion = ^{
        [weak activityDidFinish:YES];
    };
    // Use an explicit button so opening the activity does not upload automatically.
    panel.navigationItem.prompt = GSL(@"Tap Add to queue your selection.");
    return [[UINavigationController alloc] initWithRootViewController:panel];
}
@end
