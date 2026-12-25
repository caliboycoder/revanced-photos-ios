#import "GSLibraryTools.h"
#import "../Media/GSLibrary.h"
#import "../Media/GSBatchImport.h"
#import "../Media/GSExporter.h"
#import "../Native/GSKeepAwake.h"
#import "../Native/GSNativeAccount.h"
#import "../Shared/GSLocalization.h"
#import "../Shared/IPCProtocol.h"
#import <AVFoundation/AVFoundation.h>
#import <ImageIO/ImageIO.h>
#import <Vision/Vision.h>
#import <objc/runtime.h>

#pragma mark - Shared helpers

static const CGFloat GSThumbSide = 56;

static UIImage *GSSquare(UIImage *image) {
    CGSize size = CGSizeMake(GSThumbSide, GSThumbSide);
    UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithSize:size];
    return [renderer imageWithActions:^(UIGraphicsImageRendererContext *context) {
        [UIColor.secondarySystemFillColor setFill];
        UIRectFill(CGRectMake(0, 0, size.width, size.height));
        if (!image)
            return;
        CGFloat scale =
            MAX(size.width / MAX(image.size.width, 1), size.height / MAX(image.size.height, 1));
        CGSize drawn = CGSizeMake(image.size.width * scale, image.size.height * scale);
        [image drawInRect:CGRectMake((size.width - drawn.width) / 2,
                                     (size.height - drawn.height) / 2, drawn.width, drawn.height)];
    }];
}

static UIImage *GSPlaceholder(void) {
    static UIImage *image;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        image = GSSquare(nil);
    });
    return image;
}

// Shows the asset's thumbnail in the cell, if the cell still shows that asset.
static char GSThumbnailRequestKey;
static void GSLoadThumbnail(PHCachingImageManager *manager, PHAsset *asset, UITableViewCell *cell) {
    NSString *identifier = asset.localIdentifier;
    // Already showing this item: a table reload must not request it again.
    if (identifier && [cell.accessibilityIdentifier isEqual:identifier] && cell.imageView.image &&
        cell.imageView.image != GSPlaceholder())
        return;
    NSNumber *previous = objc_getAssociatedObject(cell, &GSThumbnailRequestKey);
    if (previous)
        [manager cancelImageRequest:(PHImageRequestID)previous.intValue];
    objc_setAssociatedObject(cell, &GSThumbnailRequestKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    cell.imageView.image = GSPlaceholder();
    if (!asset)
        return;
    cell.accessibilityIdentifier = identifier;
    PHImageRequestOptions *options = [PHImageRequestOptions new];
    options.deliveryMode = PHImageRequestOptionsDeliveryModeOpportunistic;
    options.resizeMode = PHImageRequestOptionsResizeModeFast;
    options.networkAccessAllowed = YES;
    CGFloat side = GSThumbSide * UIScreen.mainScreen.scale;
    PHImageRequestID request =
        [manager requestImageForAsset:asset
                           targetSize:CGSizeMake(side, side)
                          contentMode:PHImageContentModeAspectFill
                              options:options
                        resultHandler:^(UIImage *result, NSDictionary *info) {
                            if (!result)
                                return;
                            dispatch_async(dispatch_get_main_queue(), ^{
                                if ([cell.accessibilityIdentifier isEqual:identifier]) {
                                    cell.imageView.image = GSSquare(result);
                                    [cell setNeedsLayout];
                                }
                            });
                        }];
    objc_setAssociatedObject(cell, &GSThumbnailRequestKey, @(request),
                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

static NSString *GSDateText(NSDate *date) {
    if (!date)
        return GSL(@"Unknown date");
    return [NSDateFormatter localizedStringFromDate:date
                                          dateStyle:NSDateFormatterMediumStyle
                                          timeStyle:NSDateFormatterShortStyle];
}

static NSString *GSBytes(long long bytes) {
    return [NSByteCountFormatter stringFromByteCount:bytes
                                          countStyle:NSByteCountFormatterCountStyleFile];
}

static NSString *GSKindText(PHAsset *asset) {
    if (asset.mediaType == PHAssetMediaTypeVideo)
        return GSL(@"Video");
    if (asset.mediaSubtypes & PHAssetMediaSubtypePhotoLive)
        return GSL(@"Live Photo");
    return GSL(@"Photo");
}

static void GSShowMessage(UIViewController *controller, NSString *title, NSString *message) {
    UIAlertController *alert =
        [UIAlertController alertControllerWithTitle:title
                                            message:message
                                     preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:GSL(@"OK")
                                              style:UIAlertActionStyleCancel
                                            handler:nil]];
    [controller presentViewController:alert animated:YES completion:nil];
}

// Action sheets need an anchor on iPad.
static void GSPresentSheet(UIViewController *controller, UIAlertController *sheet,
                           UIBarButtonItem *item) {
    UIPopoverPresentationController *popover = sheet.popoverPresentationController;
    if (popover) {
        if (item)
            popover.barButtonItem = item;
        else {
            popover.sourceView = controller.view;
            popover.sourceRect = CGRectMake(CGRectGetMidX(controller.view.bounds),
                                            CGRectGetMidY(controller.view.bounds), 1, 1);
        }
    }
    [controller presentViewController:sheet animated:YES completion:nil];
}

static BOOL GSLibraryAccess(void) {
    PHAuthorizationStatus status =
        [PHPhotoLibrary authorizationStatusForAccessLevel:PHAccessLevelReadWrite];
    return status == PHAuthorizationStatusAuthorized || status == PHAuthorizationStatusLimited;
}

// Uploads assets with GoToHP through the shared batch importer.
static void GSUploadAssetsWithOptions(UIViewController *controller, NSArray<PHAsset *> *assets,
                                      NSDictionary *options, void (^finished)(NSDictionary *state));
static void GSUploadAssets(UIViewController *controller, NSArray<PHAsset *> *assets,
                           void (^finished)(NSDictionary *state)) {
    GSUploadAssetsWithOptions(controller, assets, nil, finished);
}
// options: GSStartBatchImportWithOptions (for example @"reupload").
static void GSUploadAssetsWithOptions(UIViewController *controller, NSArray<PHAsset *> *assets,
                                      NSDictionary *options,
                                      void (^finished)(NSDictionary *state)) {
    NSArray *selection = [assets copy];
    if (!selection.count)
        return;
    NSString *identity = GSNativeAccountSummary()[@"identifier"];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        NSString *account = GSRequest(@{@"op" : @"accounts"}, nil)[@"selected"];
        dispatch_async(dispatch_get_main_queue(), ^{
            if (![account isKindOfClass:NSString.class] || !account.length || !identity.length) {
                GSShowMessage(controller, GSL(@"Upload with Pixel"),
                              GSL(@"Connect or refresh your account."));
                return;
            }
            BOOL started = GSStartBatchImportWithOptions(
                selection.count, @"album", YES,
                ^id(NSUInteger index) {
                    return index < selection.count ? selection[index] : nil;
                },
                account, identity, options, nil,
                ^(NSDictionary *state) {
                    if (finished)
                        finished(state);
                });
            if (!started)
                GSShowMessage(controller, GSL(@"Upload with Pixel"),
                              GSL(@"Wait for the operation to finish, then retry."));
            else if (finished)
                finished(GSBatchImportSnapshot());
        });
    });
}

// Keeps the screen on while a long check runs; uploads and checks stop when it locks.
// Shared with the upload keep-awake (GSKeepAwake.m), so neither turns it off under the other.
static void GSKeepAwake(BOOL awake) {
    GSKeepAwakeHold(awake);
}

#pragma mark - Wrapping section text
@implementation GSLibraryTableController
- (instancetype)init {
    if ((self = [super initWithStyle:UITableViewStyleInsetGrouped])) {
        self.tableView.sectionHeaderHeight = UITableViewAutomaticDimension;
        self.tableView.estimatedSectionHeaderHeight = 32;
        self.tableView.sectionFooterHeight = UITableViewAutomaticDimension;
        self.tableView.estimatedSectionFooterHeight = 32;
    }
    return self;
}
- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    return nil;
}
- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section {
    return nil;
}
// Inset grouped section text already wraps. UIKit fills the header/footer view with
// the title itself; a second, custom label drew the text twice. Only make sure the
// system label has no line limit.
static void GSWrapSectionText(UIView *view) {
    if (![view isKindOfClass:UITableViewHeaderFooterView.class])
        return;
    UITableViewHeaderFooterView *section = (UITableViewHeaderFooterView *)view;
    if ([section.contentConfiguration isKindOfClass:UIListContentConfiguration.class]) {
        UIListContentConfiguration *content =
            [(UIListContentConfiguration *)section.contentConfiguration copy];
        if (content.textProperties.numberOfLines != 0) {
            content.textProperties.numberOfLines = 0;
            section.contentConfiguration = content;
        }
    }
}
- (void)tableView:(UITableView *)tableView
    willDisplayHeaderView:(UIView *)view
               forSection:(NSInteger)section {
    GSWrapSectionText(view);
}
- (void)tableView:(UITableView *)tableView
    willDisplayFooterView:(UIView *)view
               forSection:(NSInteger)section {
    GSWrapSectionText(view);
}
@end

#pragma mark - Not backed up / Check with Google

@interface GSNotBackedUpController ()
@property (nonatomic, strong) NSArray<PHAsset *> *assets;
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSNumber *> *statuses;
@property (nonatomic, strong) PHCachingImageManager *images;
@property (nonatomic, copy) NSString *summary;
@property (nonatomic) BOOL loading;
@property (nonatomic) BOOL checking;
@property (atomic) BOOL stopRequested;
@end

@implementation GSNotBackedUpController
- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = GSL(@"Not backed up");
    self.images = [PHCachingImageManager new];
    self.statuses = [NSMutableDictionary dictionary];
    self.assets = @[];
    self.tableView.rowHeight = UITableViewAutomaticDimension;
    self.tableView.estimatedRowHeight = 72;
    self.navigationItem.rightBarButtonItem =
        [[UIBarButtonItem alloc] initWithTitle:GSL(@"Actions")
                                         style:UIBarButtonItemStylePlain
                                        target:self
                                        action:@selector(showActions:)];
    [self reload];
}
- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    if (self.isMovingFromParentViewController)
        self.stopRequested = YES;
}
- (void)reload {
    if (self.loading || self.checking)
        return;
    if (!GSLibraryAccess()) {
        self.summary = GSL(@"Allow access to your photo library.");
        [self.tableView reloadData];
        return;
    }
    self.loading = YES;
    self.summary = GSL(@"Checking your library…");
    [self.tableView reloadData];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        GSHistoryIndex *history = [GSHistoryIndex fetchFromQueue];
        PHFetchResult<PHAsset *> *library = GSFetchLibrary();
        NSMutableArray *missing = [NSMutableArray array];
        NSMutableDictionary *statuses = [NSMutableDictionary dictionary];
        for (NSUInteger i = 0; i < library.count; i++) {
            @autoreleasepool {
                PHAsset *asset = library[i];
                GSLibraryStatus status = GSStatusForAsset(asset, history);
                if (status == GSLibraryStatusUploaded || status == GSLibraryStatusVerified)
                    continue;
                [missing addObject:asset];
                statuses[asset.localIdentifier] = @(status);
            }
        }
        NSString *summary =
            !history ? GSL(@"Pixel request failed. Check the account, storage and queue in this "
                           @"app.")
                     : [NSString stringWithFormat:GSL(@"%lu of %lu photos and videos have no "
                                                      @"Pixel upload and no checked copy."),
                                                  (unsigned long)missing.count,
                                                  (unsigned long)library.count];
        dispatch_async(dispatch_get_main_queue(), ^{
            self.loading = NO;
            self.assets = missing;
            self.statuses = statuses;
            self.summary = summary;
            [self.tableView reloadData];
        });
    });
}
- (void)showActions:(UIBarButtonItem *)item {
    UIAlertController *sheet =
        [UIAlertController alertControllerWithTitle:nil
                                            message:nil
                                     preferredStyle:UIAlertControllerStyleActionSheet];
    if (self.checking) {
        [sheet addAction:[UIAlertAction actionWithTitle:GSL(@"Stop checking")
                                                  style:UIAlertActionStyleDestructive
                                                handler:^(UIAlertAction *action) {
                                                    self.stopRequested = YES;
                                                }]];
    } else if (self.assets.count) {
        [sheet addAction:[UIAlertAction
                             actionWithTitle:[NSString
                                                 stringWithFormat:GSL(@"Upload all %lu with "
                                                                      @"Pixel"),
                                                                  (unsigned long)self.assets.count]
                                       style:UIAlertActionStyleDefault
                                     handler:^(UIAlertAction *action) {
                                         [self uploadAssets:self.assets];
                                     }]];
        [sheet addAction:[UIAlertAction actionWithTitle:GSL(@"Check all with Google…")
                                                  style:UIAlertActionStyleDefault
                                                handler:^(UIAlertAction *action) {
                                                    [self askToCheck:self.assets];
                                                }]];
    }
    [sheet addAction:[UIAlertAction actionWithTitle:GSL(@"Refresh")
                                              style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction *action) {
                                                [self reload];
                                            }]];
    [sheet addAction:[UIAlertAction actionWithTitle:GSL(@"Cancel")
                                              style:UIAlertActionStyleCancel
                                            handler:nil]];
    GSPresentSheet(self, sheet, item);
}
- (void)uploadAssets:(NSArray<PHAsset *> *)assets {
    __weak GSNotBackedUpController *weak = self;
    GSUploadAssets(self, assets, ^(NSDictionary *state) {
        GSNotBackedUpController *strong = weak;
        if (!strong)
            return;
        if ([state[@"active"] boolValue])
            strong.summary =
                [NSString stringWithFormat:GSL(@"Queued %lu / %lu · Failed %lu · Remaining %lu"),
                                           [state[@"queued"] unsignedLongValue],
                                           [state[@"total"] unsignedLongValue],
                                           [state[@"failed"] unsignedLongValue],
                                           [state[@"remaining"] unsignedLongValue]];
        else {
            strong.summary = GSL(@"Queued. Uploads continue while the app is open.");
            [strong reload];
        }
        [strong.tableView reloadData];
    });
}
- (void)askToCheck:(NSArray<PHAsset *> *)assets {
    UIAlertController *alert = [UIAlertController
        alertControllerWithTitle:GSL(@"Check with Google")
                         message:GSL(@"Each item is read and its exact file fingerprint is looked "
                                     @"up in your Google Photos library. Nothing is uploaded or "
                                     @"changed. An item edited in a different way than the copy "
                                     @"in Google Photos is reported as not found.")
                  preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:GSL(@"Only items on this iPhone")
                                              style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction *action) {
                                                [self check:assets allowNetwork:NO];
                                            }]];
    [alert addAction:[UIAlertAction actionWithTitle:GSL(@"Include items stored in iCloud")
                                              style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction *action) {
                                                [self check:assets allowNetwork:YES];
                                            }]];
    [alert addAction:[UIAlertAction actionWithTitle:GSL(@"Cancel")
                                              style:UIAlertActionStyleCancel
                                            handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}
- (void)check:(NSArray<PHAsset *> *)assets allowNetwork:(BOOL)allowNetwork {
    if (self.checking || !assets.count)
        return;
    self.checking = YES;
    self.stopRequested = NO;
    GSKeepAwake(YES);
    NSArray *selection = [assets copy];
    __weak GSNotBackedUpController *weak = self;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        NSUInteger checked = 0, found = 0, missing = 0, unavailable = 0;
        // Redraw at most twice a second: a redraw per item over thousands of items
        // floods the main queue and restarts every visible thumbnail.
        NSTimeInterval lastRedraw = 0;
        NSMutableDictionary<NSString *, NSNumber *> *changed = [NSMutableDictionary dictionary];
        NSString *problem = nil;
        for (PHAsset *asset in selection) {
            @autoreleasepool {
                GSNotBackedUpController *strong = weak;
                if (!strong || strong.stopRequested)
                    break;
                NSError *error = nil;
                GSLibraryStatus status = GSCheckAssetWithGoogle(
                    asset, allowNetwork,
                    ^BOOL {
                        return weak == nil || weak.stopRequested;
                    },
                    &error);
                checked++;
                if (status == GSLibraryStatusVerified)
                    found++;
                else if (status == GSLibraryStatusMissing)
                    missing++;
                else {
                    unavailable++;
                    if ([error.domain isEqual:@"Gunshot"] && error.code == 1) {
                        problem = error.localizedDescription; // The queue is unreachable.
                        break;
                    }
                }
                if (checked % 25 == 0)
                    [GSAuditStore.shared save];
                NSString *line = [NSString
                    stringWithFormat:GSL(@"Checked %lu of %lu · In Google Photos %lu · Not found "
                                         @"%lu · Could not check %lu"),
                                     (unsigned long)checked, (unsigned long)selection.count,
                                     (unsigned long)found, (unsigned long)missing,
                                     (unsigned long)unavailable];
                if (status != GSLibraryStatusNone)
                    changed[asset.localIdentifier] = @(status);
                NSTimeInterval now = NSProcessInfo.processInfo.systemUptime;
                if (now - lastRedraw < 0.5 && checked < selection.count)
                    continue;
                lastRedraw = now;
                NSDictionary *batch = [changed copy];
                [changed removeAllObjects];
                dispatch_async(dispatch_get_main_queue(), ^{
                    GSNotBackedUpController *view = weak;
                    view.summary = line;
                    [view.statuses addEntriesFromDictionary:batch];
                    [view.tableView reloadData];
                });
            }
        }
        [GSAuditStore.shared save];
        dispatch_async(dispatch_get_main_queue(), ^{
            GSKeepAwake(NO);
            GSNotBackedUpController *view = weak;
            if (!view)
                return;
            view.checking = NO;
            if (problem)
                GSShowMessage(view, GSL(@"Check with Google"), problem);
            NSString *result = view.summary;
            [view reload];
            view.summary = result;
        });
    });
}
- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    return self.assets.count;
}
- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    return self.summary;
}
- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section {
    return GSL(@"Items uploaded by Google Photos' own backup are recognized only after Check with "
               @"Google. Uploads made with Pixel before this update are matched by file name "
               @"and date.");
}
- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)path {
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"asset"];
    if (!cell)
        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle
                                      reuseIdentifier:@"asset"];
    PHAsset *asset = self.assets[path.row];
    GSLibraryStatus status = [self.statuses[asset.localIdentifier] integerValue];
    cell.textLabel.text =
        [NSString stringWithFormat:@"%@ · %@", GSKindText(asset), GSDateText(asset.creationDate)];
    cell.detailTextLabel.text = GSLibraryStatusText(status);
    cell.detailTextLabel.textColor =
        status == GSLibraryStatusFailed || status == GSLibraryStatusMissing
            ? UIColor.systemRedColor
            : UIColor.secondaryLabelColor;
    cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
    GSLoadThumbnail(self.images, asset, cell);
    return cell;
}
- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)path {
    [tableView deselectRowAtIndexPath:path animated:YES];
    PHAsset *asset = self.assets[path.row];
    UIAlertController *sheet =
        [UIAlertController alertControllerWithTitle:GSDateText(asset.creationDate)
                                            message:nil
                                     preferredStyle:UIAlertControllerStyleActionSheet];
    if (!self.checking) {
        [sheet addAction:[UIAlertAction actionWithTitle:GSL(@"Upload with Pixel")
                                                  style:UIAlertActionStyleDefault
                                                handler:^(UIAlertAction *action) {
                                                    [self uploadAssets:@[ asset ]];
                                                }]];
        [sheet addAction:[UIAlertAction actionWithTitle:GSL(@"Check with Google…")
                                                  style:UIAlertActionStyleDefault
                                                handler:^(UIAlertAction *action) {
                                                    [self askToCheck:@[ asset ]];
                                                }]];
    }
    [sheet addAction:[UIAlertAction
                         actionWithTitle:GSL(@"Photo details")
                                   style:UIAlertActionStyleDefault
                                 handler:^(UIAlertAction *action) {
                                     [self.navigationController
                                         pushViewController:[[GSPhotoDetailsController alloc]
                                                                initWithAsset:asset]
                                                   animated:YES];
                                 }]];
    [sheet addAction:[UIAlertAction actionWithTitle:GSL(@"Cancel")
                                              style:UIAlertActionStyleCancel
                                            handler:nil]];
    UITableViewCell *cell = [tableView cellForRowAtIndexPath:path];
    if (sheet.popoverPresentationController && cell) {
        sheet.popoverPresentationController.sourceView = cell;
        sheet.popoverPresentationController.sourceRect = cell.bounds;
    }
    [self presentViewController:sheet animated:YES completion:nil];
}
@end

#pragma mark - In Google Photos, not uploaded by Pixel

// Items Check with Google found in Google Photos that have no Pixel upload. They were
// uploaded another way (Google Photos' own backup, another device, a shared item, an
// old Storage saver upload), so some of them may use the account's storage.
@interface GSOtherUploadsController ()
@property (nonatomic, strong) NSArray<PHAsset *> *assets;
@property (nonatomic, strong) NSDictionary<NSString *, NSNumber *> *sizes;
@property (nonatomic, strong) NSDictionary<NSString *, NSNumber *> *statuses;
@property (nonatomic, strong) NSMutableSet<NSString *> *selected;
@property (nonatomic, strong) PHCachingImageManager *images;
@property (nonatomic, copy) NSString *summary;
@property (nonatomic) BOOL loading;
@property (nonatomic) BOOL checking;
@property (nonatomic) BOOL stopRequested;
// No Pixel upload and never checked with Google: checking finds new items, for
// example from Google Photos' own backup. Section 0 offers that check.
@property (nonatomic, strong) NSArray<PHAsset *> *unchecked;
@property (nonatomic, copy) NSString *checkLine;
@end
@implementation GSOtherUploadsController
- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = GSL(@"Not uploaded by Pixel");
    self.images = [PHCachingImageManager new];
    self.assets = @[];
    self.unchecked = @[];
    self.selected = [NSMutableSet set];
    self.tableView.rowHeight = UITableViewAutomaticDimension;
    self.tableView.estimatedRowHeight = 72;
    self.navigationItem.rightBarButtonItem =
        [[UIBarButtonItem alloc] initWithTitle:GSL(@"Actions")
                                         style:UIBarButtonItemStylePlain
                                        target:self
                                        action:@selector(showActions:)];
    [self reload];
}
- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    if (self.isMovingFromParentViewController)
        self.stopRequested = YES;
}
- (void)reload {
    if (self.loading || self.checking)
        return;
    if (!GSLibraryAccess()) {
        self.summary = GSL(@"Allow access to your photo library.");
        [self.tableView reloadData];
        return;
    }
    self.loading = YES;
    self.summary = GSL(@"Checking your library…");
    [self.tableView reloadData];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        GSHistoryIndex *history = [GSHistoryIndex fetchFromQueue];
        PHFetchResult<PHAsset *> *library = GSFetchLibrary();
        NSMutableArray *found = [NSMutableArray array];
        NSMutableDictionary *sizes = [NSMutableDictionary dictionary];
        NSMutableDictionary *statuses = [NSMutableDictionary dictionary];
        NSMutableArray *unchecked = [NSMutableArray array];
        for (NSUInteger i = 0; history && i < library.count; i++) {
            @autoreleasepool {
                PHAsset *asset = library[i];
                if ([history statusForAsset:asset] == GSLibraryStatusNone &&
                    [GSAuditStore.shared statusForAsset:asset] == GSLibraryStatusNone)
                    [unchecked addObject:asset];
                if (!GSUploadedOutsidePixel(asset, history))
                    continue;
                GSLibraryStatus pixel = [history statusForAsset:asset];
                [found addObject:asset];
                statuses[asset.localIdentifier] = @(pixel);
                sizes[asset.localIdentifier] = @(GSAssetSize(asset));
            }
        }
        NSString *summary =
            !history ? GSL(@"Pixel request failed. Check the account, storage and queue in this "
                           @"app.")
                     : [NSString stringWithFormat:GSL(@"%lu photos and videos are in Google "
                                                      @"Photos but were not uploaded by Pixel."),
                                                  (unsigned long)found.count];
        dispatch_async(dispatch_get_main_queue(), ^{
            self.loading = NO;
            self.assets = found;
            self.unchecked = unchecked;
            self.sizes = sizes;
            self.statuses = statuses;
            NSMutableSet *present = [NSMutableSet set];
            for (PHAsset *asset in found)
                [present addObject:asset.localIdentifier];
            [self.selected intersectSet:present];
            self.summary = summary;
            [self.tableView reloadData];
        });
    });
}
- (NSArray<PHAsset *> *)selectedAssets {
    NSMutableArray *chosen = [NSMutableArray array];
    for (PHAsset *asset in self.assets)
        if ([self.selected containsObject:asset.localIdentifier])
            [chosen addObject:asset];
    return chosen;
}
- (void)showActions:(UIBarButtonItem *)item {
    UIAlertController *sheet =
        [UIAlertController alertControllerWithTitle:nil
                                            message:nil
                                     preferredStyle:UIAlertControllerStyleActionSheet];
    NSArray<PHAsset *> *chosen = self.selectedAssets;
    if (self.checking) {
        [sheet addAction:[UIAlertAction actionWithTitle:GSL(@"Stop checking")
                                                  style:UIAlertActionStyleDestructive
                                                handler:^(UIAlertAction *action) {
                                                    self.stopRequested = YES;
                                                }]];
    } else if (self.assets.count) {
        BOOL all = self.selected.count == self.assets.count;
        [sheet addAction:[UIAlertAction
                             actionWithTitle:all ? GSL(@"Deselect all") : GSL(@"Select all")
                                       style:UIAlertActionStyleDefault
                                     handler:^(UIAlertAction *action) {
                                         [self.selected removeAllObjects];
                                         if (!all)
                                             for (PHAsset *asset in self.assets)
                                                 [self.selected addObject:asset.localIdentifier];
                                         [self.tableView reloadData];
                                     }]];
        if (chosen.count) {
            [sheet addAction:[UIAlertAction
                                 actionWithTitle:[NSString
                                                     stringWithFormat:GSL(@"Upload %lu with Pixel"),
                                                                      (unsigned long)chosen.count]
                                           style:UIAlertActionStyleDefault
                                         handler:^(UIAlertAction *action) {
                                             [self confirmUpload:chosen];
                                         }]];
            [sheet addAction:[UIAlertAction
                                 actionWithTitle:[NSString
                                                     stringWithFormat:GSL(@"Check %lu again with "
                                                                          @"Google"),
                                                                      (unsigned long)chosen.count]
                                           style:UIAlertActionStyleDefault
                                         handler:^(UIAlertAction *action) {
                                             [self check:chosen fresh:NO];
                                         }]];
            [sheet addAction:[UIAlertAction
                                 actionWithTitle:[NSString
                                                     stringWithFormat:GSL(@"Share list of %lu"),
                                                                      (unsigned long)chosen.count]
                                           style:UIAlertActionStyleDefault
                                         handler:^(UIAlertAction *action) {
                                             [self shareList:chosen];
                                         }]];
        }
    }
    [sheet addAction:[UIAlertAction actionWithTitle:GSL(@"Refresh")
                                              style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction *action) {
                                                [self reload];
                                            }]];
    [sheet addAction:[UIAlertAction actionWithTitle:GSL(@"Cancel")
                                              style:UIAlertActionStyleCancel
                                            handler:nil]];
    GSPresentSheet(self, sheet, item);
}
- (void)confirmUpload:(NSArray<PHAsset *> *)assets {
    UIAlertController *alert = [UIAlertController
        alertControllerWithTitle:[NSString stringWithFormat:GSL(@"Upload %lu with Pixel"),
                                                            (unsigned long)assets.count]
                         message:
                             GSL(@"Google Photos keeps one item per identical file. While "
                                 @"the existing copy is in Google Photos, uploading again "
                                 @"probably adds nothing and frees no storage. To move an item, "
                                 @"first delete it on photos.google.com and empty the Trash, "
                                 @"then upload it here. Try a few items first.")
                  preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:GSL(@"Cancel")
                                              style:UIAlertActionStyleCancel
                                            handler:nil]];
    [alert
        addAction:[UIAlertAction actionWithTitle:GSL(@"Upload")
                                           style:UIAlertActionStyleDefault
                                         handler:^(UIAlertAction *action) {
                                             __weak GSOtherUploadsController *weak = self;
                                             GSUploadAssets(self, assets, ^(NSDictionary *state) {
                                                 if ([state[@"active"] boolValue])
                                                     return;
                                                 weak.summary = GSL(@"Queued. Uploads continue "
                                                                    @"while the app is open.");
                                                 [weak.tableView reloadData];
                                             });
                                         }]];
    [self presentViewController:alert animated:YES completion:nil];
}
- (void)check:(NSArray<PHAsset *> *)assets fresh:(BOOL)fresh {
    if (self.checking || !assets.count)
        return;
    self.checking = YES;
    self.stopRequested = NO;
    self.checkLine = GSL(@"Checking your library…");
    [self.tableView reloadData];
    GSKeepAwake(YES);
    NSArray *selection = [assets copy];
    __weak GSOtherUploadsController *weak = self;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        NSUInteger checked = 0, found = 0, missing = 0, unavailable = 0;
        // Redraw at most twice a second: a redraw per item over thousands of items
        // floods the main queue and restarts every visible thumbnail.
        NSTimeInterval lastRedraw = 0;
        NSString *problem = nil;
        for (PHAsset *asset in selection) {
            @autoreleasepool {
                if (weak == nil || weak.stopRequested)
                    break;
                NSError *error = nil;
                GSLibraryStatus status = GSCheckAssetWithGoogle(
                    asset, NO,
                    ^BOOL {
                        return weak == nil || weak.stopRequested;
                    },
                    &error);
                checked++;
                if (status == GSLibraryStatusVerified)
                    found++;
                else if (status == GSLibraryStatusMissing)
                    missing++;
                else {
                    unavailable++;
                    if ([error.domain isEqual:@"Gunshot"] && error.code == 1) {
                        problem = error.localizedDescription;
                        break;
                    }
                }
                if (checked % 25 == 0)
                    [GSAuditStore.shared save];
                NSString *line = [NSString
                    stringWithFormat:GSL(@"Checked %lu of %lu · In Google Photos %lu · Not found "
                                         @"%lu · Could not check %lu"),
                                     (unsigned long)checked, (unsigned long)selection.count,
                                     (unsigned long)found, (unsigned long)missing,
                                     (unsigned long)unavailable];
                NSTimeInterval now = NSProcessInfo.processInfo.systemUptime;

                if (now - lastRedraw < 0.5 && checked < selection.count)

                    continue;

                lastRedraw = now;

                dispatch_async(dispatch_get_main_queue(), ^{
                    weak.checkLine = line;

                    [weak.tableView reloadData];
                });
            }
        }
        [GSAuditStore.shared save];
        dispatch_async(dispatch_get_main_queue(), ^{
            GSKeepAwake(NO);
            GSOtherUploadsController *view = weak;
            if (!view)
                return;
            view.checking = NO;
            if (problem)
                GSShowMessage(view, GSL(@"Check with Google"), problem);
            else if (missing && fresh)
                GSShowMessage(view, GSL(@"Check with Google"),
                              [NSString stringWithFormat:GSL(@"%lu items were not found in Google "
                                                             @"Photos. They stay in Not backed "
                                                             @"up, ready to upload with Pixel."),
                                                         (unsigned long)missing]);
            else if (missing)
                GSShowMessage(view, GSL(@"Check with Google"),
                              [NSString stringWithFormat:GSL(@"%lu items are no longer in Google "
                                                             @"Photos. They are now in Not backed "
                                                             @"up, ready to upload with Pixel."),
                                                         (unsigned long)missing]);
            [view reload];
        });
    });
}
// A text file of the selected items (date, type, file name) to find them on
// photos.google.com.
- (void)shareList:(NSArray<PHAsset *> *)assets {
    NSMutableString *text = [NSMutableString stringWithString:@"Date\tType\tFile name\n"];
    NSDateFormatter *formatter = [NSDateFormatter new];
    formatter.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
    formatter.dateFormat = @"yyyy-MM-dd HH:mm:ss";
    for (PHAsset *asset in assets) {
        NSString *name = GSPrimaryResource(asset).originalFilename ?: @"";
        NSString *date = asset.creationDate ? [formatter stringFromDate:asset.creationDate] : @"";
        [text appendFormat:@"%@\t%@\t%@\n", date, GSKindText(asset), name];
    }
    NSURL *file =
        [NSURL fileURLWithPath:[NSTemporaryDirectory()
                                   stringByAppendingPathComponent:@"not-uploaded-by-pixel.txt"]];
    if (![text writeToURL:file atomically:YES encoding:NSUTF8StringEncoding error:nil])
        return;
    UIActivityViewController *share =
        [[UIActivityViewController alloc] initWithActivityItems:@[ file ]
                                          applicationActivities:nil];
    share.popoverPresentationController.barButtonItem = self.navigationItem.rightBarButtonItem;
    [self presentViewController:share animated:YES completion:nil];
}
- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
    return 2;
}
- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    if (section == 0)
        return (self.unchecked.count && !self.loading) || self.checking ? 1 : 0;
    return self.assets.count;
}
- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    if (section != 0)
        return nil;
    if (!self.selected.count || self.loading)
        return self.summary;
    long long bytes = 0;
    for (NSString *identifier in self.selected)
        bytes += [self.sizes[identifier] longLongValue];
    return [NSString stringWithFormat:@"%@\n%@", self.summary ?: @"",
                                      [NSString stringWithFormat:GSL(@"%lu selected · %@"),
                                                                 (unsigned long)self.selected.count,
                                                                 GSBytes(bytes)]];
}
- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section {
    if (section == 0)
        return nil;
    return GSL(@"Listed: items Check with Google found in Google Photos that Pixel did not upload "
               @"from this iPhone. Some use your account storage (Google Photos' own backup in "
               @"original quality); others may not (Storage saver uploads before June 2021, "
               @"uploads from Pixel on another device, shared items). Items not checked yet "
               @"are in Not backed up.");
}
- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)path {
    if (path.section == 0) {
        UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"check"];
        if (!cell)
            cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle
                                          reuseIdentifier:@"check"];
        cell.textLabel.numberOfLines = 0;
        cell.detailTextLabel.numberOfLines = 0;
        cell.textLabel.textColor = self.view.tintColor;
        cell.detailTextLabel.textColor = UIColor.secondaryLabelColor;
        cell.imageView.image = [UIImage systemImageNamed:@"checkmark.shield"];
        if (self.checking) {
            cell.textLabel.text = GSL(@"Stop checking");
            cell.detailTextLabel.text = self.checkLine;
        } else {
            cell.textLabel.text =
                [NSString stringWithFormat:GSL(@"Check %lu new items with Google"),
                                           (unsigned long)self.unchecked.count];
            cell.detailTextLabel.text = GSL(
                @"Photos and videos with no Pixel upload that were never checked, for example "
                @"new ones from Google Photos' own backup. Each item on this iPhone is looked "
                @"up by its exact fingerprint; nothing is uploaded. Items found are added here.");
        }
        return cell;
    }
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"asset"];
    if (!cell)
        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle
                                      reuseIdentifier:@"asset"];
    PHAsset *asset = self.assets[path.row];
    cell.textLabel.text = [NSString
        stringWithFormat:@"%@ · %@ · %@", GSKindText(asset), GSDateText(asset.creationDate),
                         GSBytes([self.sizes[asset.localIdentifier] longLongValue])];
    GSLibraryStatus pixel = [self.statuses[asset.localIdentifier] integerValue];
    cell.detailTextLabel.text = pixel == GSLibraryStatusQueued || pixel == GSLibraryStatusFailed
                                    ? GSLibraryStatusText(pixel)
                                    : GSL(@"In Google Photos, not uploaded by Pixel");
    cell.detailTextLabel.textColor =
        pixel == GSLibraryStatusFailed ? UIColor.systemRedColor : UIColor.secondaryLabelColor;
    cell.accessoryType = [self.selected containsObject:asset.localIdentifier]
                             ? UITableViewCellAccessoryCheckmark
                             : UITableViewCellAccessoryNone;
    GSLoadThumbnail(self.images, asset, cell);
    return cell;
}
- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)path {
    [tableView deselectRowAtIndexPath:path animated:YES];
    if (path.section == 0) {
        if (self.checking)
            self.stopRequested = YES;
        else
            [self check:self.unchecked fresh:YES];
        return;
    }
    NSString *identifier = self.assets[path.row].localIdentifier;
    if ([self.selected containsObject:identifier])
        [self.selected removeObject:identifier];
    else
        [self.selected addObject:identifier];
    [tableView reloadData];
}
@end

#pragma mark - Free up space

@interface GSFreeUpSpaceController ()
@property (nonatomic, strong) NSArray<PHAsset *> *assets;
@property (nonatomic, strong) NSDictionary<NSString *, NSString *> *reasons;
@property (nonatomic, strong) NSMutableSet<NSString *> *selected;
@property (nonatomic, strong) PHCachingImageManager *images;
@property (nonatomic, copy) NSString *summary;
@property (nonatomic) BOOL keepFavorites;
@property (nonatomic) BOOL loading;
@property (nonatomic) long long selectedBytes;
@property (nonatomic, strong) NSDictionary<NSString *, NSNumber *> *sizes;
// GoToHP uploads without proof yet: made before identifiers were recorded (matched
// by name and date) or changed after the upload. Check with Google can prove them.
@property (nonatomic, strong) NSArray<PHAsset *> *unverified;
@property (nonatomic) BOOL checking;
@property (nonatomic) BOOL stopRequested;
@property (nonatomic, copy) NSString *checkLine;
@end
@implementation GSFreeUpSpaceController
- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = GSL(@"Free up space");
    self.images = [PHCachingImageManager new];
    self.assets = @[];
    self.unverified = @[];
    self.selected = [NSMutableSet set];
    self.keepFavorites = YES;
    self.tableView.rowHeight = UITableViewAutomaticDimension;
    self.tableView.estimatedRowHeight = 72;
    self.navigationItem.rightBarButtonItem =
        [[UIBarButtonItem alloc] initWithTitle:GSL(@"Delete")
                                         style:UIBarButtonItemStyleDone
                                        target:self
                                        action:@selector(confirmDelete)];
    self.navigationItem.rightBarButtonItem.tintColor = UIColor.systemRedColor;
    [self reload];
}
- (void)reload {
    if (self.loading)
        return;
    if (!GSLibraryAccess()) {
        self.summary = GSL(@"Allow access to your photo library.");
        [self.tableView reloadData];
        return;
    }
    self.loading = YES;
    self.summary = GSL(@"Checking your library…");
    self.navigationItem.rightBarButtonItem.enabled = NO;
    [self.tableView reloadData];
    BOOL keepFavorites = self.keepFavorites;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        GSHistoryIndex *history = [GSHistoryIndex fetchFromQueue];
        PHFetchResult<PHAsset *> *library = GSFetchLibrary();
        NSMutableArray *candidates = [NSMutableArray array];
        NSMutableDictionary *reasons = [NSMutableDictionary dictionary];
        NSMutableDictionary *sizes = [NSMutableDictionary dictionary];
        NSMutableArray *unverified = [NSMutableArray array];
        for (NSUInteger i = 0; history && i < library.count; i++) {
            @autoreleasepool {
                PHAsset *asset = library[i];
                if (keepFavorites && asset.isFavorite)
                    continue;
                NSString *reason = nil;
                BOOL full = NO;
                NSTimeInterval uploaded = [history exactUploadTimeForAsset:asset fullQuality:&full];
                // Proof required: an upload of exactly this asset at full quality, not
                // edited afterwards, or an exact match found by Check with Google.
                if (uploaded > 0 && full &&
                    asset.modificationDate.timeIntervalSince1970 <= uploaded + 60)
                    reason =
                        [NSString stringWithFormat:GSL(@"Uploaded by Pixel on %@"),
                                                   GSDateText([NSDate
                                                       dateWithTimeIntervalSince1970:uploaded])];
                else if ([GSAuditStore.shared statusForAsset:asset] == GSLibraryStatusVerified)
                    reason = GSL(@"In Google Photos (checked)");
                if (!reason) {
                    BOOL earlier = (uploaded > 0 && full) ||
                                   (uploaded <= 0 &&
                                    [history statusForAsset:asset] == GSLibraryStatusUploaded);
                    if (earlier &&
                        [GSAuditStore.shared statusForAsset:asset] == GSLibraryStatusNone)
                        [unverified addObject:asset];
                    continue;
                }
                [candidates addObject:asset];
                reasons[asset.localIdentifier] = reason;
                long long size = GSAssetSize(asset);
                sizes[asset.localIdentifier] = @(size);
            }
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            self.loading = NO;
            self.assets = candidates;
            self.reasons = reasons;
            self.sizes = sizes;
            self.unverified = unverified;
            [self.selected removeAllObjects];
            for (PHAsset *asset in candidates)
                [self.selected addObject:asset.localIdentifier];
            self.summary = history ? nil
                                   : GSL(@"Pixel request failed. Check the account, storage and "
                                         @"queue in this app.");
            [self updateSelection];
        });
    });
}
- (void)updateSelection {
    long long bytes = 0;
    for (NSString *identifier in self.selected)
        bytes += [self.sizes[identifier] longLongValue];
    self.selectedBytes = bytes;
    self.navigationItem.rightBarButtonItem.enabled = self.selected.count > 0 && !self.loading;
    [self.tableView reloadData];
}
- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
    return 2;
}
- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    if (section == 0)
        return (self.unverified.count || self.checking) ? 2 : 1;
    return self.assets.count;
}
- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section {
    if (section == 0)
        return GSL(@"Only items with proof of a full-quality copy are listed: an upload of exactly "
                   @"this item by Pixel that it was not edited after, or an exact match found by "
                   @"Check with Google. Storage saver uploads are not listed.");
    if (self.loading || self.assets.count)
        return nil;
    return self.unverified.count
               ? GSL(@"Nothing is proven to be in Google Photos yet. Tap Check with Google above "
                     @"to confirm the items Pixel uploaded earlier.")
               : GSL(@"Nothing to delete yet. Items appear here after Pixel uploads them in "
                     @"original quality, or after Check with Google (in Not backed up) finds "
                     @"them in your library.");
}
- (void)toggleCheck {
    if (self.checking) {
        self.stopRequested = YES;
        return;
    }
    NSArray<PHAsset *> *selection = [self.unverified copy];
    if (!selection.count)
        return;
    self.checking = YES;
    self.stopRequested = NO;
    self.checkLine = GSL(@"Checking your library…");
    [self.tableView reloadData];
    GSKeepAwake(YES);
    __weak GSFreeUpSpaceController *weak = self;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        NSUInteger checked = 0, found = 0, missing = 0, unavailable = 0;
        // Redraw at most twice a second: a redraw per item over thousands of items
        // floods the main queue and restarts every visible thumbnail.
        NSTimeInterval lastRedraw = 0;
        NSString *problem = nil;
        for (PHAsset *asset in selection) {
            @autoreleasepool {
                if (weak == nil || weak.stopRequested)
                    break;
                NSError *error = nil;
                // Items stored only in iCloud take little space here; they are skipped.
                GSLibraryStatus status = GSCheckAssetWithGoogle(
                    asset, NO,
                    ^BOOL {
                        return weak == nil || weak.stopRequested;
                    },
                    &error);
                checked++;
                if (status == GSLibraryStatusVerified)
                    found++;
                else if (status == GSLibraryStatusMissing)
                    missing++;
                else {
                    unavailable++;
                    if ([error.domain isEqual:@"Gunshot"] && error.code == 1) {
                        problem = error.localizedDescription;
                        break;
                    }
                }
                if (checked % 25 == 0)
                    [GSAuditStore.shared save];
                NSString *line = [NSString
                    stringWithFormat:GSL(@"Checked %lu of %lu · In Google Photos %lu · Not found "
                                         @"%lu · Could not check %lu"),
                                     (unsigned long)checked, (unsigned long)selection.count,
                                     (unsigned long)found, (unsigned long)missing,
                                     (unsigned long)unavailable];
                NSTimeInterval now = NSProcessInfo.processInfo.systemUptime;

                if (now - lastRedraw < 0.5 && checked < selection.count)

                    continue;

                lastRedraw = now;

                dispatch_async(dispatch_get_main_queue(), ^{
                    weak.checkLine = line;

                    [weak.tableView reloadData];
                });
            }
        }
        [GSAuditStore.shared save];
        dispatch_async(dispatch_get_main_queue(), ^{
            GSKeepAwake(NO);
            GSFreeUpSpaceController *view = weak;
            if (!view)
                return;
            view.checking = NO;
            if (problem)
                GSShowMessage(view, GSL(@"Check with Google"), problem);
            [view reload];
        });
    });
}
- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    if (section == 0)
        return self.summary;
    return [NSString stringWithFormat:GSL(@"%lu selected · %@"), (unsigned long)self.selected.count,
                                      GSBytes(self.selectedBytes)];
}
- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)path {
    if (path.section == 0 && path.row == 1) {
        UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"check"];
        if (!cell)
            cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle
                                          reuseIdentifier:@"check"];
        cell.textLabel.numberOfLines = 0;
        cell.detailTextLabel.numberOfLines = 0;
        cell.textLabel.textColor = self.view.tintColor;
        cell.detailTextLabel.textColor = UIColor.secondaryLabelColor;
        cell.imageView.image = [UIImage systemImageNamed:@"checkmark.shield"];
        if (self.checking) {
            cell.textLabel.text = GSL(@"Stop checking");
            cell.detailTextLabel.text = self.checkLine;
        } else {
            cell.textLabel.text = [NSString stringWithFormat:GSL(@"Check %lu more with Google"),
                                                             (unsigned long)self.unverified.count];
            cell.detailTextLabel.text =
                GSL(@"Pixel uploaded these earlier, or they changed after the upload. Each item "
                    @"on this iPhone is read and looked up by its exact fingerprint; nothing is "
                    @"uploaded. Matches are added to this list.");
        }
        return cell;
    }
    if (path.section == 0) {
        UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"favorites"];
        if (!cell) {
            cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault
                                          reuseIdentifier:@"favorites"];
            UISwitch *toggle = [UISwitch new];
            [toggle addTarget:self
                          action:@selector(favoritesChanged:)
                forControlEvents:UIControlEventValueChanged];
            cell.accessoryView = toggle;
            cell.selectionStyle = UITableViewCellSelectionStyleNone;
        }
        cell.textLabel.text = GSL(@"Keep favorites");
        ((UISwitch *)cell.accessoryView).on = self.keepFavorites;
        return cell;
    }
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"asset"];
    if (!cell)
        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle
                                      reuseIdentifier:@"asset"];
    PHAsset *asset = self.assets[path.row];
    cell.textLabel.text = [NSString
        stringWithFormat:@"%@ · %@ · %@", GSKindText(asset), GSDateText(asset.creationDate),
                         GSBytes([self.sizes[asset.localIdentifier] longLongValue])];
    cell.detailTextLabel.text = self.reasons[asset.localIdentifier];
    cell.detailTextLabel.textColor = UIColor.secondaryLabelColor;
    cell.accessoryType = [self.selected containsObject:asset.localIdentifier]
                             ? UITableViewCellAccessoryCheckmark
                             : UITableViewCellAccessoryNone;
    GSLoadThumbnail(self.images, asset, cell);
    return cell;
}
- (void)favoritesChanged:(UISwitch *)toggle {
    self.keepFavorites = toggle.on;
    if (!self.checking)
        [self reload];
}
- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)path {
    [tableView deselectRowAtIndexPath:path animated:YES];
    if (path.section == 0) {
        if (path.row == 1)
            [self toggleCheck];
        return;
    }
    NSString *identifier = self.assets[path.row].localIdentifier;
    if ([self.selected containsObject:identifier])
        [self.selected removeObject:identifier];
    else
        [self.selected addObject:identifier];
    [self updateSelection];
}
- (void)confirmDelete {
    NSMutableArray *chosen = [NSMutableArray array];
    for (PHAsset *asset in self.assets)
        if ([self.selected containsObject:asset.localIdentifier])
            [chosen addObject:asset];
    if (!chosen.count)
        return;
    UIAlertController *alert = [UIAlertController
        alertControllerWithTitle:[NSString stringWithFormat:GSL(@"Delete %lu items from this "
                                                                @"iPhone?"),
                                                            (unsigned long)chosen.count]
                         message:GSL(@"They move to Recently Deleted for 30 days. If iCloud "
                                     @"Photos is on, they are also removed from iCloud and your "
                                     @"other devices. The copies in Google Photos stay.")
                  preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:GSL(@"Delete")
                                              style:UIAlertActionStyleDestructive
                                            handler:^(UIAlertAction *action) {
                                                GSDeleteAssets(chosen,
                                                               ^(BOOL deleted, NSError *error) {
                                                                   [self reload];
                                                               });
                                            }]];
    [alert addAction:[UIAlertAction actionWithTitle:GSL(@"Cancel")
                                              style:UIAlertActionStyleCancel
                                            handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}
@end

#pragma mark - Duplicates

// Distance below which two photos count as near-identical. Feature prints are
// scaled to unit length first (Vision revision 1 prints are not), so distances
// run from 0 (same) to 2 whatever revision the device uses.
static const float GSDuplicateDistance = 0.35f;
// Only photos taken within this many seconds of each other are compared.
static const NSTimeInterval GSDuplicateWindow = 120;

@interface GSDuplicatesController ()
@property (nonatomic, strong) NSArray<NSArray<PHAsset *> *> *groups;
@property (nonatomic, strong) NSMutableSet<NSString *> *selected;
@property (nonatomic, strong) PHCachingImageManager *images;
@property (nonatomic, copy) NSString *summary;
@property (nonatomic) BOOL scanning;
@property (atomic) BOOL stopRequested;
@end

@implementation GSDuplicatesController
- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = GSL(@"Duplicates");
    self.images = [PHCachingImageManager new];
    self.groups = @[];
    self.selected = [NSMutableSet set];
    self.tableView.rowHeight = UITableViewAutomaticDimension;
    self.tableView.estimatedRowHeight = 72;
    self.summary = GSL(@"Choose how many recent photos to scan.");
    [self updateButtons];
}
- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];
    static NSString *const shown = @"shown";
    if (!objc_getAssociatedObject(self, (__bridge const void *)shown)) {
        objc_setAssociatedObject(self, (__bridge const void *)shown, @YES,
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        [self chooseScope:nil];
    }
}
- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    if (self.isMovingFromParentViewController)
        self.stopRequested = YES;
}
- (void)updateButtons {
    UIBarButtonItem *scan =
        [[UIBarButtonItem alloc] initWithTitle:self.scanning ? GSL(@"Stop") : GSL(@"Scan")
                                         style:UIBarButtonItemStylePlain
                                        target:self
                                        action:@selector(chooseScope:)];
    UIBarButtonItem *remove = [[UIBarButtonItem alloc] initWithTitle:GSL(@"Delete")
                                                               style:UIBarButtonItemStyleDone
                                                              target:self
                                                              action:@selector(confirmDelete)];
    remove.tintColor = UIColor.systemRedColor;
    remove.enabled = !self.scanning && self.selected.count > 0;
    self.navigationItem.rightBarButtonItems = @[ remove, scan ];
}
- (void)chooseScope:(UIBarButtonItem *)item {
    if (self.scanning) {
        self.stopRequested = YES;
        return;
    }
    if (!GSLibraryAccess()) {
        self.summary = GSL(@"Allow access to your photo library.");
        [self.tableView reloadData];
        return;
    }
    UIAlertController *sheet =
        [UIAlertController alertControllerWithTitle:GSL(@"Find duplicates")
                                            message:GSL(@"Photos taken within two minutes of "
                                                        @"each other are compared on this "
                                                        @"iPhone. Nothing is uploaded.")
                                     preferredStyle:UIAlertControllerStyleActionSheet];
    for (NSNumber *limit in @[ @1000, @5000, @0 ]) {
        NSString *title = limit.integerValue ? [NSString stringWithFormat:GSL(@"Last %lu photos"),
                                                                          limit.unsignedLongValue]
                                             : GSL(@"All photos");
        [sheet addAction:[UIAlertAction actionWithTitle:title
                                                  style:UIAlertActionStyleDefault
                                                handler:^(UIAlertAction *action) {
                                                    [self scan:limit.unsignedIntegerValue];
                                                }]];
    }
    [sheet addAction:[UIAlertAction actionWithTitle:GSL(@"Cancel")
                                              style:UIAlertActionStyleCancel
                                            handler:nil]];
    GSPresentSheet(self, sheet, item ?: self.navigationItem.rightBarButtonItems.lastObject);
}
// Returns the photo's feature print scaled to unit length, or nil.
static NSData *GSFeaturePrint(PHAsset *asset, PHImageManager *manager) {
    PHImageRequestOptions *options = [PHImageRequestOptions new];
    options.synchronous = YES;
    options.deliveryMode = PHImageRequestOptionsDeliveryModeHighQualityFormat;
    options.resizeMode = PHImageRequestOptionsResizeModeFast;
    options.networkAccessAllowed = NO; // Local previews are enough to compare.
    __block UIImage *image = nil;
    [manager requestImageForAsset:asset
                       targetSize:CGSizeMake(299, 299)
                      contentMode:PHImageContentModeAspectFit
                          options:options
                    resultHandler:^(UIImage *result, NSDictionary *info) {
                        image = result;
                    }];
    CGImageRef cgImage = image.CGImage;
    if (!cgImage)
        return nil;
    VNGenerateImageFeaturePrintRequest *request = [VNGenerateImageFeaturePrintRequest new];
    // Revision 2 (iOS 17+) is more accurate; its constant is missing from older SDKs.
    if (@available(iOS 17.0, *)) {
        if ([VNGenerateImageFeaturePrintRequest.supportedRevisions containsIndex:2])
            request.revision = 2;
    }
    VNImageRequestHandler *handler = [[VNImageRequestHandler alloc] initWithCGImage:cgImage
                                                                            options:@{}];
    if (![handler performRequests:@[ request ] error:nil])
        return nil;
    VNFeaturePrintObservation *print = (VNFeaturePrintObservation *)request.results.firstObject;
    NSUInteger count = print.elementCount;
    NSData *data = print.data;
    if (![print isKindOfClass:VNFeaturePrintObservation.class] || count == 0)
        return nil;
    NSMutableData *vector = [NSMutableData dataWithLength:count * sizeof(float)];
    float *out = vector.mutableBytes;
    if (print.elementType == VNElementTypeFloat && data.length >= count * sizeof(float)) {
        memcpy(out, data.bytes, count * sizeof(float));
    } else if (print.elementType == VNElementTypeDouble && data.length >= count * sizeof(double)) {
        const double *in = data.bytes;
        for (NSUInteger i = 0; i < count; i++)
            out[i] = (float)in[i];
    } else {
        return nil;
    }
    double norm = 0;
    for (NSUInteger i = 0; i < count; i++)
        norm += (double)out[i] * out[i];
    if (norm <= 0)
        return nil;
    float scale = (float)(1.0 / sqrt(norm));
    for (NSUInteger i = 0; i < count; i++)
        out[i] *= scale;
    return vector;
}
static float GSPrintDistance(NSData *a, NSData *b) {
    if (a.length != b.length)
        return FLT_MAX;
    const float *x = a.bytes, *y = b.bytes;
    NSUInteger count = a.length / sizeof(float);
    double sum = 0;
    for (NSUInteger i = 0; i < count; i++) {
        double d = (double)x[i] - y[i];
        sum += d * d;
    }
    return (float)sqrt(sum);
}
- (void)scan:(NSUInteger)limit {
    if (self.scanning)
        return;
    self.scanning = YES;
    self.stopRequested = NO;
    self.groups = @[];
    [self.selected removeAllObjects];
    [self updateButtons];
    GSKeepAwake(YES);
    __weak GSDuplicatesController *weak = self;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        PHFetchOptions *options = [PHFetchOptions new];
        options.sortDescriptors = @[ [NSSortDescriptor sortDescriptorWithKey:@"creationDate"
                                                                   ascending:NO] ];
        options.predicate =
            [NSPredicate predicateWithFormat:@"mediaType == %d", PHAssetMediaTypeImage];
        if (limit)
            options.fetchLimit = limit;
        PHFetchResult<PHAsset *> *photos = [PHAsset fetchAssetsWithOptions:options];
        PHImageManager *manager = [PHImageManager defaultManager];
        NSUInteger count = photos.count;
        // Union-find over indices of photos that look the same.
        NSMutableArray<NSNumber *> *parent = [NSMutableArray arrayWithCapacity:count];
        for (NSUInteger i = 0; i < count; i++)
            [parent addObject:@(i)];
        NSUInteger (^root)(NSUInteger) = ^NSUInteger(NSUInteger i) {
            while (parent[i].unsignedIntegerValue != i)
                i = parent[i].unsignedIntegerValue;
            return i;
        };
        NSMutableArray *window = [NSMutableArray array]; // @[index, date, print]
        NSTimeInterval lastUpdate = 0;
        NSUInteger processed = 0;
        for (NSUInteger i = 0; i < count; i++) {
            @autoreleasepool {
                if (weak == nil || weak.stopRequested)
                    break;
                PHAsset *asset = photos[i];
                NSDate *date = asset.creationDate ?: [NSDate distantPast];
                while (window.count &&
                       [window.firstObject[1] timeIntervalSinceDate:date] > GSDuplicateWindow)
                    [window removeObjectAtIndex:0];
                NSData *print = GSFeaturePrint(asset, manager);
                processed++;
                if (print) {
                    for (NSArray *other in window) {
                        if (GSPrintDistance(print, other[2]) <= GSDuplicateDistance) {
                            NSUInteger a = root(i), b = root([other[0] unsignedIntegerValue]);
                            if (a != b)
                                parent[a] = @(b);
                        }
                    }
                    [window addObject:@[ @(i), date, print ]];
                }
                NSTimeInterval now = NSProcessInfo.processInfo.systemUptime;
                if (now - lastUpdate > 0.3) {
                    lastUpdate = now;
                    NSString *line =
                        [NSString stringWithFormat:GSL(@"Scanning %lu of %lu photos…"),
                                                   (unsigned long)processed, (unsigned long)count];
                    dispatch_async(dispatch_get_main_queue(), ^{
                        weak.summary = line;
                        [weak.tableView reloadData];
                    });
                }
            }
        }
        NSMutableDictionary<NSNumber *, NSMutableArray<PHAsset *> *> *byRoot =
            [NSMutableDictionary dictionary];
        for (NSUInteger i = 0; i < processed; i++) {
            NSNumber *key = @(root(i));
            if (!byRoot[key])
                byRoot[key] = [NSMutableArray array];
            [byRoot[key] addObject:photos[i]];
        }
        NSMutableArray *groups = [NSMutableArray array];
        for (NSMutableArray<PHAsset *> *group in byRoot.allValues) {
            if (group.count < 2)
                continue;
            // Keep the favorite, then the largest, then the oldest.
            [group sortUsingComparator:^NSComparisonResult(PHAsset *a, PHAsset *b) {
                if (a.isFavorite != b.isFavorite)
                    return a.isFavorite ? NSOrderedAscending : NSOrderedDescending;
                NSUInteger pa = a.pixelWidth * a.pixelHeight, pb = b.pixelWidth * b.pixelHeight;
                if (pa != pb)
                    return pa > pb ? NSOrderedAscending : NSOrderedDescending;
                return [a.creationDate compare:b.creationDate];
            }];
            [groups addObject:group];
        }
        [groups
            sortUsingComparator:^NSComparisonResult(NSArray<PHAsset *> *a, NSArray<PHAsset *> *b) {
                NSDate *first = a.firstObject.creationDate ?: NSDate.distantPast,
                       *second = b.firstObject.creationDate ?: NSDate.distantPast;
                return [second compare:first];
            }];
        BOOL stopped = processed < count;
        dispatch_async(dispatch_get_main_queue(), ^{
            GSKeepAwake(NO);
            GSDuplicatesController *view = weak;
            if (!view)
                return;
            view.scanning = NO;
            view.groups = groups;
            for (NSArray<PHAsset *> *group in groups)
                for (NSUInteger k = 1; k < group.count; k++)
                    [view.selected addObject:group[k].localIdentifier];
            NSUInteger extra = view.selected.count;
            view.summary =
                groups.count
                    ? [NSString stringWithFormat:GSL(@"%lu groups · %lu extra copies selected. "
                                                     @"The first photo of each group is kept."),
                                                 (unsigned long)groups.count, (unsigned long)extra]
                    : GSL(@"No duplicates found.");
            if (stopped)
                view.summary = [view.summary
                    stringByAppendingFormat:@"\n%@",
                                            [NSString
                                                stringWithFormat:GSL(@"Stopped after %lu of %lu "
                                                                     @"photos."),
                                                                 (unsigned long)processed,
                                                                 (unsigned long)count]];
            [view updateButtons];
            [view.tableView reloadData];
        });
    });
}
- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
    return 1 + self.groups.count;
}
- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    return section == 0 ? 0 : self.groups[section - 1].count;
}
- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    if (section == 0)
        return self.summary;
    return GSDateText(self.groups[section - 1].firstObject.creationDate);
}
- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section {
    if (section == 0)
        return GSL(@"Tap a photo to keep or delete it. Deleted photos move to Recently Deleted "
                   @"for 30 days.");
    return nil;
}
- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)path {
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"asset"];
    if (!cell)
        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle
                                      reuseIdentifier:@"asset"];
    PHAsset *asset = self.groups[path.section - 1][path.row];
    BOOL remove = [self.selected containsObject:asset.localIdentifier];
    cell.textLabel.text = [NSString
        stringWithFormat:@"%lu × %lu%@", (unsigned long)asset.pixelWidth,
                         (unsigned long)asset.pixelHeight, asset.isFavorite ? @" · ♥︎" : @""];
    cell.detailTextLabel.text = remove ? GSL(@"Delete") : GSL(@"Keep");
    cell.detailTextLabel.textColor = remove ? UIColor.systemRedColor : UIColor.systemGreenColor;
    cell.accessoryType = remove ? UITableViewCellAccessoryCheckmark : UITableViewCellAccessoryNone;
    GSLoadThumbnail(self.images, asset, cell);
    return cell;
}
- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)path {
    [tableView deselectRowAtIndexPath:path animated:YES];
    if (path.section == 0 || self.scanning)
        return;
    NSString *identifier = self.groups[path.section - 1][path.row].localIdentifier;
    if ([self.selected containsObject:identifier])
        [self.selected removeObject:identifier];
    else
        [self.selected addObject:identifier];
    [self updateButtons];
    [tableView reloadSections:[NSIndexSet indexSetWithIndex:path.section]
             withRowAnimation:UITableViewRowAnimationNone];
}
- (void)confirmDelete {
    NSMutableArray *chosen = [NSMutableArray array];
    for (NSArray<PHAsset *> *group in self.groups)
        for (PHAsset *asset in group)
            if ([self.selected containsObject:asset.localIdentifier])
                [chosen addObject:asset];
    if (!chosen.count)
        return;
    UIAlertController *alert = [UIAlertController
        alertControllerWithTitle:[NSString stringWithFormat:GSL(@"Delete %lu items from this "
                                                                @"iPhone?"),
                                                            (unsigned long)chosen.count]
                         message:GSL(@"They move to Recently Deleted for 30 days. If iCloud "
                                     @"Photos is on, they are also removed from iCloud and your "
                                     @"other devices. Copies already in Google Photos stay.")
                  preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction
                         actionWithTitle:GSL(@"Delete")
                                   style:UIAlertActionStyleDestructive
                                 handler:^(UIAlertAction *action) {
                                     GSDeleteAssets(chosen, ^(BOOL deleted, NSError *error) {
                                         if (!deleted)
                                             return;
                                         NSMutableArray *kept = [NSMutableArray array];
                                         for (NSArray<PHAsset *> *group in self.groups) {
                                             NSMutableArray *rest = [NSMutableArray array];
                                             for (PHAsset *asset in group)
                                                 if (![self.selected
                                                         containsObject:asset.localIdentifier])
                                                     [rest addObject:asset];
                                             if (rest.count > 1)
                                                 [kept addObject:rest];
                                         }
                                         [self.selected removeAllObjects];
                                         self.groups = kept;
                                         self.summary = GSL(@"Deleted. They are in "
                                                            @"Recently Deleted for 30 "
                                                            @"days.");
                                         [self updateButtons];
                                         [self.tableView reloadData];
                                     });
                                 }]];
    [alert addAction:[UIAlertAction actionWithTitle:GSL(@"Cancel")
                                              style:UIAlertActionStyleCancel
                                            handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}
@end

#pragma mark - Problems

static BOOL GSIsProblem(NSDictionary *job) {
    NSString *state = job[@"state"], *error = job[@"error"];
    if ([state isEqual:@"failed"])
        return YES;
    return [state isEqual:@"pending"] && [error isKindOfClass:NSString.class] &&
           [@[ @"upload_failed_retrying", @"waiting_for_native_auth" ] containsObject:error];
}

NSUInteger GSProblemCount(NSArray<NSDictionary *> *jobs) {
    NSUInteger count = 0;
    for (NSDictionary *job in jobs)
        if ([job isKindOfClass:NSDictionary.class] && GSIsProblem(job))
            count++;
    return count;
}

static NSString *GSProblemText(NSDictionary *job) {
    NSString *error = job[@"error"];
    NSDictionary *texts = @{
        @"upload_failed_check_account_and_network" :
            GSL(@"Upload failed after all retries. Check the account and the network, then "
                @"retry."),
        @"commit_outcome_unknown" :
            GSL(@"The app closed while Google was saving this item. Check Google Photos first; "
                @"retrying may upload it twice."),
        @"remote_live_photo_component_exists" :
            GSL(@"Part of this Live Photo is already in Google Photos, so it cannot be added as a "
                @"Live Photo."),
        @"upload_failed_retrying" : GSL(@"Upload failed. Retrying automatically."),
        @"waiting_for_native_auth" :
            GSL(@"Waiting for your Google sign-in. Keep Google Photos open."),
        @"import_interrupted" : GSL(@"Preparation was interrupted. Choose the item again."),
    };
    NSString *text = [error isKindOfClass:NSString.class] ? texts[error] : nil;
    return text ?: GSL(@"Upload failed.");
}

@interface GSProblemsController ()
@property (nonatomic, strong) NSArray<NSDictionary *> *problems;
@property (nonatomic, strong) NSDictionary<NSString *, PHAsset *> *assets;
@property (nonatomic, strong) PHCachingImageManager *images;
@property (nonatomic, strong) NSTimer *timer;
@property (nonatomic) BOOL loading;
@property (nonatomic) BOOL busy;
@property (nonatomic, copy) NSString *summary;
@end

@implementation GSProblemsController
- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = GSL(@"Problems");
    self.images = [PHCachingImageManager new];
    self.problems = @[];
    self.tableView.rowHeight = UITableViewAutomaticDimension;
    self.tableView.estimatedRowHeight = 80;
    self.navigationItem.rightBarButtonItem =
        [[UIBarButtonItem alloc] initWithTitle:GSL(@"Retry all")
                                         style:UIBarButtonItemStylePlain
                                        target:self
                                        action:@selector(retryAll)];
    [self reload];
}
- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    __weak GSProblemsController *weak = self;
    self.timer = [NSTimer scheduledTimerWithTimeInterval:3
                                                 repeats:YES
                                                   block:^(NSTimer *timer) {
                                                       [weak reload];
                                                   }];
}
- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    [self.timer invalidate];
    self.timer = nil;
}
- (void)reload {
    if (self.loading || self.busy || self.presentedViewController)
        return;
    self.loading = YES;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        NSMutableArray *jobs = [NSMutableArray array];
        NSInteger cursor = 0;
        BOOL failed = NO;
        while (cursor >= 0) {
            NSDictionary *page = GSRequest(@{@"op" : @"problems", @"cursor" : @(cursor)}, nil);
            if (!page) {
                failed = YES;
                break;
            }
            NSArray *items = page[@"jobs"];
            if ([items isKindOfClass:NSArray.class])
                for (NSDictionary *job in items)
                    if ([job isKindOfClass:NSDictionary.class] && GSIsProblem(job))
                        [jobs addObject:job];
            id next = page[@"next"];
            NSInteger following = [next isKindOfClass:NSNumber.class] ? [next integerValue] : -1;
            cursor = following > cursor ? following : -1;
        }
        NSMutableArray *identifiers = [NSMutableArray array];
        for (NSDictionary *job in jobs)
            if ([job[@"asset"] isKindOfClass:NSString.class] && [job[@"asset"] length])
                [identifiers addObject:job[@"asset"]];
        NSMutableDictionary *assets = [NSMutableDictionary dictionary];
        if (identifiers.count && GSLibraryAccess()) {
            PHFetchResult *found = [PHAsset fetchAssetsWithLocalIdentifiers:identifiers
                                                                    options:nil];
            [found enumerateObjectsUsingBlock:^(PHAsset *asset, NSUInteger i, BOOL *stop) {
                assets[asset.localIdentifier] = asset;
            }];
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            self.loading = NO;
            if (self.busy)
                return;
            self.summary =
                failed       ? GSL(@"Pixel request failed. Check the account, storage and queue in "
                                         @"this app.")
                : jobs.count ? [NSString stringWithFormat:GSL(@"%lu uploads need attention"),
                                                          (unsigned long)jobs.count]
                             : GSL(@"No problems. Every upload finished or is on its way.");
            BOOL changed = ![self.problems isEqual:jobs];
            self.problems = jobs;
            self.assets = assets;
            self.navigationItem.rightBarButtonItem.enabled = jobs.count > 0;
            if (changed)
                [self.tableView reloadData];
            else
                [self.tableView reloadSections:[NSIndexSet indexSetWithIndex:0]
                              withRowAnimation:UITableViewRowAnimationNone];
        });
    });
}
- (void)send:(NSDictionary *)request {
    if (self.busy)
        return;
    self.busy = YES;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        NSError *error = nil;
        NSDictionary *reply = GSRequest(request, &error);
        dispatch_async(dispatch_get_main_queue(), ^{
            self.busy = NO;
            if (!reply)
                GSShowMessage(self, GSL(@"Problems"), error.localizedDescription);
            [self reload];
        });
    });
}
- (void)retryAll {
    [self send:@{@"op" : @"retry_failed"}];
}
- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    return self.problems.count;
}
- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    return self.summary;
}
- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section {
    return GSL(@"Retry all retries failed uploads. Items that retry automatically need no action.");
}
- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)path {
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"job"];
    if (!cell)
        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle
                                      reuseIdentifier:@"job"];
    NSDictionary *job = self.problems[path.row];
    NSArray *resources = job[@"resources"];
    NSString *name = [resources isKindOfClass:NSArray.class] ? resources.firstObject[@"name"] : nil;
    cell.textLabel.text = [name isKindOfClass:NSString.class] ? name : GSL(@"Media");
    NSString *attempts =
        [NSString stringWithFormat:GSL(@"Attempts: %ld"), (long)[job[@"attempts"] integerValue]];
    cell.detailTextLabel.text = [NSString stringWithFormat:@"%@\n%@", GSProblemText(job), attempts];
    cell.detailTextLabel.numberOfLines = 0;
    cell.detailTextLabel.textColor =
        [job[@"state"] isEqual:@"failed"] ? UIColor.systemRedColor : UIColor.secondaryLabelColor;
    cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
    GSLoadThumbnail(self.images, self.assets[job[@"asset"] ?: @""], cell);
    return cell;
}
- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)path {
    [tableView deselectRowAtIndexPath:path animated:YES];
    NSDictionary *job = self.problems[path.row];
    NSString *identifier = job[@"id"];
    if (![identifier isKindOfClass:NSString.class])
        return;
    UIAlertController *sheet =
        [UIAlertController alertControllerWithTitle:GSProblemText(job)
                                            message:nil
                                     preferredStyle:UIAlertControllerStyleActionSheet];
    if ([job[@"state"] isEqual:@"failed"])
        [sheet addAction:[UIAlertAction
                             actionWithTitle:GSL(@"Retry")
                                       style:UIAlertActionStyleDefault
                                     handler:^(UIAlertAction *action) {
                                         [self send:@{@"op" : @"retry", @"id" : identifier}];
                                     }]];
    PHAsset *asset = self.assets[job[@"asset"] ?: @""];
    if (asset)
        [sheet addAction:[UIAlertAction
                             actionWithTitle:GSL(@"Photo details")
                                       style:UIAlertActionStyleDefault
                                     handler:^(UIAlertAction *action) {
                                         [self.navigationController
                                             pushViewController:[[GSPhotoDetailsController alloc]
                                                                    initWithAsset:asset]
                                                       animated:YES];
                                     }]];
    [sheet addAction:[UIAlertAction actionWithTitle:GSL(@"Remove from queue")
                                              style:UIAlertActionStyleDestructive
                                            handler:^(UIAlertAction *action) {
                                                [self
                                                    send:@{@"op" : @"cancel", @"id" : identifier}];
                                            }]];
    [sheet addAction:[UIAlertAction actionWithTitle:GSL(@"Close")
                                              style:UIAlertActionStyleCancel
                                            handler:nil]];
    UITableViewCell *cell = [tableView cellForRowAtIndexPath:path];
    if (sheet.popoverPresentationController && cell) {
        sheet.popoverPresentationController.sourceView = cell;
        sheet.popoverPresentationController.sourceRect = cell.bounds;
    }
    [self presentViewController:sheet animated:YES completion:nil];
}
@end

#pragma mark - Integrity report
// Checks assets with Google one by one (exact file match), off main. progress gets a
// summary line about twice a second; done runs on main with a problem text or nil.
static void GSCheckAssetsWithGoogle(NSArray<PHAsset *> *assets, BOOL allowNetwork,
                                    BOOL (^stop)(void), void (^progress)(NSString *line),
                                    void (^done)(NSString *problem, NSUInteger found,
                                                 NSUInteger missing)) {
    NSArray *selection = [assets copy];
    GSKeepAwake(YES);
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        NSUInteger checked = 0, found = 0, missing = 0, unavailable = 0;
        NSTimeInterval lastRedraw = 0;
        NSString *problem = nil;
        for (PHAsset *asset in selection) {
            @autoreleasepool {
                if (stop())
                    break;
                NSError *error = nil;
                GSLibraryStatus status = GSCheckAssetWithGoogle(asset, allowNetwork, stop, &error);
                checked++;
                if (status == GSLibraryStatusVerified)
                    found++;
                else if (status == GSLibraryStatusMissing)
                    missing++;
                else {
                    unavailable++;
                    if ([error.domain isEqual:@"Gunshot"] && error.code == 1) {
                        problem = error.localizedDescription; // The queue is unreachable.
                        break;
                    }
                }
                if (checked % 25 == 0)
                    [GSAuditStore.shared save];
                NSTimeInterval now = NSProcessInfo.processInfo.systemUptime;
                if (now - lastRedraw < 0.5 && checked < selection.count)
                    continue;
                lastRedraw = now;
                NSString *line = [NSString
                    stringWithFormat:GSL(@"Checked %lu of %lu · In Google Photos %lu · Not found "
                                         @"%lu · Could not check %lu"),
                                     (unsigned long)checked, (unsigned long)selection.count,
                                     (unsigned long)found, (unsigned long)missing,
                                     (unsigned long)unavailable];
                dispatch_async(dispatch_get_main_queue(), ^{
                    progress(line);
                });
            }
        }
        [GSAuditStore.shared save];
        dispatch_async(dispatch_get_main_queue(), ^{
            GSKeepAwake(NO);
            done(problem, found, missing);
        });
    });
}
// Asks whether to include items stored only in iCloud, then runs the check.
static void GSAskToCheck(UIViewController *controller, void (^start)(BOOL allowNetwork)) {
    UIAlertController *alert = [UIAlertController
        alertControllerWithTitle:GSL(@"Check with Google")
                         message:GSL(@"Each item is read and its exact file fingerprint is looked "
                                     @"up in your Google Photos library. Nothing is uploaded or "
                                     @"changed. An item edited in a different way than the copy "
                                     @"in Google Photos is reported as not found.")
                  preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:GSL(@"Only items on this iPhone")
                                              style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction *action) {
                                                start(NO);
                                            }]];
    [alert addAction:[UIAlertAction actionWithTitle:GSL(@"Include items stored in iCloud")
                                              style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction *action) {
                                                start(YES);
                                            }]];
    [alert addAction:[UIAlertAction actionWithTitle:GSL(@"Cancel")
                                              style:UIAlertActionStyleCancel
                                            handler:nil]];
    [controller presentViewController:alert animated:YES completion:nil];
}

// Items Pixel uploaded that Check with Google did not find afterwards.
@interface GSIntegrityListController : GSLibraryTableController
@property (nonatomic, strong) NSArray<PHAsset *> *assets;
@property (nonatomic, strong) PHCachingImageManager *images;
@property (nonatomic, copy) NSString *summary;
@property (nonatomic) BOOL checking;
@property (atomic) BOOL stopRequested;
@property (nonatomic, copy) void (^changed)(void);
@end
@implementation GSIntegrityListController
- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = GSL(@"Not found after upload");
    self.images = [PHCachingImageManager new];
    self.tableView.rowHeight = UITableViewAutomaticDimension;
    self.tableView.estimatedRowHeight = 72;
    self.summary = [NSString
        stringWithFormat:GSL(@"%lu items Pixel uploaded were not found by Check with Google "
                             @"afterwards. They may have been deleted from Google Photos."),
                         (unsigned long)self.assets.count];
    self.navigationItem.rightBarButtonItem =
        [[UIBarButtonItem alloc] initWithTitle:GSL(@"Actions")
                                         style:UIBarButtonItemStylePlain
                                        target:self
                                        action:@selector(showActions:)];
}
- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    if (self.isMovingFromParentViewController)
        self.stopRequested = YES;
}
- (void)showActions:(UIBarButtonItem *)item {
    UIAlertController *sheet =
        [UIAlertController alertControllerWithTitle:nil
                                            message:nil
                                     preferredStyle:UIAlertControllerStyleActionSheet];
    if (self.checking)
        [sheet addAction:[UIAlertAction actionWithTitle:GSL(@"Stop checking")
                                                  style:UIAlertActionStyleDestructive
                                                handler:^(UIAlertAction *action) {
                                                    self.stopRequested = YES;
                                                }]];
    else if (self.assets.count) {
        [sheet addAction:[UIAlertAction
                             actionWithTitle:[NSString
                                                 stringWithFormat:GSL(@"Upload %lu again with "
                                                                      @"Pixel"),
                                                                  (unsigned long)self.assets.count]
                                       style:UIAlertActionStyleDefault
                                     handler:^(UIAlertAction *action) {
                                         [self confirmUpload:self.assets];
                                     }]];
        [sheet addAction:[UIAlertAction actionWithTitle:GSL(@"Check again with Google…")
                                                  style:UIAlertActionStyleDefault
                                                handler:^(UIAlertAction *action) {
                                                    [self checkAgain:self.assets];
                                                }]];
    }
    [sheet addAction:[UIAlertAction actionWithTitle:GSL(@"Cancel")
                                              style:UIAlertActionStyleCancel
                                            handler:nil]];
    GSPresentSheet(self, sheet, item);
}
- (void)confirmUpload:(NSArray<PHAsset *> *)assets {
    UIAlertController *alert = [UIAlertController
        alertControllerWithTitle:GSL(@"Upload again")
                         message:GSL(@"Pixel uploads these items again even though it uploaded "
                                     @"them before. If Google Photos still has a copy that was "
                                     @"changed (for example edited), you may get a duplicate.")
                  preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:GSL(@"Cancel")
                                              style:UIAlertActionStyleCancel
                                            handler:nil]];
    __weak GSIntegrityListController *weak = self;
    [alert addAction:[UIAlertAction
                         actionWithTitle:GSL(@"Upload again")
                                   style:UIAlertActionStyleDefault
                                 handler:^(UIAlertAction *action) {
                                     GSUploadAssetsWithOptions(
                                         weak, assets,
                                         @{@"reupload" : @YES},
                                         ^(NSDictionary *state) {
                                             GSIntegrityListController *view = weak;
                                             if (!view)
                                                 return;
                                             view.summary = [NSString
                                                 stringWithFormat:
                                                     GSL(@"Queued %lu / %lu · Failed %lu · "
                                                         @"Remaining %lu"),
                                                     [state[@"queued"] unsignedLongValue],
                                                     [state[@"total"] unsignedLongValue],
                                                     [state[@"failed"] unsignedLongValue],
                                                     [state[@"remaining"] unsignedLongValue]];
                                             [view.tableView reloadData];
                                             if (![state[@"active"] boolValue] && view.changed)
                                                 view.changed();
                                         });
                                 }]];
    [self presentViewController:alert animated:YES completion:nil];
}
- (void)checkAgain:(NSArray<PHAsset *> *)assets {
    __weak GSIntegrityListController *weak = self;
    GSAskToCheck(self, ^(BOOL allowNetwork) {
        GSIntegrityListController *view = weak;
        if (!view || view.checking)
            return;
        view.checking = YES;
        view.stopRequested = NO;
        GSCheckAssetsWithGoogle(
            assets, allowNetwork,
            ^BOOL {
                return weak == nil || weak.stopRequested;
            },
            ^(NSString *line) {
                weak.summary = line;
                [weak.tableView reloadData];
            },
            ^(NSString *problem, NSUInteger found, NSUInteger missing) {
                GSIntegrityListController *strong = weak;
                if (!strong)
                    return;
                strong.checking = NO;
                if (problem)
                    GSShowMessage(strong, GSL(@"Check with Google"), problem);
                if (strong.changed)
                    strong.changed();
            });
    });
}
- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    return self.assets.count;
}
- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    return self.summary;
}
- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)path {
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"asset"];
    if (!cell)
        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle
                                      reuseIdentifier:@"asset"];
    PHAsset *asset = self.assets[path.row];
    cell.textLabel.text =
        [NSString stringWithFormat:@"%@ · %@", GSKindText(asset), GSDateText(asset.creationDate)];
    cell.detailTextLabel.text = GSL(@"Uploaded by Pixel · Not found by Check with Google");
    cell.detailTextLabel.textColor = UIColor.systemRedColor;
    cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
    GSLoadThumbnail(self.images, asset, cell);
    return cell;
}
- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)path {
    [tableView deselectRowAtIndexPath:path animated:YES];
    PHAsset *asset = self.assets[path.row];
    UIAlertController *sheet =
        [UIAlertController alertControllerWithTitle:GSDateText(asset.creationDate)
                                            message:nil
                                     preferredStyle:UIAlertControllerStyleActionSheet];
    if (!self.checking) {
        [sheet addAction:[UIAlertAction actionWithTitle:GSL(@"Upload again")
                                                  style:UIAlertActionStyleDefault
                                                handler:^(UIAlertAction *action) {
                                                    [self confirmUpload:@[ asset ]];
                                                }]];
        [sheet addAction:[UIAlertAction actionWithTitle:GSL(@"Check again with Google…")
                                                  style:UIAlertActionStyleDefault
                                                handler:^(UIAlertAction *action) {
                                                    [self checkAgain:@[ asset ]];
                                                }]];
    }
    [sheet addAction:[UIAlertAction
                         actionWithTitle:GSL(@"Photo details")
                                   style:UIAlertActionStyleDefault
                                 handler:^(UIAlertAction *action) {
                                     [self.navigationController
                                         pushViewController:[[GSPhotoDetailsController alloc]
                                                                initWithAsset:asset]
                                                   animated:YES];
                                 }]];
    [sheet addAction:[UIAlertAction actionWithTitle:GSL(@"Cancel")
                                              style:UIAlertActionStyleCancel
                                            handler:nil]];
    UITableViewCell *cell = [tableView cellForRowAtIndexPath:path];
    if (sheet.popoverPresentationController && cell) {
        sheet.popoverPresentationController.sourceView = cell;
        sheet.popoverPresentationController.sourceRect = cell.bounds;
    }
    [self presentViewController:sheet animated:YES completion:nil];
}
@end

@interface GSIntegrityController ()
@property (nonatomic, strong) NSDictionary *queue;
@property (nonatomic) BOOL queueFailed;
@property (nonatomic) NSUInteger uploaded, confirmed, gone;
@property (nonatomic, strong) NSArray<PHAsset *> *notFound, *unchecked;
@property (nonatomic, copy) NSString *summary;
@property (nonatomic) BOOL loading, busy, checking, libraryDenied;
@property (atomic) BOOL stopRequested;
@end
@implementation GSIntegrityController
- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = GSL(@"Integrity report");
    self.tableView.rowHeight = UITableViewAutomaticDimension;
    self.tableView.estimatedRowHeight = 52;
    self.notFound = self.unchecked = @[];
    self.navigationItem.rightBarButtonItem =
        [[UIBarButtonItem alloc] initWithTitle:GSL(@"Refresh")
                                         style:UIBarButtonItemStylePlain
                                        target:self
                                        action:@selector(reload)];
    [self reload];
}
- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    if (self.isMovingFromParentViewController)
        self.stopRequested = YES;
}
- (void)reload {
    if (self.loading || self.checking || self.busy)
        return;
    self.loading = YES;
    [self.tableView reloadData];
    BOOL access = GSLibraryAccess();
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSDictionary *queue = GSRequest(@{@"op" : @"integrity"}, nil);
        GSHistoryIndex *history = access ? [GSHistoryIndex fetchFromQueue] : nil;
        NSUInteger uploaded = 0, confirmed = 0, gone = 0;
        NSMutableArray *notFound = [NSMutableArray array], *unchecked = [NSMutableArray array];
        if (history) {
            PHFetchResult<PHAsset *> *library = GSFetchLibrary();
            NSMutableSet<NSString *> *present = [NSMutableSet setWithCapacity:library.count];
            for (NSUInteger i = 0; i < library.count; i++) {
                @autoreleasepool {
                    PHAsset *asset = library[i];
                    [present addObject:asset.localIdentifier];
                    NSTimeInterval upload = [history exactUploadTimeForAsset:asset
                                                                 fullQuality:NULL];
                    if (upload <= 0)
                        continue;
                    uploaded++;
                    NSTimeInterval checkedAt = 0;
                    GSLibraryStatus audit = [GSAuditStore.shared statusForAsset:asset
                                                                      checkedAt:&checkedAt];
                    // Only a check made after the upload says anything about it.
                    if (checkedAt >= upload && audit == GSLibraryStatusVerified)
                        confirmed++;
                    else if (checkedAt >= upload && audit == GSLibraryStatusMissing)
                        [notFound addObject:asset];
                    else
                        [unchecked addObject:asset];
                }
            }
            for (NSString *identifier in history.uploadedAssetIdentifiers)
                if (![present containsObject:identifier])
                    gone++;
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            self.loading = NO;
            self.queue = [queue isKindOfClass:NSDictionary.class] ? queue : nil;
            self.queueFailed = self.queue == nil;
            self.libraryDenied = !access;
            self.uploaded = uploaded;
            self.confirmed = confirmed;
            self.gone = gone;
            self.notFound = notFound;
            self.unchecked = unchecked;
            self.summary = nil;
            [self.tableView reloadData];
        });
    });
}
- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
    return 2;
}
- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    if (self.loading)
        return section == 0 ? 1 : 0;
    if (section == 0)
        return self.queueFailed ? 1 : 4;
    return self.libraryDenied ? 1 : 5;
}
- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    if (section == 0)
        return GSL(@"Upload queue");
    return self.checking ? self.summary : GSL(@"Google Photos");
}
- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section {
    if (section == 0)
        return GSL(@"Missing or damaged files: uploads whose copy in Pixel's queue is gone, so "
                   @"they can never finish. Leftover files: copies no upload uses, taking space "
                   @"on this iPhone.");
    return GSL(@"An upload is confirmed only by Check with Google, which looks up each item's "
               @"exact file in your Google Photos library. Google does not tell Pixel whether an "
               @"item uses your storage; see the item's info in Google Photos (\"No storage "
               @"used\").");
}
- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)path {
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"row"];
    if (!cell)
        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleValue1
                                      reuseIdentifier:@"row"];
    cell.textLabel.numberOfLines = 0;
    cell.textLabel.textColor = UIColor.labelColor;
    cell.accessoryType = UITableViewCellAccessoryNone;
    cell.selectionStyle = UITableViewCellSelectionStyleNone;
    NSString * (^number)(NSUInteger) = ^NSString *(NSUInteger n) {
        return [NSNumberFormatter localizedStringFromNumber:@(n)
                                                numberStyle:NSNumberFormatterDecimalStyle];
    };
    BOOL action = NO;
    if (self.loading) {
        cell.textLabel.text = GSL(@"Checking your library…");
        cell.detailTextLabel.text = nil;
        return cell;
    }
    if (path.section == 0) {
        if (self.queueFailed) {
            cell.textLabel.text =
                GSL(@"Pixel request failed. Check the account, storage and queue in this app.");
            cell.detailTextLabel.text = nil;
            return cell;
        }
        NSUInteger damaged = [self.queue[@"damaged"] unsignedIntegerValue],
                   leftover = [self.queue[@"leftover"] unsignedIntegerValue];
        switch (path.row) {
        case 0:
            cell.textLabel.text = GSL(@"Unfinished uploads");
            cell.detailTextLabel.text = number([self.queue[@"unfinished"] unsignedIntegerValue]);
            break;
        case 1:
            cell.textLabel.text = GSL(@"Missing or damaged queue files");
            cell.detailTextLabel.text = number(damaged);
            action = damaged > 0;
            break;
        case 2:
            cell.textLabel.text = GSL(@"Leftover queue files");
            cell.detailTextLabel.text =
                leftover
                    ? [NSString
                          stringWithFormat:@"%@ · %@", number(leftover),
                                           GSBytes([self.queue[@"leftoverBytes"] longLongValue])]
                    : number(0);
            action = leftover > 0;
            break;
        default:
            cell.textLabel.text = GSL(@"Remembered uploads");
            cell.detailTextLabel.text = number([self.queue[@"remembered"] unsignedIntegerValue]);
            break;
        }
    } else {
        if (self.libraryDenied) {
            cell.textLabel.text = GSL(@"Allow access to your photo library.");
            cell.detailTextLabel.text = nil;
            return cell;
        }
        switch (path.row) {
        case 0:
            cell.textLabel.text = GSL(@"Uploaded by Pixel");
            cell.detailTextLabel.text = number(self.uploaded);
            break;
        case 1:
            cell.textLabel.text = GSL(@"Found by Check with Google");
            cell.detailTextLabel.text = number(self.confirmed);
            break;
        case 2:
            cell.textLabel.text = GSL(@"Not found after upload");
            cell.detailTextLabel.text = number(self.notFound.count);
            action = self.notFound.count > 0;
            if (action)
                cell.textLabel.textColor = UIColor.systemRedColor;
            break;
        case 3:
            cell.textLabel.text = GSL(@"Not checked since upload");
            cell.detailTextLabel.text = number(self.unchecked.count);
            action = self.unchecked.count > 0 && !self.checking;
            break;
        default:
            cell.textLabel.text = GSL(@"Uploaded, no longer on this iPhone");
            cell.detailTextLabel.text = number(self.gone);
            break;
        }
    }
    if (action) {
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
        cell.selectionStyle = UITableViewCellSelectionStyleDefault;
    }
    return cell;
}
- (void)fix:(NSString *)kind title:(NSString *)title message:(NSString *)message {
    UIAlertController *alert =
        [UIAlertController alertControllerWithTitle:title
                                            message:message
                                     preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:GSL(@"Cancel")
                                              style:UIAlertActionStyleCancel
                                            handler:nil]];
    [alert
        addAction:[UIAlertAction
                      actionWithTitle:GSL(@"Remove")
                                style:UIAlertActionStyleDestructive
                              handler:^(UIAlertAction *action) {
                                  if (self.busy)
                                      return;
                                  self.busy = YES;
                                  dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
                                      NSError *error = nil;
                                      NSDictionary *reply = GSRequest(
                                          @{@"op" : @"integrity_fix", @"id" : kind}, &error);
                                      dispatch_async(dispatch_get_main_queue(), ^{
                                          self.busy = NO;
                                          if (!reply)
                                              GSShowMessage(self, title,
                                                            error.localizedDescription);
                                          [self reload];
                                      });
                                  });
                              }]];
    [self presentViewController:alert animated:YES completion:nil];
}
- (void)checkUnchecked:(NSArray<PHAsset *> *)assets {
    __weak GSIntegrityController *weak = self;
    GSAskToCheck(self, ^(BOOL allowNetwork) {
        GSIntegrityController *view = weak;
        if (!view || view.checking || view.loading)
            return;
        view.checking = YES;
        view.stopRequested = NO;
        view.summary = GSL(@"Checking your library…");
        view.navigationItem.rightBarButtonItem =
            [[UIBarButtonItem alloc] initWithTitle:GSL(@"Stop checking")
                                             style:UIBarButtonItemStylePlain
                                            target:view
                                            action:@selector(stopChecking)];
        [view.tableView reloadData];
        GSCheckAssetsWithGoogle(
            assets, allowNetwork,
            ^BOOL {
                return weak == nil || weak.stopRequested;
            },
            ^(NSString *line) {
                weak.summary = line;
                [weak.tableView reloadData];
            },
            ^(NSString *problem, NSUInteger found, NSUInteger missing) {
                GSIntegrityController *strong = weak;
                if (!strong)
                    return;
                strong.checking = NO;
                strong.navigationItem.rightBarButtonItem =
                    [[UIBarButtonItem alloc] initWithTitle:GSL(@"Refresh")
                                                     style:UIBarButtonItemStylePlain
                                                    target:strong
                                                    action:@selector(reload)];
                if (problem)
                    GSShowMessage(strong, GSL(@"Check with Google"), problem);
                [strong reload];
            });
    });
}
- (void)stopChecking {
    self.stopRequested = YES;
}
- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)path {
    [tableView deselectRowAtIndexPath:path animated:YES];
    if (self.loading || self.busy || self.checking)
        return;
    if (path.section == 0 && !self.queueFailed) {
        NSUInteger damaged = [self.queue[@"damaged"] unsignedIntegerValue],
                   leftover = [self.queue[@"leftover"] unsignedIntegerValue];
        if (path.row == 1 && damaged)
            [self fix:@"damaged"
                  title:GSL(@"Missing or damaged queue files")
                message:[NSString
                            stringWithFormat:GSL(@"Remove %lu uploads that can no longer be "
                                                 @"sent? The photos stay on this iPhone; upload "
                                                 @"them again from Not backed up."),
                                             (unsigned long)damaged]];
        else if (path.row == 2 && leftover)
            [self fix:@"leftover"
                  title:GSL(@"Leftover queue files")
                message:[NSString
                            stringWithFormat:GSL(@"Delete %@ of copies no upload uses? Your "
                                                 @"photos and queued uploads are not affected."),
                                             GSBytes(
                                                 [self.queue[@"leftoverBytes"] longLongValue])]];
        return;
    }
    if (path.section != 1 || self.libraryDenied)
        return;
    if (path.row == 2 && self.notFound.count) {
        GSIntegrityListController *list = [GSIntegrityListController new];
        list.assets = self.notFound;
        __weak GSIntegrityController *weak = self;
        list.changed = ^{
            [weak reload];
        };
        [self.navigationController pushViewController:list animated:YES];
    } else if (path.row == 3 && self.unchecked.count) {
        UIAlertController *sheet =
            [UIAlertController alertControllerWithTitle:GSL(@"Not checked since upload")
                                                message:nil
                                         preferredStyle:UIAlertControllerStyleActionSheet];
        NSArray *unchecked = self.unchecked;
        if (unchecked.count > 100)
            [sheet addAction:[UIAlertAction
                                 actionWithTitle:GSL(@"Check the newest 100…")
                                           style:UIAlertActionStyleDefault
                                         handler:^(UIAlertAction *action) {
                                             [self
                                                 checkUnchecked:[unchecked
                                                                    subarrayWithRange:NSMakeRange(
                                                                                          0, 100)]];
                                         }]];
        [sheet
            addAction:[UIAlertAction
                          actionWithTitle:[NSString stringWithFormat:GSL(@"Check all %lu…"),
                                                                     (unsigned long)unchecked.count]
                                    style:UIAlertActionStyleDefault
                                  handler:^(UIAlertAction *action) {
                                      [self checkUnchecked:unchecked];
                                  }]];
        [sheet addAction:[UIAlertAction actionWithTitle:GSL(@"Cancel")
                                                  style:UIAlertActionStyleCancel
                                                handler:nil]];
        UITableViewCell *cell = [tableView cellForRowAtIndexPath:path];
        if (sheet.popoverPresentationController && cell) {
            sheet.popoverPresentationController.sourceView = cell;
            sheet.popoverPresentationController.sourceRect = cell.bounds;
        }
        [self presentViewController:sheet animated:YES completion:nil];
    }
}
@end

#pragma mark - Choose photos and videos
// One photo or video of the picker grid: thumbnail, selection mark, Pixel status badge,
// and a video's length.
@interface GSPhotoCell : UICollectionViewCell
@property (nonatomic, strong) UIImageView *picture, *mark, *badge;
@property (nonatomic, strong) UILabel *length;
@property (nonatomic, strong) UIView *shade;
@property (nonatomic, copy) NSString *assetID;
@property (nonatomic) PHImageRequestID request;
@property (nonatomic, weak) PHImageManager *manager;
@end
@implementation GSPhotoCell
- (instancetype)initWithFrame:(CGRect)frame {
    if ((self = [super initWithFrame:frame])) {
        self.contentView.backgroundColor = UIColor.secondarySystemFillColor;
        self.contentView.clipsToBounds = YES;
        _picture = [UIImageView new];
        _picture.contentMode = UIViewContentModeScaleAspectFill;
        _picture.clipsToBounds = YES;
        _shade = [UIView new];
        _shade.backgroundColor = [UIColor colorWithWhite:1 alpha:0.3];
        _mark = [UIImageView new];
        _badge = [UIImageView new];
        _length = [UILabel new];
        _length.font = [UIFont monospacedDigitSystemFontOfSize:11 weight:UIFontWeightSemibold];
        _length.textColor = UIColor.whiteColor;
        _length.shadowColor = [UIColor colorWithWhite:0 alpha:0.6];
        _length.shadowOffset = CGSizeMake(0, 1);
        for (UIView *view in @[ _picture, _shade, _length, _badge, _mark ])
            [self.contentView addSubview:view];
        _request = PHInvalidImageRequestID;
        self.isAccessibilityElement = YES;
        self.accessibilityTraits = UIAccessibilityTraitButton;
    }
    return self;
}
- (void)layoutSubviews {
    [super layoutSubviews];
    CGRect bounds = self.contentView.bounds;
    self.picture.frame = bounds;
    self.shade.frame = bounds;
    self.mark.frame = CGRectMake(CGRectGetMaxX(bounds) - 26, 4, 22, 22);
    self.badge.frame = CGRectMake(CGRectGetMaxX(bounds) - 21, CGRectGetMaxY(bounds) - 21, 17, 17);
    self.length.frame = CGRectMake(5, CGRectGetMaxY(bounds) - 18, bounds.size.width - 30, 14);
}
- (void)prepareForReuse {
    [super prepareForReuse];
    if (self.request != PHInvalidImageRequestID)
        [self.manager cancelImageRequest:self.request];
    self.request = PHInvalidImageRequestID;
    self.assetID = nil;
    self.picture.image = nil;
}
@end

// Uploads, queued and checked items are already in Google Photos (or about to be).
static BOOL GSStatusHasCopy(GSLibraryStatus status) {
    return status == GSLibraryStatusUploaded || status == GSLibraryStatusVerified ||
           status == GSLibraryStatusQueued;
}
static NSString *GSVideoLength(NSTimeInterval seconds) {
    long total = lround(MAX(seconds, 0));
    return total >= 3600 ? [NSString stringWithFormat:@"%ld:%02ld:%02ld", total / 3600,
                                                      total / 60 % 60, total % 60]
                         : [NSString stringWithFormat:@"%ld:%02ld", total / 60, total % 60];
}

@interface GSPhotoPickerController () <UICollectionViewDelegateFlowLayout>
@property (nonatomic, copy) void (^upload)(PHFetchResult<PHAsset *> *, NSArray<NSNumber *> *);
@property (nonatomic, strong) PHFetchResult<PHAsset *> *library;
@property (nonatomic, strong) NSMutableIndexSet *chosen;
// One GSLibraryStatus per item (bytes), filled in from the history; nil until loaded.
@property (nonatomic, strong) NSData *statuses;
@property (nonatomic, strong) PHCachingImageManager *images;
@property (nonatomic) NSUInteger anchor; // The last item tapped, for a range.
// The item a touch and hold just selected: its release must not toggle it again.
@property (nonatomic) NSUInteger heldIndex;
@property (nonatomic) NSTimeInterval heldAt;
@property (nonatomic) BOOL checking;
@property (nonatomic) NSUInteger statusGeneration;
@property (atomic) BOOL stopRequested;
@property (nonatomic, copy) NSString *progressLine;
@property (nonatomic, strong) UIBarButtonItem *selectItem, *checkItem, *uploadItem;
@end

@implementation GSPhotoPickerController
- (instancetype)initWithUpload:(void (^)(PHFetchResult<PHAsset *> *library,
                                         NSArray<NSNumber *> *indexes))upload {
    UICollectionViewFlowLayout *layout = [UICollectionViewFlowLayout new];
    layout.minimumInteritemSpacing = 2;
    layout.minimumLineSpacing = 2;
    if ((self = [super initWithCollectionViewLayout:layout])) {
        _upload = [upload copy];
        _chosen = [NSMutableIndexSet indexSet];
        _anchor = NSNotFound;
        _heldIndex = NSNotFound;
        _images = [PHCachingImageManager new];
    }
    return self;
}
- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = GSL(@"Choose photos and videos");
    self.collectionView.backgroundColor = UIColor.systemBackgroundColor;
    self.collectionView.alwaysBounceVertical = YES;
    [self.collectionView registerClass:GSPhotoCell.class forCellWithReuseIdentifier:@"photo"];
    UILongPressGestureRecognizer *range =
        [[UILongPressGestureRecognizer alloc] initWithTarget:self action:@selector(selectRange:)];
    [self.collectionView addGestureRecognizer:range];
    self.selectItem = [[UIBarButtonItem alloc] initWithTitle:GSL(@"Select") menu:nil];
    self.navigationItem.rightBarButtonItem = self.selectItem;
    self.checkItem = [[UIBarButtonItem alloc] initWithTitle:GSL(@"Check with Google…")
                                                      style:UIBarButtonItemStylePlain
                                                     target:self
                                                     action:@selector(check)];
    self.uploadItem = [[UIBarButtonItem alloc] initWithTitle:GSL(@"Upload")
                                                       style:UIBarButtonItemStyleDone
                                                      target:self
                                                      action:@selector(confirmUpload)];
    self.toolbarItems = @[
        self.checkItem,
        [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemFlexibleSpace
                                                      target:nil
                                                      action:nil],
        self.uploadItem
    ];
    self.library = GSFetchLibrary();
    [self updateButtons];
    [self loadStatuses];
}
- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [self.navigationController setToolbarHidden:NO animated:animated];
}
- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    [self.navigationController setToolbarHidden:YES animated:animated];
    if (self.isMovingFromParentViewController)
        self.stopRequested = YES;
}
- (void)viewWillTransitionToSize:(CGSize)size
       withTransitionCoordinator:(id<UIViewControllerTransitionCoordinator>)coordinator {
    [super viewWillTransitionToSize:size withTransitionCoordinator:coordinator];
    [self.collectionViewLayout invalidateLayout];
}
- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    UIEdgeInsets insets = self.collectionView.adjustedContentInset;
    CGFloat width = self.collectionView.bounds.size.width - insets.left - insets.right;
    UICollectionViewFlowLayout *layout = (UICollectionViewFlowLayout *)self.collectionViewLayout;
    NSUInteger columns = MAX((NSUInteger)4, (NSUInteger)(width / 110));
    CGFloat side = floor((width - 2 * (columns - 1)) / columns);
    if (side > 0 && fabs(layout.itemSize.width - side) > 0.5)
        layout.itemSize = CGSizeMake(side, side);
}
// Each item's Pixel status, from the upload history and Check with Google, off main.
- (void)loadStatuses {
    PHFetchResult<PHAsset *> *library = self.library;
    NSUInteger generation = ++self.statusGeneration;
    __weak GSPhotoPickerController *weak = self;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        GSHistoryIndex *history = [GSHistoryIndex fetchFromQueue];
        NSMutableData *statuses = [NSMutableData dataWithLength:library.count];
        uint8_t *bytes = statuses.mutableBytes;
        for (NSUInteger i = 0; i < library.count; i++) {
            @autoreleasepool {
                bytes[i] = (uint8_t)GSStatusForAsset(library[i], history);
            }
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            GSPhotoPickerController *view = weak;
            if (!view || view.statusGeneration != generation || view.library != library)
                return;
            view.statuses = statuses;
            [view refreshVisible];
            [view updateButtons];
        });
    });
}
- (GSLibraryStatus)statusAt:(NSUInteger)index {
    if (index >= self.statuses.length)
        return GSLibraryStatusNone;
    return (GSLibraryStatus)((const uint8_t *)self.statuses.bytes)[index];
}
// Items whose status says Google Photos has (or will have) them.
- (NSIndexSet *)itemsWithCopyIn:(NSIndexSet *)indexes {
    NSMutableIndexSet *found = [NSMutableIndexSet indexSet];
    [indexes enumerateIndexesUsingBlock:^(NSUInteger i, BOOL *stop) {
        if (GSStatusHasCopy([self statusAt:i]))
            [found addIndex:i];
    }];
    return found;
}
- (void)updateButtons {
    NSUInteger count = self.library.count, chosen = self.chosen.count;
    __weak GSPhotoPickerController *weak = self;
    UIAction *all = [UIAction
        actionWithTitle:GSL(@"Select all")
                  image:[UIImage systemImageNamed:@"checkmark.circle"]
             identifier:nil
                handler:^(UIAction *action) {
                    [weak choose:[NSIndexSet indexSetWithIndexesInRange:NSMakeRange(0, count)]];
                }];
    UIAction *missing = [UIAction actionWithTitle:GSL(@"Select not backed up")
                                            image:[UIImage systemImageNamed:@"icloud.slash"]
                                       identifier:nil
                                          handler:^(UIAction *action) {
                                              GSPhotoPickerController *view = weak;
                                              NSMutableIndexSet *indexes =
                                                  [NSMutableIndexSet indexSet];
                                              for (NSUInteger i = 0; i < view.statuses.length; i++)
                                                  if (!GSStatusHasCopy([view statusAt:i]))
                                                      [indexes addIndex:i];
                                              [view choose:indexes];
                                          }];
    UIAction *none = [UIAction actionWithTitle:GSL(@"Deselect all")
                                         image:[UIImage systemImageNamed:@"circle"]
                                    identifier:nil
                                       handler:^(UIAction *action) {
                                           [weak choose:[NSIndexSet indexSet]];
                                       }];
    if (!count || chosen == count)
        all.attributes = UIMenuElementAttributesDisabled;
    if (!self.statuses)
        missing.attributes = UIMenuElementAttributesDisabled;
    if (!chosen)
        none.attributes = UIMenuElementAttributesDisabled;
    self.selectItem.menu = [UIMenu menuWithChildren:@[ all, missing, none ]];
    self.selectItem.enabled = count > 0;
    self.checkItem.title = self.checking ? GSL(@"Stop checking") : GSL(@"Check with Google…");
    self.checkItem.enabled = self.checking || (chosen > 0 && self.statuses);
    self.uploadItem.title =
        chosen ? [NSString stringWithFormat:GSL(@"Upload %lu selected"), (unsigned long)chosen]
               : GSL(@"Upload");
    self.uploadItem.enabled = chosen > 0 && !self.checking;
    if (self.checking)
        self.navigationItem.prompt = self.progressLine;
    else if (!count)
        self.navigationItem.prompt = GSL(@"No photos or videos were found in the selection.");
    else
        self.navigationItem.prompt = GSL(@"Tap to select · Touch and hold to select a range");
}
// Replaces the selection.
- (void)choose:(NSIndexSet *)indexes {
    [self.chosen removeAllIndexes];
    [self.chosen addIndexes:indexes];
    self.anchor = NSNotFound;
    [self refreshVisible];
    [self updateButtons];
}
- (void)refreshVisible {
    for (NSIndexPath *path in self.collectionView.indexPathsForVisibleItems) {
        GSPhotoCell *cell = (GSPhotoCell *)[self.collectionView cellForItemAtIndexPath:path];
        if ([cell isKindOfClass:GSPhotoCell.class])
            [self decorate:cell at:path.item];
    }
}
// Selection mark, status badge and description of the cell at index.
- (void)decorate:(GSPhotoCell *)cell at:(NSUInteger)index {
    BOOL selected = [self.chosen containsIndex:index];
    UIImageSymbolConfiguration *size =
        [UIImageSymbolConfiguration configurationWithPointSize:19
                                                        weight:UIImageSymbolWeightSemibold];
    if (selected) {
        cell.mark.image = [[UIImage systemImageNamed:@"checkmark.circle.fill"
                                   withConfiguration:size]
            imageByApplyingSymbolConfiguration:[UIImageSymbolConfiguration
                                                   configurationWithPaletteColors:@[
                                                       UIColor.whiteColor, self.view.tintColor
                                                   ]]];
    } else {
        cell.mark.image = [UIImage systemImageNamed:@"circle" withConfiguration:size];
        cell.mark.tintColor = UIColor.whiteColor;
    }
    cell.mark.layer.shadowColor = UIColor.blackColor.CGColor;
    cell.mark.layer.shadowOpacity = 0.35;
    cell.mark.layer.shadowRadius = 1.5;
    cell.mark.layer.shadowOffset = CGSizeZero;
    cell.shade.hidden = !selected;
    GSLibraryStatus status = [self statusAt:index];
    NSString *symbol = nil;
    UIColor *color = nil;
    if (status == GSLibraryStatusUploaded || status == GSLibraryStatusVerified) {
        symbol = @"checkmark.circle.fill";
        color = UIColor.systemGreenColor;
    } else if (status == GSLibraryStatusQueued) {
        symbol = @"clock.fill";
        color = UIColor.systemBlueColor;
    } else if (status == GSLibraryStatusFailed) {
        symbol = @"exclamationmark.circle.fill";
        color = UIColor.systemOrangeColor;
    }
    cell.badge.image =
        symbol ? [[UIImage systemImageNamed:symbol]
                     imageByApplyingSymbolConfiguration:[UIImageSymbolConfiguration
                                                            configurationWithPaletteColors:@[
                                                                UIColor.whiteColor, color
                                                            ]]]
               : nil;
    PHAsset *asset = index < self.library.count ? self.library[index] : nil;
    cell.accessibilityLabel =
        [NSString stringWithFormat:@"%@, %@, %@", GSKindText(asset), GSDateText(asset.creationDate),
                                   self.statuses ? GSLibraryStatusText(status) : GSL(@"Loading…")];
    cell.accessibilityTraits =
        UIAccessibilityTraitButton | (selected ? UIAccessibilityTraitSelected : 0);
}
- (NSInteger)collectionView:(UICollectionView *)view numberOfItemsInSection:(NSInteger)section {
    return self.library.count;
}
- (UICollectionViewCell *)collectionView:(UICollectionView *)view
                  cellForItemAtIndexPath:(NSIndexPath *)path {
    GSPhotoCell *cell = [view dequeueReusableCellWithReuseIdentifier:@"photo" forIndexPath:path];
    PHAsset *asset = self.library[path.item];
    NSString *identifier = asset.localIdentifier;
    cell.assetID = identifier;
    cell.manager = self.images;
    cell.length.text =
        asset.mediaType == PHAssetMediaTypeVideo ? GSVideoLength(asset.duration) : nil;
    [self decorate:cell at:path.item];
    PHImageRequestOptions *options = [PHImageRequestOptions new];
    options.deliveryMode = PHImageRequestOptionsDeliveryModeOpportunistic;
    options.resizeMode = PHImageRequestOptionsResizeModeFast;
    options.networkAccessAllowed = YES;
    CGFloat side =
        MAX(((UICollectionViewFlowLayout *)self.collectionViewLayout).itemSize.width, 50) *
        UIScreen.mainScreen.scale;
    __weak GSPhotoCell *weakCell = cell;
    cell.request = [self.images requestImageForAsset:asset
                                          targetSize:CGSizeMake(side, side)
                                         contentMode:PHImageContentModeAspectFill
                                             options:options
                                       resultHandler:^(UIImage *result, NSDictionary *info) {
                                           if (!result)
                                               return;
                                           dispatch_async(dispatch_get_main_queue(), ^{
                                               GSPhotoCell *shown = weakCell;
                                               if ([shown.assetID isEqual:identifier])
                                                   shown.picture.image = result;
                                           });
                                       }];
    return cell;
}
- (void)collectionView:(UICollectionView *)view didSelectItemAtIndexPath:(NSIndexPath *)path {
    [view deselectItemAtIndexPath:path animated:NO];
    NSUInteger index = path.item;
    BOOL held = index == self.heldIndex && NSProcessInfo.processInfo.systemUptime - self.heldAt < 3;
    self.heldIndex = NSNotFound;
    if (held)
        return;
    if ([self.chosen containsIndex:index])
        [self.chosen removeIndex:index];
    else
        [self.chosen addIndex:index];
    self.anchor = index;
    GSPhotoCell *cell = (GSPhotoCell *)[view cellForItemAtIndexPath:path];
    if ([cell isKindOfClass:GSPhotoCell.class])
        [self decorate:cell at:index];
    [self updateButtons];
}
// Touch and hold: selects everything between this item and the last one tapped.
- (void)selectRange:(UILongPressGestureRecognizer *)gesture {
    if (gesture.state != UIGestureRecognizerStateBegan)
        return;
    NSIndexPath *path =
        [self.collectionView indexPathForItemAtPoint:[gesture locationInView:self.collectionView]];
    if (!path)
        return;
    NSUInteger index = path.item;
    if (self.anchor == NSNotFound || self.anchor >= self.library.count)
        [self.chosen addIndex:index];
    else {
        NSUInteger first = MIN(self.anchor, index), last = MAX(self.anchor, index);
        [self.chosen addIndexesInRange:NSMakeRange(first, last - first + 1)];
    }
    self.anchor = index;
    self.heldIndex = index;
    self.heldAt = NSProcessInfo.processInfo.systemUptime;
    [[UIImpactFeedbackGenerator new] impactOccurred];
    [self refreshVisible];
    [self updateButtons];
}
// The chosen items' assets, in library order, off main.
- (void)chosenAssets:(NSIndexSet *)indexes completion:(void (^)(NSArray<PHAsset *> *assets))done {
    PHFetchResult<PHAsset *> *library = self.library;
    NSIndexSet *wanted = [indexes copy];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSArray<PHAsset *> *assets = [library objectsAtIndexes:wanted];
        dispatch_async(dispatch_get_main_queue(), ^{
            done(assets);
        });
    });
}
- (void)check {
    if (self.checking) {
        self.stopRequested = YES;
        return;
    }
    // Uploaded, queued and already checked items need no check.
    NSMutableIndexSet *unknown = [self.chosen mutableCopy];
    [unknown removeIndexes:[self itemsWithCopyIn:self.chosen]];
    if (!unknown.count) {
        GSShowMessage(self, GSL(@"Check with Google"),
                      [NSString stringWithFormat:GSL(@"All %lu are already uploaded or in the "
                                                     @"queue."),
                                                 (unsigned long)self.chosen.count]);
        return;
    }
    __weak GSPhotoPickerController *weak = self;
    GSAskToCheck(self, ^(BOOL allowNetwork) {
        GSPhotoPickerController *view = weak;
        if (!view || view.checking)
            return;
        view.checking = YES;
        view.stopRequested = NO;
        view.progressLine = GSL(@"Loading…");
        [view updateButtons];
        [view chosenAssets:unknown
                completion:^(NSArray<PHAsset *> *assets) {
                    GSCheckAssetsWithGoogle(
                        assets, allowNetwork,
                        ^BOOL {
                            return weak == nil || weak.stopRequested;
                        },
                        ^(NSString *line) {
                            weak.progressLine = line;
                            if (weak.checking)
                                weak.navigationItem.prompt = line;
                        },
                        ^(NSString *problem, NSUInteger found, NSUInteger missing) {
                            GSPhotoPickerController *done = weak;
                            if (!done)
                                return;
                            done.checking = NO;
                            NSString *line = done.progressLine;
                            [done updateButtons];
                            [done loadStatuses];
                            GSShowMessage(done, GSL(@"Check with Google"),
                                          problem
                                              ? [NSString stringWithFormat:@"%@\n%@", line, problem]
                                              : line);
                        });
                }];
    });
}
- (void)confirmUpload {
    if (!self.chosen.count || self.checking)
        return;
    NSIndexSet *chosen = [self.chosen copy];
    NSIndexSet *have = [self itemsWithCopyIn:chosen];
    if (!have.count) {
        [self send:chosen];
        return;
    }
    NSMutableIndexSet *rest = [chosen mutableCopy];
    [rest removeIndexes:have];
    UIAlertController *sheet = [UIAlertController
        alertControllerWithTitle:GSL(@"Upload with Pixel")
                         message:[NSString stringWithFormat:GSL(@"%lu selected. %lu are already "
                                                                @"uploaded, in Google Photos or "
                                                                @"in the queue."),
                                                            (unsigned long)chosen.count,
                                                            (unsigned long)have.count]
                  preferredStyle:UIAlertControllerStyleActionSheet];
    if (rest.count)
        [sheet
            addAction:[UIAlertAction
                          actionWithTitle:[NSString stringWithFormat:GSL(@"Upload the %lu not yet "
                                                                         @"uploaded"),
                                                                     (unsigned long)rest.count]
                                    style:UIAlertActionStyleDefault
                                  handler:^(UIAlertAction *action) {
                                      [self send:rest];
                                  }]];
    [sheet addAction:[UIAlertAction
                         actionWithTitle:[NSString stringWithFormat:GSL(@"Upload all %lu with "
                                                                        @"Pixel"),
                                                                    (unsigned long)chosen.count]
                                   style:UIAlertActionStyleDefault
                                 handler:^(UIAlertAction *action) {
                                     [self send:chosen];
                                 }]];
    [sheet addAction:[UIAlertAction actionWithTitle:GSL(@"Cancel")
                                              style:UIAlertActionStyleCancel
                                            handler:nil]];
    GSPresentSheet(self, sheet, self.uploadItem);
}
- (void)send:(NSIndexSet *)indexes {
    NSMutableArray<NSNumber *> *list = [NSMutableArray arrayWithCapacity:indexes.count];
    [indexes enumerateIndexesUsingBlock:^(NSUInteger i, BOOL *stop) {
        [list addObject:@(i)];
    }];
    if (list.count && self.upload)
        self.upload(self.library, list);
}
@end

#pragma mark - Photo details

@interface GSPhotoDetailsController ()
@property (nonatomic, strong) PHAsset *asset;
@property (nonatomic, strong) NSURL *fileURL;
@property (nonatomic, strong) NSArray<NSDictionary *> *sections; // title, rows: [[label, value]]
@end

static NSString *GSNumberText(id value, NSString *format) {
    if (![value isKindOfClass:NSNumber.class])
        return nil;
    return [NSString stringWithFormat:format, [value doubleValue]];
}

static NSString *GSExposureText(id value) {
    if (![value isKindOfClass:NSNumber.class] || [value doubleValue] <= 0)
        return nil;
    double seconds = [value doubleValue];
    if (seconds >= 1)
        return [NSString stringWithFormat:@"%.1f s", seconds];
    return [NSString stringWithFormat:@"1/%.0f s", 1 / seconds];
}

static NSString *GSFourCC(FourCharCode code) {
    char text[5] = {(char)(code >> 24), (char)(code >> 16), (char)(code >> 8), (char)code, 0};
    for (int i = 0; i < 4; i++)
        if (text[i] < 32 || text[i] > 126)
            return [NSString stringWithFormat:@"0x%08x", (unsigned)code];
    return [NSString stringWithUTF8String:text];
}

static void GSAddRow(NSMutableArray *rows, NSString *label, id value) {
    if ([value isKindOfClass:NSNumber.class])
        value = [value stringValue];
    if ([value isKindOfClass:NSString.class] && [value length])
        [rows addObject:@[ label, value ]];
}

static void GSAddSection(NSMutableArray *sections, NSString *title, NSArray *rows) {
    if (rows.count)
        [sections addObject:@{@"title" : title, @"rows" : rows}];
}

// Image properties from ImageIO: camera, lens, exposure and colour.
static void GSImageSections(CGImageSourceRef source, NSMutableArray *sections) {
    if (!source)
        return;
    NSDictionary *props =
        CFBridgingRelease(CGImageSourceCopyPropertiesAtIndex(source, 0, NULL)) ?: @{};
    NSDictionary *exif = props[(__bridge NSString *)kCGImagePropertyExifDictionary] ?: @{};
    NSDictionary *tiff = props[(__bridge NSString *)kCGImagePropertyTIFFDictionary] ?: @{};
    NSDictionary *aux = props[(__bridge NSString *)kCGImagePropertyExifAuxDictionary] ?: @{};
    NSDictionary *gps = props[(__bridge NSString *)kCGImagePropertyGPSDictionary] ?: @{};
    NSMutableArray *camera = [NSMutableArray array];
    GSAddRow(camera, GSL(@"Make"), tiff[(__bridge NSString *)kCGImagePropertyTIFFMake]);
    GSAddRow(camera, GSL(@"Model"), tiff[(__bridge NSString *)kCGImagePropertyTIFFModel]);
    GSAddRow(camera, GSL(@"Lens"),
             exif[(__bridge NSString *)kCGImagePropertyExifLensModel]
                 ?: aux[(__bridge NSString *)kCGImagePropertyExifAuxLensModel]);
    GSAddRow(camera, GSL(@"Focal length"),
             GSNumberText(exif[(__bridge NSString *)kCGImagePropertyExifFocalLength], @"%.1f mm"));
    GSAddRow(camera, GSL(@"35 mm equivalent"),
             GSNumberText(exif[(__bridge NSString *)kCGImagePropertyExifFocalLenIn35mmFilm],
                          @"%.0f mm"));
    GSAddRow(camera, GSL(@"Aperture"),
             GSNumberText(exif[(__bridge NSString *)kCGImagePropertyExifFNumber], @"ƒ/%.1f"));
    GSAddRow(camera, GSL(@"Shutter speed"),
             GSExposureText(exif[(__bridge NSString *)kCGImagePropertyExifExposureTime]));
    NSArray *iso = exif[(__bridge NSString *)kCGImagePropertyExifISOSpeedRatings];
    if ([iso isKindOfClass:NSArray.class] && iso.count)
        GSAddRow(camera, @"ISO", [iso.firstObject description]);
    GSAddRow(camera, GSL(@"Exposure bias"),
             GSNumberText(exif[(__bridge NSString *)kCGImagePropertyExifExposureBiasValue],
                          @"%+.1f EV"));
    id flash = exif[(__bridge NSString *)kCGImagePropertyExifFlash];
    if ([flash isKindOfClass:NSNumber.class])
        GSAddRow(camera, GSL(@"Flash"),
                 ([flash integerValue] & 1) ? GSL(@"Fired") : GSL(@"Did not fire"));
    GSAddRow(camera, GSL(@"Software"), tiff[(__bridge NSString *)kCGImagePropertyTIFFSoftware]);
    GSAddSection(sections, GSL(@"Camera"), camera);

    NSMutableArray *image = [NSMutableArray array];
    id width = props[(__bridge NSString *)kCGImagePropertyPixelWidth],
       height = props[(__bridge NSString *)kCGImagePropertyPixelHeight];
    if (width && height)
        GSAddRow(image, GSL(@"Pixels"), [NSString stringWithFormat:@"%@ × %@", width, height]);
    GSAddRow(image, GSL(@"Colour model"), props[(__bridge NSString *)kCGImagePropertyColorModel]);
    GSAddRow(image, GSL(@"Colour profile"),
             props[(__bridge NSString *)kCGImagePropertyProfileName]);
    GSAddRow(image, GSL(@"Bit depth"), props[(__bridge NSString *)kCGImagePropertyDepth]);
    GSAddRow(image, GSL(@"Orientation"), props[(__bridge NSString *)kCGImagePropertyOrientation]);
    if (@available(iOS 14.1, *)) {
        NSDictionary *gain = CFBridgingRelease(CGImageSourceCopyAuxiliaryDataInfoAtIndex(
            source, 0, kCGImageAuxiliaryDataTypeHDRGainMap));
        if (gain)
            GSAddRow(image, @"HDR", GSL(@"Yes (gain map)"));
    }
    GSAddSection(sections, GSL(@"Image"), image);

    NSMutableArray *place = [NSMutableArray array];
    id lat = gps[(__bridge NSString *)kCGImagePropertyGPSLatitude],
       lon = gps[(__bridge NSString *)kCGImagePropertyGPSLongitude];
    if ([lat isKindOfClass:NSNumber.class] && [lon isKindOfClass:NSNumber.class]) {
        NSString *ns = gps[(__bridge NSString *)kCGImagePropertyGPSLatitudeRef] ?: @"N";
        NSString *ew = gps[(__bridge NSString *)kCGImagePropertyGPSLongitudeRef] ?: @"E";
        GSAddRow(place, GSL(@"Coordinates"),
                 [NSString stringWithFormat:@"%.5f° %@, %.5f° %@", [lat doubleValue], ns,
                                            [lon doubleValue], ew]);
        GSAddRow(place, GSL(@"Altitude"),
                 GSNumberText(gps[(__bridge NSString *)kCGImagePropertyGPSAltitude], @"%.0f m"));
    }
    GSAddSection(sections, GSL(@"Location"), place);
}

// Video tracks from AVFoundation: codec, size, frame rate, bit rate, HDR and audio.
static void GSVideoSections(AVAsset *video, NSMutableArray *sections) {
    if (!video)
        return;
    NSMutableArray *rows = [NSMutableArray array];
    double duration = CMTimeGetSeconds(video.duration);
    if (isfinite(duration) && duration > 0)
        GSAddRow(rows, GSL(@"Duration"), [NSString stringWithFormat:@"%.1f s", duration]);
    for (AVAssetTrack *track in [video tracksWithMediaType:AVMediaTypeVideo]) {
        CGSize size = CGSizeApplyAffineTransform(track.naturalSize, track.preferredTransform);
        GSAddRow(rows, GSL(@"Pixels"),
                 [NSString stringWithFormat:@"%.0f × %.0f", fabs(size.width), fabs(size.height)]);
        GSAddRow(rows, GSL(@"Frame rate"),
                 [NSString stringWithFormat:@"%.2f fps", track.nominalFrameRate]);
        if (track.estimatedDataRate > 0)
            GSAddRow(rows, GSL(@"Bit rate"),
                     [NSString stringWithFormat:@"%.1f Mbit/s", track.estimatedDataRate / 1e6]);
        id description = track.formatDescriptions.firstObject;
        if (description) {
            CMFormatDescriptionRef format = (__bridge CMFormatDescriptionRef)description;
            GSAddRow(rows, GSL(@"Codec"), GSFourCC(CMFormatDescriptionGetMediaSubType(format)));
            NSString *transfer = (__bridge NSString *)CMFormatDescriptionGetExtension(
                format, kCMFormatDescriptionExtension_TransferFunction);
            if ([transfer isKindOfClass:NSString.class])
                GSAddRow(rows, GSL(@"Transfer function"), transfer);
        }
        break;
    }
    for (AVAssetTrack *track in [video tracksWithMediaType:AVMediaTypeAudio]) {
        id description = track.formatDescriptions.firstObject;
        if (description) {
            CMAudioFormatDescriptionRef format = (__bridge CMAudioFormatDescriptionRef)description;
            const AudioStreamBasicDescription *basic =
                CMAudioFormatDescriptionGetStreamBasicDescription(format);
            NSString *audio = GSFourCC(CMFormatDescriptionGetMediaSubType(format));
            if (basic)
                audio = [audio stringByAppendingFormat:@" · %.0f Hz · %u ch", basic->mSampleRate,
                                                       (unsigned)basic->mChannelsPerFrame];
            GSAddRow(rows, GSL(@"Audio"), audio);
        }
        break;
    }
    GSAddSection(sections, GSL(@"Video"), rows);
}

@implementation GSPhotoDetailsController
- (instancetype)initWithAsset:(PHAsset *)asset {
    if ((self = [super initWithStyle:UITableViewStyleInsetGrouped]))
        _asset = asset;
    return self;
}
- (instancetype)initWithFileURL:(NSURL *)url {
    if ((self = [super initWithStyle:UITableViewStyleInsetGrouped]))
        _fileURL = url;
    return self;
}
- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = GSL(@"Photo details");
    self.sections = @[ @{@"title" : GSL(@"Reading details…"), @"rows" : @[]} ];
    self.tableView.allowsSelection = NO;
    PHAsset *asset = self.asset;
    NSURL *url = self.fileURL;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSMutableArray *sections = [NSMutableArray array];
        NSMutableArray *general = [NSMutableArray array];
        CGImageSourceRef source = NULL;
        AVAsset *video = nil;
        if (asset) {
            PHAssetResource *primary = GSPrimaryResource(asset);
            GSAddRow(general, GSL(@"File name"), primary.originalFilename);
            GSAddRow(general, GSL(@"Type"), GSKindText(asset));
            GSAddRow(general, GSL(@"Format"), primary.uniformTypeIdentifier);
            GSAddRow(general, GSL(@"Pixels"),
                     [NSString stringWithFormat:@"%lu × %lu", (unsigned long)asset.pixelWidth,
                                                (unsigned long)asset.pixelHeight]);
            long long size = GSAssetSize(asset);
            if (size > 0)
                GSAddRow(general, GSL(@"File size"), GSBytes(size));
            GSAddRow(general, GSL(@"Taken"), GSDateText(asset.creationDate));
            GSAddRow(general, GSL(@"Edited"),
                     asset.hasAdjustments ? GSDateText(asset.modificationDate) : nil);
            GSAddRow(general, GSL(@"Favorite"), asset.isFavorite ? GSL(@"Yes") : nil);
            GSHistoryIndex *history = [GSHistoryIndex fetchFromQueue];
            GSAddRow(general, GSL(@"Backup"),
                     GSLibraryStatusText(GSStatusForAsset(asset, history)));
            if (asset.mediaType == PHAssetMediaTypeImage) {
                PHImageRequestOptions *options = [PHImageRequestOptions new];
                options.synchronous = YES;
                options.networkAccessAllowed = YES;
                options.version = PHImageRequestOptionsVersionCurrent;
                __block NSData *data = nil;
                [PHImageManager.defaultManager
                    requestImageDataAndOrientationForAsset:asset
                                                   options:options
                                             resultHandler:^(NSData *result, NSString *type,
                                                             CGImagePropertyOrientation o,
                                                             NSDictionary *info) {
                                                 data = result;
                                             }];
                if (data)
                    source = CGImageSourceCreateWithData((__bridge CFDataRef)data, NULL);
            } else if (asset.mediaType == PHAssetMediaTypeVideo) {
                PHVideoRequestOptions *options = [PHVideoRequestOptions new];
                options.networkAccessAllowed = YES;
                options.version = PHVideoRequestOptionsVersionCurrent;
                dispatch_semaphore_t done = dispatch_semaphore_create(0);
                __block AVAsset *result = nil;
                [PHImageManager.defaultManager
                    requestAVAssetForVideo:asset
                                   options:options
                             resultHandler:^(AVAsset *avAsset, AVAudioMix *mix,
                                             NSDictionary *info) {
                                 result = avAsset;
                                 dispatch_semaphore_signal(done);
                             }];
                dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, 60 * NSEC_PER_SEC));
                video = result;
            }
        } else if (url) {
            BOOL scoped = [url startAccessingSecurityScopedResource];
            NSDictionary *attributes = [url resourceValuesForKeys:@[
                NSURLFileSizeKey, NSURLContentModificationDateKey, NSURLTypeIdentifierKey
            ]
                                                            error:nil];
            GSAddRow(general, GSL(@"File name"), url.lastPathComponent);
            GSAddRow(general, GSL(@"Format"), attributes[NSURLTypeIdentifierKey]);
            if (attributes[NSURLFileSizeKey])
                GSAddRow(general, GSL(@"File size"),
                         GSBytes([attributes[NSURLFileSizeKey] longLongValue]));
            GSAddRow(general, GSL(@"Modified"),
                     GSDateText(attributes[NSURLContentModificationDateKey]));
            source = CGImageSourceCreateWithURL((__bridge CFURLRef)url, NULL);
            if (source && !CGImageSourceGetCount(source)) {
                CFRelease(source);
                source = NULL;
            }
            if (!source)
                video = [AVURLAsset URLAssetWithURL:url options:nil];
            if (scoped)
                [url stopAccessingSecurityScopedResource];
        }
        GSAddSection(sections, GSL(@"File"), general);
        GSImageSections(source, sections);
        if (source)
            CFRelease(source);
        GSVideoSections(video, sections);
        dispatch_async(dispatch_get_main_queue(), ^{
            self.sections = sections.count ? sections : @[
                @{@"title" : GSL(@"No details available"),
                  @"rows" : @[]}
            ];
            [self.tableView reloadData];
        });
    });
}
- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
    return self.sections.count;
}
- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    return [self.sections[section][@"rows"] count];
}
- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    return self.sections[section][@"title"];
}
- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)path {
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"value"];
    if (!cell)
        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleValue1
                                      reuseIdentifier:@"value"];
    NSArray *row = self.sections[path.section][@"rows"][path.row];
    cell.textLabel.text = row[0];
    cell.detailTextLabel.text = row[1];
    cell.detailTextLabel.numberOfLines = 0;
    cell.detailTextLabel.adjustsFontSizeToFitWidth = YES;
    return cell;
}
- (BOOL)tableView:(UITableView *)tableView shouldShowMenuForRowAtIndexPath:(NSIndexPath *)path {
    return YES;
}
- (BOOL)tableView:(UITableView *)tableView
     canPerformAction:(SEL)action
    forRowAtIndexPath:(NSIndexPath *)path
           withSender:(id)sender {
    return action == @selector(copy:);
}
- (void)tableView:(UITableView *)tableView
        performAction:(SEL)action
    forRowAtIndexPath:(NSIndexPath *)path
           withSender:(id)sender {
    if (action == @selector(copy:))
        UIPasteboard.generalPasteboard.string = self.sections[path.section][@"rows"][path.row][1];
}
@end

#pragma mark - Share sheet

@interface GSDetailsActivity ()
@property (nonatomic, strong) id item;
@end

@implementation GSDetailsActivity
- (NSString *)activityType {
    return @"dev.revancedphotos.details";
}
- (NSString *)activityTitle {
    return GSL(@"Photo details");
}
- (UIImage *)activityImage {
    return [UIImage systemImageNamed:@"info.circle"];
}
- (BOOL)canPerformWithActivityItems:(NSArray *)items {
    if (items.count != 1)
        return NO;
    id item = items.firstObject;
    return [item isKindOfClass:PHAsset.class] ||
           ([item isKindOfClass:NSURL.class] && [item isFileURL]);
}
- (void)prepareWithActivityItems:(NSArray *)items {
    self.item = items.firstObject;
}
- (UIViewController *)activityViewController {
    GSPhotoDetailsController *details =
        [self.item isKindOfClass:PHAsset.class]
            ? [[GSPhotoDetailsController alloc] initWithAsset:self.item]
            : [[GSPhotoDetailsController alloc] initWithFileURL:self.item];
    details.navigationItem.leftBarButtonItem =
        [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemDone
                                                      target:self
                                                      action:@selector(done)];
    return [[UINavigationController alloc] initWithRootViewController:details];
}
- (void)done {
    [self activityDidFinish:YES];
}
@end
