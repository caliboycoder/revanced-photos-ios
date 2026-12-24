#import "GSNetworkImport.h"
#import "../Media/GSFileItems.h"
#import "../Shared/GSLocalization.h"
#import "../Shared/IPCProtocol.h"
#import "../Media/GSRemoteThumbnail.h"
#import "../Native/GSKeepAwake.h"
#import <CommonCrypto/CommonDigest.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>

// Links pasted at once (a guard for typing in a huge text, not a limit users meet: each
// link can be a whole album), and the photos and videos one paste may add.
static const NSUInteger GSMaxLinks = 10000;
static const NSUInteger GSMaxLinkItems = 100000; // As the core's remote.MaxAlbumItems.
static const NSUInteger GSMaxServerFiles = 20000;
static const NSUInteger GSMaxFolderDepth = 32;

static void GSAlert(UIViewController *controller, NSString *title, NSString *message) {
    UIAlertController *alert =
        [UIAlertController alertControllerWithTitle:title
                                            message:message
                                     preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:GSL(@"OK")
                                              style:UIAlertActionStyleCancel
                                            handler:nil]];
    [controller presentViewController:alert animated:YES completion:nil];
}
// What a failed connection means, in words.
static NSString *GSRemoteReasonText(NSString *word) {
    if ([word isEqual:@"auth_failed"])
        return GSL(@"The server refused the user name or password, or this account may not open "
                   @"this folder.");
    if ([word isEqual:@"not_found"])
        return GSL(@"The folder or file was not found on the server. Check the address.");
    if ([word isEqual:@"unreachable"] || [word isEqual:@"timeout"])
        return GSL(@"Could not reach the server. Check the address and that this iPhone is on the "
                   @"same network. For a server at home, allow Local Network for LiveContainer in "
                   @"iOS Settings > Privacy & Security > Local Network.");
    if ([word isEqual:@"connection_refused"])
        return GSL(@"The server is there, but nothing answers at that address and port. An AirPort "
                   @"Time Capsule has no WebDAV: add it as an SMB server.");
    if ([word isEqual:@"no_share_list"])
        return GSL(@"The server did not list its shares. Add the share to the address, for example "
                   @"smb://nas.local/Photos.");
    if ([word isEqual:@"invalid_request"])
        return GSL(@"Check the address.");
    return GSL(@"The server did not answer as expected. Check that the address points to an "
               @"SMB share or a WebDAV folder.");
}
// "ab12cd…" as "AB:12:CD:…" for comparing with the server's settings.
static NSString *GSFingerprintText(NSString *hex) {
    NSMutableArray *pairs = [NSMutableArray array];
    for (NSUInteger i = 0; i + 1 < hex.length; i += 2)
        [pairs addObject:[hex substringWithRange:NSMakeRange(i, 2)].uppercaseString];
    return [pairs componentsJoinedByString:@":"];
}
static void GSAskToTrust(UIViewController *controller, NSString *fingerprint, BOOL changed,
                         void (^trust)(void)) {
    NSString *message = [NSString
        stringWithFormat:@"%@\n\nSHA-256:\n%@",
                         changed ? GSL(@"The server's certificate changed since you trusted it. "
                                       @"Trust the new one only if you changed it on the server.")
                                 : GSL(@"iOS does not trust this server's certificate (common for "
                                       @"a NAS at home). Trust it only if this fingerprint "
                                       @"matches the one in the server's settings."),
                         GSFingerprintText(fingerprint)];
    UIAlertController *alert =
        [UIAlertController alertControllerWithTitle:GSL(@"Trust this server?")
                                            message:message
                                     preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:GSL(@"Cancel")
                                              style:UIAlertActionStyleCancel
                                            handler:nil]];
    [alert addAction:[UIAlertAction actionWithTitle:GSL(@"Trust")
                                              style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction *action) {
                                                trust();
                                            }]];
    [controller presentViewController:alert animated:YES completion:nil];
}
// Lists a whole folder (all pages) off main. Returns entries, or nil with *word set
// (a reason, or "untrusted" with *fingerprint).
static NSArray<NSDictionary *> *GSListFolder(NSDictionary *server, NSString *path, NSString **word,
                                             NSString **fingerprint) {
    NSMutableArray *entries = [NSMutableArray array];
    // The out parameters are written after the loop: an object written to them inside
    // the autorelease pool would be freed when the pool drains.
    NSString *failure = nil, *untrusted = nil;
    NSInteger cursor = 0;
    while (cursor >= 0) {
        @autoreleasepool {
            NSError *error = nil;
            NSDictionary *page = GSRequest(
                @{
                    @"op" : @"remote_list",
                    @"remote" : server,
                    @"path" : path,
                    @"cursor" : @(cursor)
                },
                &error);
            if (!page) {
                NSString *reason = error.userInfo[@"GSCoreError"];
                failure = [reason isKindOfClass:NSString.class] ? reason : @"server_error";
                break;
            }
            if ([page[@"untrusted"] isKindOfClass:NSString.class]) {
                failure = @"untrusted";
                untrusted = page[@"untrusted"];
                break;
            }
            NSArray *items = page[@"entries"];
            for (NSDictionary *e in [items isKindOfClass:NSArray.class] ? items : @[])
                if ([e isKindOfClass:NSDictionary.class] && [e[@"n"] isKindOfClass:NSString.class])
                    [entries addObject:e];
            NSInteger next =
                [page[@"next"] isKindOfClass:NSNumber.class] ? [page[@"next"] integerValue] : -1;
            cursor = next > cursor ? next : -1;
            if (entries.count > GSMaxServerFiles * 2)
                break;
        }
    }
    if (failure) {
        *word = failure;
        if (untrusted)
            *fingerprint = untrusted;
        return nil;
    }
    return entries;
}
static GSRemoteItem *GSItemForEntry(NSDictionary *server, NSString *serverID, NSString *folder,
                                    NSDictionary *entry) {
    GSRemoteItem *item = [GSRemoteItem new];
    item.server = server;
    item.serverID = serverID;
    item.path = GSRemoteJoin(folder, entry[@"n"]);
    item.size = [entry[@"s"] longLongValue];
    long long mod = [entry[@"m"] longLongValue];
    if (mod > 0)
        item.date = [NSDate dateWithTimeIntervalSince1970:mod];
    return item;
}

#pragma mark - Check with Google
// Why Check with Google stopped, in words.
static NSString *GSCheckReasonText(NSString *word) {
    if ([word isEqual:@"operation_failed"] || [word isEqual:@"invalid_request"])
        return GSL(@"Google Photos did not answer. Check the connection and the signed-in "
                   @"account, then try again.");
    return GSRemoteReasonText(word);
}
// Asks Google Photos whether account's library already has each server file: the file is
// read from the server (nothing is stored or uploaded) and looked up by its exact
// contents. Files found count as uploaded from then on, so batches skip them. Three at
// a time; stops early on a failure every other file would share, or when cancelled()
// says so. Blocks; off main. progress gets the counts so far (on a worker thread).
// Returns checked, found, failed, the indexes found, and stop (the reason) if it stopped.
static const NSUInteger GSCheckParallel = 3;
static NSDictionary *GSCheckWithGoogle(NSArray<GSRemoteItem *> *items, NSString *account,
                                       void (^progress)(NSDictionary *counts),
                                       BOOL (^cancelled)(void)) {
    NSObject *lock = [NSObject new];
    __block NSUInteger next = 0, checked = 0, found = 0, failed = 0;
    __block NSString *stop = nil;
    NSMutableIndexSet *indexes = [NSMutableIndexSet indexSet];
    NSMutableSet<NSString *> *running = [NSMutableSet set];
    // Leaving the screen cancels the files being read.
    dispatch_queue_t watchQueue =
        dispatch_queue_create("dev.revancedphotos.google-check", DISPATCH_QUEUE_SERIAL);
    dispatch_source_t watch = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, watchQueue);
    dispatch_source_set_timer(watch, dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC / 4),
                              NSEC_PER_SEC / 4, NSEC_PER_SEC / 20);
    dispatch_source_set_event_handler(watch, ^{
        if (!cancelled())
            return;
        NSArray *ids;
        @synchronized(lock) {
            stop = stop ?: @"cancelled";
            ids = running.allObjects;
        }
        for (NSString *transfer in ids)
            GSRequest(@{@"op" : @"remote_cancel", @"id" : transfer}, nil);
    });
    dispatch_resume(watch);
    dispatch_group_t group = dispatch_group_create();
    for (NSUInteger worker = 0; worker < GSCheckParallel; worker++)
        dispatch_group_async(group, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            for (;;) {
                @autoreleasepool {
                    NSUInteger index;
                    NSString *transfer = NSUUID.UUID.UUIDString;
                    @synchronized(lock) {
                        if (stop || next >= items.count)
                            return;
                        index = next++;
                        [running addObject:transfer];
                    }
                    GSRemoteItem *item = items[index];
                    NSError *error = nil;
                    NSDictionary *reply = GSRequest(
                        @{
                            @"op" : @"remote_check",
                            @"id" : transfer,
                            @"remote" : item.server ?: @{},
                            @"path" : item.path ?: @"",
                            @"account" : account,
                            @"timestamp" : @((long long)item.date.timeIntervalSince1970)
                        },
                        &error);
                    NSString *word = error.userInfo[@"GSCoreError"];
                    word = [word isKindOfClass:NSString.class] ? word : @"server_error";
                    NSDictionary *counts;
                    @synchronized(lock) {
                        [running removeObject:transfer];
                        if (reply) {
                            checked++;
                            if ([reply[@"found"] boolValue]) {
                                found++;
                                [indexes addIndex:index];
                            }
                        } else if ([word isEqual:@"cancelled"])
                            stop = stop ?: word;
                        else {
                            failed++;
                            // The server or Google refuses every file the same way.
                            if ([@[
                                    @"auth_failed", @"untrusted_certificate", @"unreachable",
                                    @"connection_refused", @"operation_failed", @"invalid_request"
                                ] containsObject:word])
                                stop = stop ?: word;
                        }
                        counts =
                            @{@"checked" : @(checked),
                              @"found" : @(found),
                              @"failed" : @(failed)};
                    }
                    if (progress)
                        progress(counts);
                }
            }
        });
    dispatch_group_wait(group, DISPATCH_TIME_FOREVER);
    dispatch_sync(watchQueue, ^{
        dispatch_source_cancel(watch);
    });
    NSMutableDictionary *result = [@{
        @"checked" : @(checked),
        @"found" : @(found),
        @"failed" : @(failed),
        @"indexes" : [indexes copy]
    } mutableCopy];
    if (stop)
        result[@"stop"] = stop;
    return result;
}
static NSString *GSCheckLine(NSDictionary *counts, NSUInteger total) {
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
// Cancels a running Check with Google from the main thread; read by its workers.
@interface GSCheckToken : NSObject
@property (atomic) BOOL cancelled;
@end
@implementation GSCheckToken
@end

#pragma mark - Links
// Why a shared album link could not be read, in words.
static NSString *GSAlbumReasonText(NSString *word) {
    if ([word isEqual:@"not_found"])
        return GSL(@"The album or link was not found. iCloud Links stop working after 30 days; "
                   @"check that the album is still shared.");
    if ([word isEqual:@"auth_failed"])
        return GSL(@"The album is not shared with everyone who has the link. Share it as a public "
                   @"link and try again.");
    if ([word isEqual:@"unreachable"] || [word isEqual:@"timeout"] ||
        [word isEqual:@"connection_refused"])
        return GSL(@"Could not reach the service. Check the internet connection.");
    if ([word isEqual:@"unsupported_link"] || [word isEqual:@"invalid_request"])
        return GSL(@"This link is not a shared album Pixel can read.");
    return GSL(@"The service did not answer as expected. Try again later.");
}
// The photos and videos of a shared album link, all pages, off main. Returns nil with
// *word nil for a link to one file, or nil with *word set when the album cannot be
// read; *album is the first page (kind, title, reduced). While the core reads a large
// album, found (any thread) gets the items found so far, and stop is asked whether to
// cancel the reading.
static NSArray<NSDictionary *> *GSExpandLink(NSString *link, NSDictionary **album, NSString **word,
                                             void (^found)(NSUInteger), BOOL (^stop)(void)) {
    NSMutableArray *items = [NSMutableArray array];
    // Written to the out parameters after the loop (see GSListFolder).
    NSDictionary *first = nil;
    NSString *failure = nil;
    BOOL single = NO;
    NSInteger cursor = 0;
    NSString *reading = NSUUID.UUID.UUIDString;
    dispatch_queue_t queue =
        dispatch_queue_create("dev.revancedphotos.expand-progress", DISPATCH_QUEUE_SERIAL);
    dispatch_source_t poll = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, queue);
    dispatch_source_set_timer(poll, dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC / 2),
                              NSEC_PER_SEC / 2, NSEC_PER_SEC / 10);
    dispatch_source_set_event_handler(poll, ^{
        if (stop()) {
            GSRequest(@{@"op" : @"remote_cancel", @"id" : reading}, nil);
            return;
        }
        NSDictionary *state = GSRequest(@{@"op" : @"remote_progress", @"id" : reading}, nil);
        if ([state[@"active"] boolValue])
            found((NSUInteger)MAX([state[@"done"] longLongValue], 0LL));
    });
    dispatch_resume(poll);
    while (cursor >= 0) {
        @autoreleasepool {
            NSError *error = nil;
            // The first page reads the album (with an id to follow); later ones page it.
            NSMutableDictionary *request =
                [@{@"op" : @"remote_expand",
                   @"url" : link,
                   @"cursor" : @(cursor)} mutableCopy];
            if (cursor == 0)
                request[@"id"] = reading;
            NSDictionary *page = GSRequest(request, &error);
            if (cursor == 0)
                dispatch_sync(queue, ^{
                    dispatch_source_cancel(poll);
                });
            if (!page) {
                NSString *reason = error.userInfo[@"GSCoreError"];
                failure = [reason isKindOfClass:NSString.class] ? reason : @"server_error";
                break;
            }
            if (![page[@"album"] boolValue]) {
                single = YES;
                break;
            }
            if (cursor == 0)
                first = page;
            NSArray *entries = page[@"items"];
            for (NSDictionary *e in [entries isKindOfClass:NSArray.class] ? entries : @[])
                if ([e isKindOfClass:NSDictionary.class] &&
                    [e[@"r"] isKindOfClass:NSString.class] && [e[@"r"] length])
                    [items addObject:e];
            NSInteger next =
                [page[@"next"] isKindOfClass:NSNumber.class] ? [page[@"next"] integerValue] : -1;
            cursor = next > cursor ? next : -1;
            if (items.count >= GSMaxLinkItems)
                break;
        }
    }
    dispatch_sync(queue, ^{
        dispatch_source_cancel(poll); // When the first request did not return a page.
    });
    if (failure) {
        *word = failure;
        return nil;
    }
    if (single)
        return nil;
    *album = first;
    return items;
}
@interface GSLinksController () <UITextViewDelegate>
@property (nonatomic, copy) GSRemoteUpload upload;
@property (nonatomic, strong) UITextView *text;
@property (nonatomic, strong) UILabel *count;
@property (nonatomic) BOOL reading;
@property (atomic) BOOL stopReading;
@end
@implementation GSLinksController
- (instancetype)initWithUpload:(GSRemoteUpload)upload {
    if ((self = [super initWithNibName:nil bundle:nil]))
        _upload = [upload copy];
    return self;
}
- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = GSL(@"Upload from links");
    self.view.backgroundColor = UIColor.systemGroupedBackgroundColor;
    self.navigationItem.leftBarButtonItem =
        [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemCancel
                                                      target:self
                                                      action:@selector(cancel)];
    self.navigationItem.rightBarButtonItem =
        [[UIBarButtonItem alloc] initWithTitle:GSL(@"Upload")
                                         style:UIBarButtonItemStyleDone
                                        target:self
                                        action:@selector(send)];
    UILabel *hint = [UILabel new];
    hint.text = GSL(@"Paste links to photos or videos, or to shared albums, one per line. Each "
                    @"Google Photos album, iCloud Shared Album or iCloud Link uploads everything "
                    @"in it, however many photos it has. Dropbox and Google Drive file links "
                    @"work; folder links do not.");
    hint.numberOfLines = 0;
    hint.font = [UIFont preferredFontForTextStyle:UIFontTextStyleFootnote];
    hint.textColor = UIColor.secondaryLabelColor;
    hint.adjustsFontForContentSizeCategory = YES;
    self.text = [UITextView new];
    self.text.font = [UIFont preferredFontForTextStyle:UIFontTextStyleBody];
    self.text.adjustsFontForContentSizeCategory = YES;
    self.text.autocorrectionType = UITextAutocorrectionTypeNo;
    self.text.autocapitalizationType = UITextAutocapitalizationTypeNone;
    self.text.spellCheckingType = UITextSpellCheckingTypeNo;
    self.text.smartQuotesType = UITextSmartQuotesTypeNo;
    self.text.smartDashesType = UITextSmartDashesTypeNo;
    self.text.backgroundColor = UIColor.secondarySystemGroupedBackgroundColor;
    self.text.layer.cornerRadius = 10;
    self.text.textContainerInset = UIEdgeInsetsMake(12, 8, 12, 8);
    self.text.delegate = self;
    self.text.accessibilityLabel = GSL(@"Links");
    UIButton *paste = [UIButton buttonWithType:UIButtonTypeSystem];
    [paste setTitle:GSL(@"Paste") forState:UIControlStateNormal];
    [paste addTarget:self action:@selector(paste) forControlEvents:UIControlEventTouchUpInside];
    self.count = [UILabel new];
    self.count.font = [UIFont preferredFontForTextStyle:UIFontTextStyleFootnote];
    self.count.textColor = UIColor.secondaryLabelColor;
    self.count.adjustsFontForContentSizeCategory = YES;
    for (UIView *v in @[ hint, self.text, paste, self.count ]) {
        v.translatesAutoresizingMaskIntoConstraints = NO;
        [self.view addSubview:v];
    }
    UILayoutGuide *margins = self.view.layoutMarginsGuide;
    UILayoutGuide *safe = self.view.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [hint.topAnchor constraintEqualToAnchor:safe.topAnchor constant:16],
        [hint.leadingAnchor constraintEqualToAnchor:margins.leadingAnchor],
        [hint.trailingAnchor constraintEqualToAnchor:margins.trailingAnchor],
        [self.text.topAnchor constraintEqualToAnchor:hint.bottomAnchor constant:12],
        [self.text.leadingAnchor constraintEqualToAnchor:margins.leadingAnchor],
        [self.text.trailingAnchor constraintEqualToAnchor:margins.trailingAnchor],
        [self.text.heightAnchor constraintEqualToConstant:220],
        [paste.topAnchor constraintEqualToAnchor:self.text.bottomAnchor constant:8],
        [paste.leadingAnchor constraintEqualToAnchor:margins.leadingAnchor],
        [self.count.centerYAnchor constraintEqualToAnchor:paste.centerYAnchor],
        [self.count.trailingAnchor constraintEqualToAnchor:margins.trailingAnchor],
        [self.count.leadingAnchor constraintGreaterThanOrEqualToAnchor:paste.trailingAnchor
                                                              constant:8]
    ]];
    [self update];
}
- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];
    [self.text becomeFirstResponder];
}
- (NSArray<NSString *> *)links {
    return GSParseLinks(self.text.text ?: @"", GSMaxLinks);
}
- (void)update {
    if (self.reading)
        return;
    NSUInteger n = self.links.count;
    self.count.text = n ? [NSString stringWithFormat:GSL(@"%lu links"), (unsigned long)n] : nil;
    self.navigationItem.rightBarButtonItem.enabled = n > 0;
}
- (void)textViewDidChange:(UITextView *)textView {
    [self update];
}
- (void)paste {
    NSString *pasted = UIPasteboard.generalPasteboard.string;
    if (!pasted.length)
        return;
    NSString *current = self.text.text ?: @"";
    self.text.text = current.length && ![current hasSuffix:@"\n"]
                         ? [NSString stringWithFormat:@"%@\n%@", current, pasted]
                         : [current stringByAppendingString:pasted];
    [self update];
}
- (void)cancel {
    self.stopReading = YES;
    [self dismissViewControllerAnimated:YES completion:nil];
}
- (void)setReading:(BOOL)reading {
    _reading = reading;
    self.text.editable = !reading;
    self.navigationItem.rightBarButtonItem.enabled = !reading && self.links.count > 0;
    if (!reading)
        [self update];
}
// Shared albums become their photos and videos (read by the core); other links are
// downloaded one by one.
- (void)send {
    NSArray *links = self.links;
    if (!links.count || self.reading)
        return;
    [self.view endEditing:YES];
    self.reading = YES;
    self.count.text = GSL(@"Reading links…");
    __weak GSLinksController *weak = self;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSMutableArray<GSRemoteItem *> *items = [NSMutableArray array];
        NSUInteger albums = 0, inAlbums = 0, singles = 0, unreadable = 0;
        BOOL reduced = NO, truncated = NO;
        NSString *failure = nil;
        for (NSString *link in links) {
            if (!weak || weak.stopReading)
                return;
            if (items.count >= GSMaxLinkItems) {
                truncated = YES;
                break;
            }
            NSDictionary *album = nil;
            NSString *word = nil;
            NSUInteger before = inAlbums;
            NSArray<NSDictionary *> *entries = GSExpandLink(
                link, &album, &word,
                ^(NSUInteger found) {
                    NSString *line = [NSString
                        stringWithFormat:GSL(@"Reading links… %lu photos and videos found"),
                                         (unsigned long)(before + found)];
                    dispatch_async(dispatch_get_main_queue(), ^{
                        if (weak.reading && !weak.stopReading)
                            weak.count.text = line;
                    });
                },
                ^BOOL {
                    return !weak || weak.stopReading;
                });
            if (word) {
                unreadable++;
                failure = failure ?: word;
                continue;
            }
            if (!entries) {
                GSRemoteItem *item = [GSRemoteItem new];
                item.url = link;
                [items addObject:item];
                singles++;
                continue;
            }
            albums++;
            reduced |= [album[@"reduced"] boolValue];
            truncated |= [album[@"truncated"] boolValue]; // Over the core's guard.
            for (NSDictionary *e in entries) {
                if (items.count >= GSMaxLinkItems) {
                    truncated = YES;
                    break;
                }
                GSRemoteItem *item = [GSRemoteItem new];
                item.url = link;
                item.ref = e[@"r"];
                item.size = MAX([e[@"s"] longLongValue], 0LL);
                long long date = [e[@"d"] longLongValue];
                if (date > 0)
                    item.date = [NSDate dateWithTimeIntervalSince1970:date];
                [items addObject:item];
                inAlbums++;
            }
            NSString *line =
                [NSString stringWithFormat:GSL(@"Reading links… %lu photos and videos found"),
                                           (unsigned long)inAlbums];
            dispatch_async(dispatch_get_main_queue(), ^{
                if (weak.reading)
                    weak.count.text = line;
            });
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            GSLinksController *view = weak;
            if (!view || view.stopReading)
                return;
            view.reading = NO;
            if (!albums && !unreadable) {
                [view finish:items];
                return;
            }
            if (!items.count) {
                NSString *message = unreadable
                                        ? GSAlbumReasonText(failure)
                                        : GSL(@"No photos or videos were found in the selection.");
                GSAlert(view, GSL(@"Upload from links"), message);
                return;
            }
            NSMutableArray<NSString *> *lines = [NSMutableArray array];
            if (albums)
                [lines addObject:[NSString stringWithFormat:GSL(@"%lu photos and videos from %lu "
                                                                @"shared albums."),
                                                            (unsigned long)inAlbums,
                                                            (unsigned long)albums]];
            if (singles)
                [lines addObject:[NSString stringWithFormat:GSL(@"Also %lu other links."),
                                                            (unsigned long)singles]];
            if (truncated)
                [lines addObject:
                           [NSString
                               stringWithFormat:
                                   GSL(@"Only the first %@ are uploaded."),
                                   [NSNumberFormatter
                                       localizedStringFromNumber:@(GSMaxLinkItems)
                                                     numberStyle:NSNumberFormatterDecimalStyle]]];
            if (reduced)
                [lines addObject:GSL(@"iCloud Shared Albums keep smaller copies (photos up to "
                                     @"about 2048 pixels, videos at 720p), and Pixel uploads "
                                     @"those. An iCloud Link (Share > Copy iCloud Link) has the "
                                     @"originals.")];
            if (unreadable)
                [lines
                    addObject:[NSString
                                  stringWithFormat:@"%@ %@",
                                                   [NSString
                                                       stringWithFormat:GSL(@"%lu links could "
                                                                            @"not be read."),
                                                                        (unsigned long)unreadable],
                                                   GSAlbumReasonText(failure)]];
            UIAlertController *confirm =
                [UIAlertController alertControllerWithTitle:GSL(@"Upload with Pixel")
                                                    message:[lines componentsJoinedByString:@"\n\n"]
                                             preferredStyle:UIAlertControllerStyleAlert];
            [confirm addAction:[UIAlertAction actionWithTitle:GSL(@"Cancel")
                                                        style:UIAlertActionStyleCancel
                                                      handler:nil]];
            [confirm addAction:[UIAlertAction actionWithTitle:GSL(@"Upload")
                                                        style:UIAlertActionStyleDefault
                                                      handler:^(UIAlertAction *action) {
                                                          [weak finish:items];
                                                      }]];
            [view presentViewController:confirm animated:YES completion:nil];
        });
    });
}
- (void)finish:(NSArray<GSRemoteItem *> *)items {
    GSRemoteUpload upload = self.upload;
    [self dismissViewControllerAnimated:YES
                             completion:^{
                                 if (upload)
                                     upload(items, GSL(@"Links"));
                             }];
}
@end

#pragma mark - Thumbnails
// Thumbnails for the server browser: kept in memory and in Caches, made two at a time
// from the parts of each file they need (GSRemoteThumbnailCreate).
static const CGFloat GSThumbnailPoints = 56;
@interface GSThumbnailStore : NSObject
@property (nonatomic, strong) NSCache<NSString *, UIImage *> *memory;
@property (nonatomic, strong) NSOperationQueue *queue;
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSMutableArray *> *waiting;
// When each thumbnail failed: tried again a minute later (a server that was busy).
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSDate *> *failed;
@property (nonatomic, copy) NSString *folder;
@property (nonatomic) CGFloat scale;
@end
@implementation GSThumbnailStore
+ (instancetype)shared {
    static GSThumbnailStore *store;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        store = [GSThumbnailStore new];
    });
    return store;
}
- (instancetype)init {
    if ((self = [super init])) {
        _memory = [NSCache new];
        _memory.countLimit = 600;
        _queue = [NSOperationQueue new];
        _queue.maxConcurrentOperationCount = 2;
        _queue.qualityOfService = NSQualityOfServiceUserInitiated;
        _waiting = [NSMutableDictionary dictionary];
        _failed = [NSMutableDictionary dictionary];
        _scale = UIScreen.mainScreen.scale ?: 2;
        NSString *caches =
            NSSearchPathForDirectoriesInDomains(NSCachesDirectory, NSUserDomainMask, YES)
                .firstObject;
        _folder = [caches stringByAppendingPathComponent:@"PixelThumbnails"];
        NSFileManager *files = NSFileManager.defaultManager;
        // A bounded cache: start over when it holds many thumbnails.
        if ([files contentsOfDirectoryAtPath:_folder error:nil].count > 5000)
            [files removeItemAtPath:_folder error:nil];
        [files createDirectoryAtPath:_folder
            withIntermediateDirectories:YES
                             attributes:nil
                                  error:nil];
    }
    return self;
}
// The key of a file's thumbnail: its server, path, size and date.
+ (NSString *)keyForServer:(NSDictionary *)saved path:(NSString *)path entry:(NSDictionary *)e {
    NSString *text = [NSString stringWithFormat:@"%@\n%@\n%@\n%@\n%lld\n%lld", saved[@"id"] ?: @"",
                                                saved[@"host"] ?: saved[@"url"] ?: @"", path,
                                                e[@"n"] ?: @"", [e[@"s"] longLongValue],
                                                [e[@"m"] longLongValue]];
    NSData *data = [text dataUsingEncoding:NSUTF8StringEncoding];
    unsigned char digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(data.bytes, (CC_LONG)data.length, digest);
    NSMutableString *hex = [NSMutableString stringWithCapacity:2 * CC_SHA256_DIGEST_LENGTH];
    for (int i = 0; i < CC_SHA256_DIGEST_LENGTH; i++)
        [hex appendFormat:@"%02x", digest[i]];
    return hex;
}
// A square image: the picture filling it, with rounded corners, and a play mark on videos.
+ (UIImage *)tile:(CGImageRef)picture
           symbol:(NSString *)symbol
            video:(BOOL)video
            scale:(CGFloat)scale {
    CGFloat side = GSThumbnailPoints;
    UIGraphicsImageRendererFormat *format = [UIGraphicsImageRendererFormat preferredFormat];
    format.scale = scale;
    UIGraphicsImageRenderer *renderer =
        [[UIGraphicsImageRenderer alloc] initWithSize:CGSizeMake(side, side) format:format];
    return [renderer imageWithActions:^(UIGraphicsImageRendererContext *context) {
        CGRect bounds = CGRectMake(0, 0, side, side);
        [[UIBezierPath bezierPathWithRoundedRect:bounds cornerRadius:8] addClip];
        if (picture) {
            CGFloat w = CGImageGetWidth(picture), h = CGImageGetHeight(picture);
            CGFloat fill = MAX(side / w, side / h);
            CGRect frame =
                CGRectMake((side - w * fill) / 2, (side - h * fill) / 2, w * fill, h * fill);
            [[UIImage imageWithCGImage:picture] drawInRect:frame];
        } else {
            [UIColor.secondarySystemFillColor setFill];
            UIRectFill(bounds);
            UIImage *glyph = [[UIImage systemImageNamed:symbol]
                imageWithTintColor:UIColor.secondaryLabelColor
                     renderingMode:UIImageRenderingModeAlwaysOriginal];
            CGSize g = glyph.size;
            CGFloat fit = MIN(24 / g.width, 24 / g.height);
            [glyph drawInRect:CGRectMake((side - g.width * fit) / 2, (side - g.height * fit) / 2,
                                         g.width * fit, g.height * fit)];
        }
        if (picture && video) {
            CGRect badge = CGRectMake(side - 22, side - 22, 18, 18);
            [[UIColor colorWithWhite:0 alpha:0.45] setFill];
            [[UIBezierPath bezierPathWithOvalInRect:badge] fill];
            UIImage *play = [[UIImage systemImageNamed:@"play.fill"]
                imageWithTintColor:UIColor.whiteColor
                     renderingMode:UIImageRenderingModeAlwaysOriginal];
            [play drawInRect:CGRectInset(badge, 5, 4.5)];
        }
    }];
}
+ (UIImage *)placeholder:(BOOL)video {
    static UIImage *photo, *movie;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        CGFloat scale = GSThumbnailStore.shared.scale;
        photo = [self tile:NULL symbol:@"photo" video:NO scale:scale];
        movie = [self tile:NULL symbol:@"video" video:YES scale:scale];
    });
    return video ? movie : photo;
}
- (UIImage *)imageForKey:(NSString *)key {
    return [self.memory objectForKey:key];
}
// Calls completion on main with the thumbnail, or with nil when there is none. wanted
// (any thread) says whether the row is still on screen; one that scrolled away is
// dropped and asked again when it comes back.
- (void)loadKey:(NSString *)key
         server:(NSDictionary *)server
           path:(NSString *)path
           size:(long long)size
          video:(BOOL)video
         wanted:(BOOL (^)(void))wanted
     completion:(void (^)(UIImage *image))completion {
    NSDate *failedAt = self.failed[key];
    if (failedAt && -failedAt.timeIntervalSinceNow < 60)
        return;
    NSMutableArray *callers = self.waiting[key];
    if (callers) {
        [callers addObject:completion];
        return;
    }
    self.waiting[key] = [NSMutableArray arrayWithObject:completion];
    NSString *file =
        [self.folder stringByAppendingPathComponent:[key stringByAppendingPathExtension:@"png"]];
    CGFloat scale = self.scale;
    [self.queue addOperationWithBlock:^{
        UIImage *image = nil;
        BOOL failed = NO;
        NSData *saved = [NSData dataWithContentsOfFile:file];
        if (saved)
            image = [UIImage imageWithData:saved scale:scale];
        if (!image && wanted()) {
            CGImageRef picture = GSRemoteThumbnailCreate(server, path, size, video,
                                                         GSThumbnailPoints * scale, ^BOOL {
                                                             return !wanted();
                                                         });
            if (picture) {
                image = [GSThumbnailStore tile:picture symbol:nil video:video scale:scale];
                CGImageRelease(picture);
                // PNG keeps the rounded corners transparent.
                [UIImagePNGRepresentation(image) writeToFile:file atomically:YES];
            } else
                failed = wanted(); // Not when it stopped because the row scrolled away.
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            NSArray *callers = self.waiting[key];
            [self.waiting removeObjectForKey:key];
            if (image)
                [self.memory setObject:image forKey:key];
            else if (failed)
                self.failed[key] = NSDate.date;
            if (image)
                for (void (^caller)(UIImage *) in callers)
                    caller(image);
        });
    }];
}
@end
#pragma mark - Browsing a server
@interface GSServerBrowserController : UITableViewController
- (instancetype)initWithServer:(NSDictionary *)saved
                          path:(NSString *)path
                        upload:(GSRemoteUpload)upload;
@end
@interface GSServerBrowserController ()
@property (nonatomic, copy) NSDictionary *saved;
@property (nonatomic, copy) NSString *path;
@property (nonatomic, copy) GSRemoteUpload upload;
@property (nonatomic, strong) NSArray<NSDictionary *> *folders, *media;
@property (nonatomic) NSUInteger hidden;
@property (nonatomic, copy) NSString *status;
@property (nonatomic) BOOL loading, scanning;
@property (atomic) BOOL stopScan;
// Thumbnails: the server as the core expects it, and the keys of the rows on screen
// (read from the thumbnail queue).
@property (nonatomic, copy) NSDictionary *coreServer;
@property (nonatomic, strong) NSMutableSet<NSString *> *shownKeys;
@property (nonatomic, strong) NSMapTable<UITableViewCell *, NSString *> *cellKeys;
@property (atomic, copy) NSSet<NSString *> *visibleKeys;
// What Pixel has of this folder's files (GSFileStatesForItems), by name; nil until known.
@property (nonatomic, copy) NSDictionary<NSString *, NSString *> *states;
@property (nonatomic) NSUInteger statesGeneration;
@property (nonatomic, strong) GSCheckToken *checkToken;
@end
@implementation GSServerBrowserController
- (instancetype)initWithServer:(NSDictionary *)saved
                          path:(NSString *)path
                        upload:(GSRemoteUpload)upload {
    if ((self = [super initWithStyle:UITableViewStyleInsetGrouped])) {
        _saved = [saved copy];
        _path = [path copy];
        _upload = [upload copy];
        _folders = _media = @[];
        _shownKeys = [NSMutableSet set];
        _visibleKeys = [NSSet set];
        _cellKeys = [NSMapTable weakToStrongObjectsMapTable];
    }
    return self;
}
- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = [self.path isEqual:@"/"] ? self.saved[@"name"] : self.path.lastPathComponent;
    self.tableView.rowHeight = UITableViewAutomaticDimension;
    self.tableView.estimatedRowHeight = 56;
    self.tableView.allowsMultipleSelectionDuringEditing = YES;
    [self updateButtons];
    [self reload];
}
- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    // Back from Uploads: files queued meanwhile are shown as such.
    if (!self.isMovingToParentViewController && !self.loading && !self.status)
        [self loadStates];
}
- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    if (self.isMovingFromParentViewController) {
        self.stopScan = YES;
        self.checkToken.cancelled = YES;
    }
}
// Check with Google for these files (scanning meanwhile: Upload and Select wait).
// completion gets the result unless the check was cancelled.
- (void)checkWithGoogle:(NSArray<GSRemoteItem *> *)items
             completion:(void (^)(NSDictionary *result))completion {
    if (self.scanning || !items.count)
        return;
    self.scanning = YES;
    [self updateButtons];
    NSUInteger total = items.count;
    self.navigationItem.prompt = GSCheckLine(@{}, total);
    GSCheckToken *token = [GSCheckToken new];
    self.checkToken = token;
    GSKeepAwakeHold(YES); // Minutes for a large folder: the screen stays on meanwhile.
    __weak GSServerBrowserController *weak = self;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSString *account = GSRequest(@{@"op" : @"accounts"}, nil)[@"selected"];
        NSDictionary *result =
            [account isKindOfClass:NSString.class] && account.length
                ? GSCheckWithGoogle(
                      items, account,
                      ^(NSDictionary *counts) {
                          NSString *line = GSCheckLine(counts, total);
                          dispatch_async(dispatch_get_main_queue(), ^{
                              if (weak.checkToken == token)
                                  weak.navigationItem.prompt = line;
                          });
                      },
                      ^BOOL {
                          return token.cancelled;
                      })
                : @{@"checked" : @0,
                    @"found" : @0,
                    @"failed" : @0,
                    @"stop" : @"operation_failed"};
        dispatch_async(dispatch_get_main_queue(), ^{
            GSKeepAwakeHold(NO);
            GSServerBrowserController *view = weak;
            if (!view)
                return;
            if (view.checkToken == token)
                view.checkToken = nil;
            view.scanning = NO;
            view.navigationItem.prompt = nil;
            [view updateButtons];
            [view loadStates];
            if (![result[@"stop"] isEqual:@"cancelled"])
                completion(result);
        });
    });
}
// Before a Check with Google: what it does and how long it takes.
- (void)confirmCheck:(NSArray<GSRemoteItem *> *)items
          completion:(void (^)(NSDictionary *result))completion {
    UIAlertController *confirm = [UIAlertController
        alertControllerWithTitle:GSL(@"Check with Google")
                         message:[NSString
                                     stringWithFormat:GSL(@"Pixel reads each of these %lu files "
                                                          @"from the server and looks it up in "
                                                          @"Google Photos by its exact contents. "
                                                          @"Nothing is uploaded. Files found count "
                                                          @"as uploaded and are skipped. This "
                                                          @"takes about as long as downloading "
                                                          @"them; keep the app open."),
                                                      (unsigned long)items.count]
                  preferredStyle:UIAlertControllerStyleAlert];
    [confirm addAction:[UIAlertAction actionWithTitle:GSL(@"Cancel")
                                                style:UIAlertActionStyleCancel
                                              handler:nil]];
    __weak GSServerBrowserController *weak = self;
    [confirm addAction:[UIAlertAction actionWithTitle:GSL(@"Check with Google")
                                                style:UIAlertActionStyleDefault
                                              handler:^(UIAlertAction *action) {
                                                  [weak checkWithGoogle:items
                                                             completion:completion];
                                              }]];
    [self presentViewController:confirm animated:YES completion:nil];
}
// The result of a Check with Google, with the reason when it stopped early.
- (NSString *)checkSummary:(NSDictionary *)result total:(NSUInteger)total {
    NSMutableString *message = [GSCheckLine(result, total) mutableCopy];
    NSString *stop = result[@"stop"];
    if ([stop isKindOfClass:NSString.class])
        [message appendFormat:@"\n%@", GSCheckReasonText(stop)];
    else if ([result[@"found"] unsignedIntegerValue])
        [message appendFormat:@"\n%@", GSL(@"Files found in Google Photos count as uploaded and "
                                           @"are skipped.")];
    return message;
}
// The name the Uploads screen shows for a batch from here: "NAS · /Photos/2023".
- (NSString *)batchTitle {
    NSString *name = self.saved[@"name"] ?: @"";
    return [self.path isEqual:@"/"] ? name
                                    : [NSString stringWithFormat:@"%@ · %@", name, self.path];
}
// Asks the queue which of this folder's files are uploaded or queued already.
- (void)loadStates {
    NSArray<NSDictionary *> *media = self.media;
    if (!media.count)
        return;
    NSString *path = self.path;
    NSUInteger generation = ++self.statesGeneration;
    __weak GSServerBrowserController *weak = self;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        NSString *account = GSRequest(@{@"op" : @"accounts"}, nil)[@"selected"];
        if (![account isKindOfClass:NSString.class] || !account.length)
            return;
        NSMutableArray *items = [NSMutableArray arrayWithCapacity:media.count];
        for (NSDictionary *e in media)
            [items addObject:GSItemForEntry(@{}, nil, path, e)];
        NSArray<NSString *> *found = GSFileStatesForItems(items, account);
        NSMutableDictionary *states = [NSMutableDictionary dictionary];
        for (NSUInteger i = 0; i < media.count; i++)
            states[media[i][@"n"]] = found[i];
        dispatch_async(dispatch_get_main_queue(), ^{
            GSServerBrowserController *view = weak;
            if (!view || view.statesGeneration != generation || view.media != media)
                return;
            view.states = states;
            UITableView *table = view.tableView;
            if (view.status || table.numberOfSections < 2)
                return;
            if (!view.editing) {
                [table reloadData];
                return;
            }
            // While selecting, rows are reconfigured in place so the selection stays.
            NSMutableArray *rows = [NSMutableArray array];
            for (NSIndexPath *p in table.indexPathsForVisibleRows)
                if (p.section == 1)
                    [rows addObject:p];
            [table reconfigureRowsAtIndexPaths:rows];
            [table headerViewForSection:1].textLabel.text = [view tableView:table
                                                    titleForHeaderInSection:1];
            [[table headerViewForSection:1] setNeedsLayout];
        });
    });
}
// Files of this folder Pixel has uploaded or queued already.
- (NSUInteger)countState:(NSString *)wanted {
    NSUInteger count = 0;
    for (NSDictionary *e in self.media)
        count += [self.states[e[@"n"]] isEqual:wanted];
    return count;
}
- (void)updateButtons {
    UIBarButtonItem *select = [[UIBarButtonItem alloc]
        initWithTitle:self.editing ? GSL(@"Done") : GSL(@"Select")
                style:self.editing ? UIBarButtonItemStyleDone : UIBarButtonItemStylePlain
               target:self
               action:@selector(toggleSelect)];
    UIBarButtonItem *upload = [[UIBarButtonItem alloc] initWithTitle:GSL(@"Upload")
                                                               style:UIBarButtonItemStylePlain
                                                              target:self
                                                              action:@selector(showUpload:)];
    upload.enabled = !self.loading && !self.scanning;
    select.enabled = self.media.count > 0 && !self.scanning;
    self.navigationItem.rightBarButtonItems = @[ upload, select ];
    // While selecting: Select all / Deselect all in place of Back, as in Photos.
    if (self.editing) {
        BOOL all = self.media.count > 0 && [self selectedFileCount] == self.media.count;
        UIBarButtonItem *every =
            [[UIBarButtonItem alloc] initWithTitle:all ? GSL(@"Deselect all") : GSL(@"Select all")
                                             style:UIBarButtonItemStylePlain
                                            target:self
                                            action:@selector(toggleSelectAll)];
        every.enabled = self.media.count > 0 && !self.scanning;
        self.navigationItem.hidesBackButton = YES;
        self.navigationItem.leftBarButtonItem = every;
    } else {
        self.navigationItem.leftBarButtonItem = nil;
        self.navigationItem.hidesBackButton = NO;
    }
}
- (NSUInteger)selectedFileCount {
    NSUInteger count = 0;
    for (NSIndexPath *p in self.tableView.indexPathsForSelectedRows)
        if (p.section == 1)
            count++;
    return count;
}
- (void)toggleSelect {
    [self setEditing:!self.editing animated:YES];
    [self updateButtons];
}
- (void)toggleSelectAll {
    if (!self.editing || self.status)
        return;
    BOOL all = [self selectedFileCount] == self.media.count;
    for (NSInteger row = 0; row < (NSInteger)self.media.count; row++) {
        NSIndexPath *p = [NSIndexPath indexPathForRow:row inSection:1];
        if (all)
            [self.tableView deselectRowAtIndexPath:p animated:NO];
        else
            [self.tableView selectRowAtIndexPath:p
                                        animated:NO
                                  scrollPosition:UITableViewScrollPositionNone];
    }
    [self updateButtons];
}
- (void)reload {
    if (self.loading)
        return;
    self.loading = YES;
    self.status = GSL(@"Loading…");
    [self.tableView reloadData];
    [self updateButtons];
    NSDictionary *saved = self.saved;
    NSString *path = self.path;
    self.coreServer = nil; // Read again: the password or the trusted certificate may have changed.
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSString *word = nil, *fingerprint = nil;
        NSArray *entries = GSListFolder(GSServerForCore(saved), path, &word, &fingerprint);
        NSMutableArray *folders = [NSMutableArray array], *media = [NSMutableArray array];
        NSUInteger hidden = 0;
        for (NSDictionary *e in entries) {
            if ([e[@"d"] boolValue])
                [folders addObject:e];
            else if (GSIsMediaFileName(e[@"n"]))
                [media addObject:e];
            else
                hidden++;
        }
        NSComparator byName = ^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
            return [a[@"n"] localizedStandardCompare:b[@"n"]];
        };
        [folders sortUsingComparator:byName];
        [media sortUsingComparator:byName];
        dispatch_async(dispatch_get_main_queue(), ^{
            self.loading = NO;
            self.folders = folders;
            self.media = media;
            self.hidden = hidden;
            self.states = nil;
            [self loadStates];
            self.status = entries ? nil : GSRemoteReasonText(word);
            [self.tableView reloadData];
            [self updateButtons];
            if ([word isEqual:@"untrusted"])
                [self trust:fingerprint];
        });
    });
}
- (void)trust:(NSString *)fingerprint {
    BOOL changed = [self.saved[@"pin"] length] > 0;
    GSAskToTrust(self, fingerprint, changed, ^{
        NSMutableDictionary *updated = [self.saved mutableCopy];
        updated[@"pin"] = fingerprint;
        if (GSSaveServer(updated, nil)) {
            self.saved = updated;
            [self reload];
        }
    });
}
- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
    return 2;
}
- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    if (self.status)
        return section == 0 ? 1 : 0;
    return section == 0 ? self.folders.count : self.media.count;
}
- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    if (self.status)
        return nil;
    if (section == 0)
        return self.folders.count ? GSL(@"Folders") : nil;
    if (!self.media.count)
        return nil;
    NSUInteger uploaded = [self countState:@"uploaded"], queued = [self countState:@"queued"];
    if (queued)
        return [NSString stringWithFormat:GSL(@"%lu photos and videos · %lu uploaded · %lu in the "
                                              @"queue"),
                                          (unsigned long)self.media.count, (unsigned long)uploaded,
                                          (unsigned long)queued];
    if (uploaded)
        return [NSString stringWithFormat:GSL(@"%lu photos and videos · %lu uploaded"),
                                          (unsigned long)self.media.count, (unsigned long)uploaded];
    return
        [NSString stringWithFormat:GSL(@"%lu photos and videos"), (unsigned long)self.media.count];
}
- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section {
    if (self.status || section == 0)
        return nil;
    if (!self.folders.count && !self.media.count)
        return GSL(@"No photos or videos in this folder.");
    return self.hidden ? [NSString stringWithFormat:GSL(@"%lu other files are not shown."),
                                                    (unsigned long)self.hidden]
                       : nil;
}
- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)path {
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"entry"];
    if (!cell)
        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle
                                      reuseIdentifier:@"entry"];
    cell.textLabel.numberOfLines = 0;
    cell.detailTextLabel.numberOfLines = 0;
    cell.detailTextLabel.textColor = UIColor.secondaryLabelColor;
    cell.textLabel.textColor = UIColor.labelColor;
    cell.accessoryType = UITableViewCellAccessoryNone;
    cell.accessoryView = nil;
    cell.editingAccessoryView = nil;
    cell.selectionStyle = UITableViewCellSelectionStyleDefault;
    [self.cellKeys removeObjectForKey:cell];
    if (self.status) {
        cell.textLabel.text = self.status;
        cell.textLabel.textColor = self.loading ? UIColor.secondaryLabelColor : UIColor.labelColor;
        cell.detailTextLabel.text = self.loading ? nil : GSL(@"Tap to try again.");
        cell.imageView.image = nil;
        cell.selectionStyle =
            self.loading ? UITableViewCellSelectionStyleNone : UITableViewCellSelectionStyleDefault;
        return cell;
    }
    NSDictionary *e = path.section == 0 ? self.folders[path.row] : self.media[path.row];
    cell.textLabel.text = e[@"n"];
    if (path.section == 0) {
        cell.imageView.image = [UIImage systemImageNamed:@"folder"];
        cell.detailTextLabel.text = nil;
        cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
        return cell;
    }
    UTType *type = [UTType typeWithFilenameExtension:[e[@"n"] pathExtension]];
    BOOL video = [type conformsToType:UTTypeMovie];
    NSString *key = [GSThumbnailStore keyForServer:self.saved path:self.path entry:e];
    UIImage *thumbnail = [GSThumbnailStore.shared imageForKey:key];
    cell.imageView.image = thumbnail ?: [GSThumbnailStore placeholder:video];
    [self.cellKeys setObject:key forKey:cell];
    if (!thumbnail)
        [self loadThumbnail:e key:key video:video];
    NSMutableArray *parts = [NSMutableArray array];
    long long size = [e[@"s"] longLongValue], mod = [e[@"m"] longLongValue];
    if (size > 0)
        [parts addObject:[NSByteCountFormatter
                             stringFromByteCount:size
                                      countStyle:NSByteCountFormatterCountStyleFile]];
    if (mod > 0)
        [parts addObject:[NSDateFormatter
                             localizedStringFromDate:[NSDate dateWithTimeIntervalSince1970:mod]
                                           dateStyle:NSDateFormatterMediumStyle
                                           timeStyle:NSDateFormatterShortStyle]];
    // Uploaded, queued or failed in Pixel: a word and a mark at the end of the row.
    NSString *state = self.states[e[@"n"]];
    NSString *word = nil, *symbol = nil;
    UIColor *tint = nil;
    if ([state isEqual:@"uploaded"]) {
        word = GSL(@"Uploaded");
        symbol = @"checkmark.circle.fill";
        tint = UIColor.systemGreenColor;
    } else if ([state isEqual:@"queued"]) {
        word = GSL(@"In the queue");
        symbol = @"clock";
        tint = UIColor.secondaryLabelColor;
    } else if ([state isEqual:@"failed"]) {
        word = GSL(@"Failed");
        symbol = @"exclamationmark.circle";
        tint = UIColor.systemOrangeColor;
    }
    if (word) {
        [parts addObject:word];
        for (NSUInteger i = 0; i < 2; i++) {
            UIImageView *mark =
                [[UIImageView alloc] initWithImage:[UIImage systemImageNamed:symbol]];
            mark.tintColor = tint;
            if (i)
                cell.editingAccessoryView = mark;
            else
                cell.accessoryView = mark;
        }
    }
    cell.detailTextLabel.text = [parts componentsJoinedByString:@" · "];
    return cell;
}
// The thumbnail of a file row, made off main; the row is updated if still on screen.
- (void)loadThumbnail:(NSDictionary *)e key:(NSString *)key video:(BOOL)video {
    if (!self.coreServer)
        self.coreServer = GSServerForCore(self.saved);
    [self.shownKeys addObject:key];
    self.visibleKeys = self.shownKeys;
    __weak GSServerBrowserController *weak = self;
    [GSThumbnailStore.shared loadKey:key
        server:self.coreServer
        path:GSRemoteJoin(self.path, e[@"n"])
        size:[e[@"s"] longLongValue]
        video:video
        wanted:^BOOL {
            return [weak.visibleKeys containsObject:key];
        }
        completion:^(UIImage *image) {
            GSServerBrowserController *view = weak;
            if (!view || view.status)
                return;
            for (NSIndexPath *p in view.tableView.indexPathsForVisibleRows) {
                if (p.section != 1 || p.row >= (NSInteger)view.media.count)
                    continue;
                NSDictionary *shown = view.media[p.row];
                if (![[GSThumbnailStore keyForServer:view.saved path:view.path
                                               entry:shown] isEqual:key])
                    continue;
                UITableViewCell *cell = [view.tableView cellForRowAtIndexPath:p];
                if (![[view.cellKeys objectForKey:cell] isEqual:key])
                    continue;
                cell.imageView.image = image;
                [cell setNeedsLayout];
            }
        }];
}
- (void)tableView:(UITableView *)tableView
    didEndDisplayingCell:(UITableViewCell *)cell
       forRowAtIndexPath:(NSIndexPath *)path {
    NSString *key = [self.cellKeys objectForKey:cell];
    if (!key)
        return;
    [self.cellKeys removeObjectForKey:cell];
    [self.shownKeys removeObject:key];
    self.visibleKeys = self.shownKeys;
}
- (BOOL)tableView:(UITableView *)tableView canEditRowAtIndexPath:(NSIndexPath *)path {
    return !self.status && path.section == 1; // Only files can be selected.
}
- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)path {
    if (self.editing) {
        [self updateButtons]; // Selection for upload: Select all / Deselect all.
        return;
    }
    [tableView deselectRowAtIndexPath:path animated:YES];
    if (self.status) {
        if (!self.loading)
            [self reload];
        return;
    }
    if (path.section == 0) {
        GSServerBrowserController *child = [[GSServerBrowserController alloc]
            initWithServer:self.saved
                      path:GSRemoteJoin(self.path, self.folders[path.row][@"n"])
                    upload:self.upload];
        [self.navigationController pushViewController:child animated:YES];
        return;
    }
    NSDictionary *e = self.media[path.row];
    UIAlertController *sheet =
        [UIAlertController alertControllerWithTitle:e[@"n"]
                                            message:nil
                                     preferredStyle:UIAlertControllerStyleActionSheet];
    [sheet addAction:[UIAlertAction actionWithTitle:GSL(@"Upload with Pixel")
                                              style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction *action) {
                                                [self send:@[ GSItemForEntry(
                                                               GSServerForCore(self.saved),
                                                               self.saved[@"id"], self.path, e) ]];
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
- (void)tableView:(UITableView *)tableView didDeselectRowAtIndexPath:(NSIndexPath *)path {
    if (self.editing)
        [self updateButtons];
}
- (void)send:(NSArray<GSRemoteItem *> *)items {
    if (!items.count || !self.upload)
        return;
    if (self.editing)
        [self toggleSelect];
    self.upload(items, [self batchTitle]);
}
- (void)showUpload:(UIBarButtonItem *)item {
    UIAlertController *sheet =
        [UIAlertController alertControllerWithTitle:nil
                                            message:nil
                                     preferredStyle:UIAlertControllerStyleActionSheet];
    NSDictionary *server = GSServerForCore(self.saved);
    NSString *serverID = self.saved[@"id"];
    NSArray<NSIndexPath *> *selected = self.tableView.indexPathsForSelectedRows;
    if (self.editing && selected.count)
        [sheet
            addAction:[UIAlertAction
                          actionWithTitle:[NSString stringWithFormat:GSL(@"Upload %lu selected"),
                                                                     (unsigned long)selected.count]
                                    style:UIAlertActionStyleDefault
                                  handler:^(UIAlertAction *action) {
                                      NSMutableArray *items = [NSMutableArray array];
                                      for (NSIndexPath *p in selected)
                                          if (p.section == 1 && p.row < (NSInteger)self.media.count)
                                              [items addObject:GSItemForEntry(server, serverID,
                                                                              self.path,
                                                                              self.media[p.row])];
                                      [self send:items];
                                  }]];
    // Files Pixel already has (uploaded or queued) are left out; the batch would skip them.
    NSUInteger have = [self countState:@"uploaded"] + [self countState:@"queued"];
    if (self.media.count) {
        UIAlertAction *folder = [UIAlertAction
            actionWithTitle:have ? [NSString
                                       stringWithFormat:GSL(@"Upload the %lu not yet uploaded"),
                                                        (unsigned long)(self.media.count - have)]
                                 : [NSString stringWithFormat:GSL(@"Upload this folder's %lu "
                                                                  @"photos and videos"),
                                                              (unsigned long)self.media.count]
                      style:UIAlertActionStyleDefault
                    handler:^(UIAlertAction *action) {
                        NSMutableArray *items = [NSMutableArray array];
                        for (NSDictionary *e in self.media) {
                            NSString *state = self.states[e[@"n"]];
                            if (![state isEqual:@"uploaded"] && ![state isEqual:@"queued"])
                                [items addObject:GSItemForEntry(server, serverID, self.path, e)];
                        }
                        [self send:items];
                    }];
        folder.enabled = have < self.media.count;
        [sheet addAction:folder];
    }
    // Files Pixel has no record of (for example after Clear completed history), or
    // whose upload failed: Google Photos may have them already.
    NSMutableArray<GSRemoteItem *> *unknown = [NSMutableArray array];
    for (NSDictionary *e in self.media) {
        NSString *state = self.states[e[@"n"]];
        if ([state isEqual:@""] || [state isEqual:@"failed"])
            [unknown addObject:GSItemForEntry(server, serverID, self.path, e)];
    }
    if (unknown.count)
        [sheet addAction:[UIAlertAction
                             actionWithTitle:GSL(@"Check with Google…")
                                       style:UIAlertActionStyleDefault
                                     handler:^(UIAlertAction *action) {
                                         __weak GSServerBrowserController *weak = self;
                                         [self confirmCheck:unknown
                                                 completion:^(NSDictionary *result) {
                                                     GSAlert(weak, GSL(@"Check with Google"),
                                                             [weak checkSummary:result
                                                                          total:unknown.count]);
                                                 }];
                                     }]];
    if (self.folders.count)
        [sheet addAction:[UIAlertAction actionWithTitle:GSL(@"Upload this folder and its "
                                                            @"subfolders…")
                                                  style:UIAlertActionStyleDefault
                                                handler:^(UIAlertAction *action) {
                                                    [self scan];
                                                }]];
    [sheet addAction:[UIAlertAction actionWithTitle:GSL(@"Cancel")
                                              style:UIAlertActionStyleCancel
                                            handler:nil]];
    sheet.popoverPresentationController.barButtonItem = item;
    [self presentViewController:sheet animated:YES completion:nil];
}
// Finds every photo and video below this folder, then asks before uploading them.
- (void)scan {
    if (self.scanning)
        return;
    self.scanning = YES;
    self.stopScan = NO;
    [self updateButtons];
    self.navigationItem.prompt = GSL(@"Looking for photos and videos…");
    NSDictionary *server = GSServerForCore(self.saved);
    NSString *serverID = self.saved[@"id"];
    NSString *root = self.path;
    __weak GSServerBrowserController *weak = self;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSMutableArray<GSRemoteItem *> *items = [NSMutableArray array];
        NSMutableArray<NSArray *> *pending = [NSMutableArray arrayWithObject:@[ root, @0 ]];
        NSUInteger folders = 0, unreadable = 0;
        NSString *stop = nil;
        NSTimeInterval lastUpdate = 0;
        while (pending.count && !stop) {
            @autoreleasepool {
                if (weak == nil || weak.stopScan) {
                    stop = @"cancelled";
                    break;
                }
                NSString *folder = pending.firstObject[0];
                NSUInteger depth = [pending.firstObject[1] unsignedIntegerValue];
                [pending removeObjectAtIndex:0];
                NSString *word = nil, *fingerprint = nil;
                NSArray *entries = GSListFolder(server, folder, &word, &fingerprint);
                folders++;
                if (!entries) {
                    // Without sign-in or a connection, every other folder fails too.
                    if (folders == 1 || [word isEqual:@"auth_failed"] ||
                        [word isEqual:@"unreachable"] || [word isEqual:@"connection_refused"] ||
                        [word isEqual:@"untrusted"])
                        stop = word;
                    unreadable++;
                    continue;
                }
                for (NSDictionary *e in entries) {
                    if ([e[@"d"] boolValue]) {
                        // On SMB, "/" lists the shares as folders.
                        if (depth < GSMaxFolderDepth)
                            [pending addObject:@[ GSRemoteJoin(folder, e[@"n"]), @(depth + 1) ]];
                    } else if (GSIsMediaFileName(e[@"n"]) && items.count < GSMaxServerFiles)
                        [items addObject:GSItemForEntry(server, serverID, folder, e)];
                }
                if (items.count >= GSMaxServerFiles)
                    break;
                NSTimeInterval now = NSProcessInfo.processInfo.systemUptime;
                if (now - lastUpdate >= 0.5) {
                    lastUpdate = now;
                    NSString *line = [NSString
                        stringWithFormat:GSL(@"Looking for photos and videos… %lu found in %lu "
                                             @"folders"),
                                         (unsigned long)items.count, (unsigned long)folders];
                    dispatch_async(dispatch_get_main_queue(), ^{
                        if (weak.scanning)
                            weak.navigationItem.prompt = line;
                    });
                }
            }
        }
        // Files Pixel already has (uploaded or queued) are left out of the upload.
        // Files Pixel has no record of can be checked with Google first.
        NSMutableArray<GSRemoteItem *> *remaining = items, *checkable = [NSMutableArray array];
        if (!stop && items.count && !weak.stopScan) {
            NSString *account = GSRequest(@{@"op" : @"accounts"}, nil)[@"selected"];
            NSArray<NSString *> *states =
                [account isKindOfClass:NSString.class] ? GSFileStatesForItems(items, account) : nil;
            if (states.count == items.count) {
                remaining = [NSMutableArray array];
                for (NSUInteger i = 0; i < items.count; i++) {
                    if (![states[i] isEqual:@"uploaded"] && ![states[i] isEqual:@"queued"])
                        [remaining addObject:items[i]];
                    if ([states[i] isEqual:@""] || [states[i] isEqual:@"failed"])
                        [checkable addObject:items[i]];
                }
            }
        }
        NSUInteger have = items.count - remaining.count;
        dispatch_async(dispatch_get_main_queue(), ^{
            GSServerBrowserController *view = weak;
            if (!view)
                return;
            view.scanning = NO;
            view.navigationItem.prompt = nil;
            [view updateButtons];
            if ([stop isEqual:@"cancelled"])
                return;
            if (stop) {
                GSAlert(view, GSL(@"Upload this folder and its subfolders…"),
                        GSRemoteReasonText(stop));
                return;
            }
            if (!items.count) {
                GSAlert(view, GSL(@"Upload this folder and its subfolders…"),
                        GSL(@"No photos or videos were found in the selection."));
                return;
            }
            NSMutableString *summary = [NSMutableString
                stringWithFormat:GSL(@"%lu photos and videos in %lu folders."),
                                 (unsigned long)items.count, (unsigned long)folders];
            if (unreadable)
                [summary
                    appendFormat:@" %@", [NSString stringWithFormat:GSL(@"%lu folders could not be "
                                                                        @"read."),
                                                                    (unsigned long)unreadable]];
            if (items.count >= GSMaxServerFiles)
                [summary appendFormat:@" %@", GSL(@"Only the first 20,000 are uploaded; upload "
                                                  @"the rest folder by folder.")];
            [view confirmScan:remaining checkable:checkable have:have summary:summary];
        });
    });
}
// Asks before uploading what a scan found; files Pixel has no record of can be checked
// with Google first, and the question comes back with what is left.
- (void)confirmScan:(NSArray<GSRemoteItem *> *)remaining
          checkable:(NSArray<GSRemoteItem *> *)checkable
               have:(NSUInteger)have
            summary:(NSString *)summary {
    NSMutableString *message = [summary mutableCopy];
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
    if (!remaining.count) {
        [confirm addAction:[UIAlertAction actionWithTitle:GSL(@"OK")
                                                    style:UIAlertActionStyleCancel
                                                  handler:nil]];
        [self presentViewController:confirm animated:YES completion:nil];
        return;
    }
    __weak GSServerBrowserController *weak = self;
    if (checkable.count)
        [confirm
            addAction:[UIAlertAction
                          actionWithTitle:GSL(@"Check with Google…")
                                    style:UIAlertActionStyleDefault
                                  handler:^(UIAlertAction *action) {
                                      [weak
                                          confirmCheck:checkable
                                            completion:^(NSDictionary *result) {
                                                NSIndexSet *found = result[@"indexes"];
                                                NSMutableSet *inGoogle = [NSMutableSet set];
                                                [found enumerateIndexesUsingBlock:^(NSUInteger i,
                                                                                    BOOL *stop) {
                                                    [inGoogle addObject:checkable[i]];
                                                }];
                                                NSMutableArray *left = [NSMutableArray array];
                                                for (GSRemoteItem *item in remaining)
                                                    if (![inGoogle containsObject:item])
                                                        [left addObject:item];
                                                NSString *after = [NSString
                                                    stringWithFormat:@"%@\n\n%@", summary,
                                                                     [weak
                                                                         checkSummary:result
                                                                                total:checkable
                                                                                          .count]];
                                                [weak confirmScan:left
                                                        checkable:@[]
                                                             have:have + inGoogle.count
                                                          summary:after];
                                            }];
                                  }]];
    [confirm addAction:[UIAlertAction actionWithTitle:GSL(@"Cancel")
                                                style:UIAlertActionStyleCancel
                                              handler:nil]];
    [confirm addAction:[UIAlertAction actionWithTitle:GSL(@"Upload")
                                                style:UIAlertActionStyleDefault
                                              handler:^(UIAlertAction *action) {
                                                  [weak send:remaining];
                                              }]];
    [self presentViewController:confirm animated:YES completion:nil];
}
@end

#pragma mark - Saved servers
@interface GSServersController ()
@property (nonatomic, copy) GSRemoteUpload upload;
@property (nonatomic, strong) NSArray<NSDictionary *> *servers;
@property (nonatomic) BOOL busy;
@end
@implementation GSServersController
- (instancetype)initWithUpload:(GSRemoteUpload)upload {
    if ((self = [super initWithStyle:UITableViewStyleInsetGrouped]))
        _upload = [upload copy];
    return self;
}
- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = GSL(@"Network servers");
    self.tableView.rowHeight = UITableViewAutomaticDimension;
    self.tableView.estimatedRowHeight = 56;
}
- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    self.servers = GSSavedServers();
    [self.tableView reloadData];
}
- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
    return 2;
}
- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    return section == 0 ? self.servers.count : 1;
}
- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    return section == 0 && self.servers.count ? GSL(@"Servers") : nil;
}
- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section {
    if (section == 0)
        return nil;
    return GSL(@"SMB works with Windows and Mac file sharing and most NAS (Synology, QNAP, "
               @"TrueNAS). WebDAV works with Nextcloud and NAS WebDAV servers. Passwords stay in "
               @"this iPhone's keychain. For a server at home, allow Local Network for "
               @"LiveContainer in iOS Settings > Privacy & Security > Local Network.");
}
- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)path {
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"server"];
    if (!cell)
        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle
                                      reuseIdentifier:@"server"];
    cell.textLabel.numberOfLines = 0;
    cell.detailTextLabel.numberOfLines = 0;
    cell.detailTextLabel.textColor = UIColor.secondaryLabelColor;
    if (path.section == 1) {
        cell.textLabel.text = self.busy ? GSL(@"Connecting…") : GSL(@"Add server…");
        cell.textLabel.textColor = self.busy ? UIColor.secondaryLabelColor : tableView.tintColor;
        cell.detailTextLabel.text = nil;
        cell.imageView.image = [UIImage systemImageNamed:@"plus.circle"];
        cell.accessoryType = UITableViewCellAccessoryNone;
        return cell;
    }
    NSDictionary *server = self.servers[path.row];
    cell.textLabel.text = server[@"name"];
    cell.textLabel.textColor = UIColor.labelColor;
    cell.detailTextLabel.text = GSServerSummary(server);
    cell.imageView.image = [UIImage systemImageNamed:@"server.rack"];
    cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
    return cell;
}
- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)path {
    [tableView deselectRowAtIndexPath:path animated:YES];
    if (self.busy)
        return;
    if (path.section == 1) {
        [self chooseKind];
        return;
    }
    NSDictionary *server = self.servers[path.row];
    NSString *start =
        [server[@"kind"] isEqual:@"smb"] && [server[@"start"] length] ? server[@"start"] : @"/";
    [self.navigationController
        pushViewController:[[GSServerBrowserController alloc] initWithServer:server
                                                                        path:start
                                                                      upload:self.upload]
                  animated:YES];
}
- (UISwipeActionsConfiguration *)tableView:(UITableView *)tableView
    trailingSwipeActionsConfigurationForRowAtIndexPath:(NSIndexPath *)path {
    if (path.section != 0 || self.busy)
        return nil;
    NSDictionary *server = self.servers[path.row];
    UIContextualAction *remove = [UIContextualAction
        contextualActionWithStyle:UIContextualActionStyleDestructive
                            title:GSL(@"Delete")
                          handler:^(UIContextualAction *action, UIView *view, void (^done)(BOOL)) {
                              GSDeleteServer(server[@"id"]);
                              self.servers = GSSavedServers();
                              [self.tableView reloadData];
                              done(YES);
                          }];
    UIContextualAction *edit = [UIContextualAction
        contextualActionWithStyle:UIContextualActionStyleNormal
                            title:GSL(@"Edit")
                          handler:^(UIContextualAction *action, UIView *view, void (^done)(BOOL)) {
                              [self presentForm:server[@"kind"] existing:server values:nil];
                              done(YES);
                          }];
    return [UISwipeActionsConfiguration configurationWithActions:@[ remove, edit ]];
}
- (void)chooseKind {
    UIAlertController *sheet =
        [UIAlertController alertControllerWithTitle:GSL(@"Add server…")
                                            message:nil
                                     preferredStyle:UIAlertControllerStyleActionSheet];
    [sheet addAction:[UIAlertAction actionWithTitle:GSL(@"SMB (Windows, Mac, most NAS)")
                                              style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction *action) {
                                                [self presentForm:@"smb" existing:nil values:nil];
                                            }]];
    [sheet addAction:[UIAlertAction actionWithTitle:GSL(@"WebDAV (Nextcloud, NAS)")
                                              style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction *action) {
                                                [self presentForm:@"webdav"
                                                         existing:nil
                                                           values:nil];
                                            }]];
    [sheet addAction:[UIAlertAction actionWithTitle:GSL(@"Cancel")
                                              style:UIAlertActionStyleCancel
                                            handler:nil]];
    UITableViewCell *cell = [self.tableView cellForRowAtIndexPath:[NSIndexPath indexPathForRow:0
                                                                                     inSection:1]];
    if (sheet.popoverPresentationController) {
        sheet.popoverPresentationController.sourceView = cell ?: self.view;
        sheet.popoverPresentationController.sourceRect = cell ? cell.bounds : self.view.bounds;
    }
    [self presentViewController:sheet animated:YES completion:nil];
}
static NSString *GSAddressText(NSDictionary *server) {
    if ([server[@"kind"] isEqual:@"webdav"])
        return server[@"url"] ?: @"";
    NSString *host = server[@"host"] ?: @"";
    if ([host containsString:@":"])
        host = [NSString stringWithFormat:@"[%@]", host];
    if ([server[@"port"] integerValue] > 0)
        host = [NSString stringWithFormat:@"%@:%@", host, server[@"port"]];
    NSString *start = server[@"start"];
    return start.length > 1 ? [NSString stringWithFormat:@"smb://%@%@", host, start] : host;
}
// values: name, address, user, password, domain from an earlier attempt (to edit again).
- (void)presentForm:(NSString *)kind existing:(NSDictionary *)existing values:(NSArray *)values {
    BOOL smb = [kind isEqual:@"smb"];
    UIAlertController *form = [UIAlertController
        alertControllerWithTitle:existing ? GSL(@"Edit server") : GSL(@"Add server…")
                         message:smb ? GSL(@"Address: the server name or IP address, optionally "
                                           @"with a share (smb://nas.local/Photos).")
                                     : GSL(@"Address: the WebDAV folder's URL, for example "
                                           @"https://nas.local:5006/photos.")
                  preferredStyle:UIAlertControllerStyleAlert];
    NSArray *initial = values ?: @[
        existing[@"name"] ?: @"", existing ? GSAddressText(existing) : @"",
        existing[@"user"] ?: @"", @"", existing[@"domain"] ?: @""
    ];
    NSArray *placeholders = @[
        GSL(@"Name (optional)"), smb ? @"nas.local" : @"https://nas.local:5006/photos",
        GSL(@"User name"), existing ? GSL(@"Password (unchanged if empty)") : GSL(@"Password"),
        GSL(@"Workgroup or domain (optional)")
    ];
    NSUInteger fields = smb ? 5 : 4;
    for (NSUInteger i = 0; i < fields; i++)
        [form addTextFieldWithConfigurationHandler:^(UITextField *field) {
            field.placeholder = placeholders[i];
            field.text = initial[i];
            field.autocorrectionType = UITextAutocorrectionTypeNo;
            field.spellCheckingType = UITextSpellCheckingTypeNo;
            field.autocapitalizationType =
                i == 0 ? UITextAutocapitalizationTypeWords : UITextAutocapitalizationTypeNone;
            if (i == 1)
                field.keyboardType = UIKeyboardTypeURL;
            if (i == 3) {
                field.secureTextEntry = YES;
                field.textContentType = UITextContentTypePassword;
            }
            if (i == 2)
                field.textContentType = UITextContentTypeUsername;
        }];
    [form addAction:[UIAlertAction actionWithTitle:GSL(@"Cancel")
                                             style:UIAlertActionStyleCancel
                                           handler:nil]];
    __weak UIAlertController *weakForm = form;
    [form addAction:[UIAlertAction actionWithTitle:GSL(@"Save")
                                             style:UIAlertActionStyleDefault
                                           handler:^(UIAlertAction *action) {
                                               NSMutableArray *entered = [NSMutableArray array];
                                               for (UITextField *field in weakForm.textFields)
                                                   [entered addObject:field.text ?: @""];
                                               while (entered.count < 5)
                                                   [entered addObject:@""];
                                               [self save:kind existing:existing values:entered];
                                           }]];
    [self presentViewController:form animated:YES completion:nil];
}
- (void)save:(NSString *)kind existing:(NSDictionary *)existing values:(NSArray *)values {
    NSDictionary *address = GSParseServerAddress(kind, values[1]);
    if (!address) {
        UIAlertController *alert =
            [UIAlertController alertControllerWithTitle:GSL(@"Check the address.")
                                                message:nil
                                         preferredStyle:UIAlertControllerStyleAlert];
        [alert addAction:[UIAlertAction actionWithTitle:GSL(@"Edit")
                                                  style:UIAlertActionStyleDefault
                                                handler:^(UIAlertAction *a) {
                                                    [self presentForm:kind
                                                             existing:existing
                                                               values:values];
                                                }]];
        [self presentViewController:alert animated:YES completion:nil];
        return;
    }
    NSMutableDictionary *server = [address mutableCopy];
    if (existing[@"id"])
        server[@"id"] = existing[@"id"];
    NSCharacterSet *space = NSCharacterSet.whitespaceAndNewlineCharacterSet;
    server[@"name"] = [values[0] stringByTrimmingCharactersInSet:space];
    NSString *user = [values[2] stringByTrimmingCharactersInSet:space];
    if (user.length)
        server[@"user"] = user;
    NSString *domain = [values[4] stringByTrimmingCharactersInSet:space];
    if ([kind isEqual:@"smb"] && domain.length)
        server[@"domain"] = domain;
    // Keep a trusted certificate only for the same WebDAV address.
    if ([existing[@"url"] isEqual:server[@"url"]] && [existing[@"pin"] length])
        server[@"pin"] = existing[@"pin"];
    NSString *typed = values[3];
    NSString *password = existing && !typed.length ? nil : typed;
    [self test:server password:password existing:existing values:values];
}
// Connects once before saving; a refusal can be edited or saved anyway.
- (void)test:(NSMutableDictionary *)server
    password:(NSString *)password
    existing:(NSDictionary *)existing
      values:(NSArray *)values {
    NSMutableDictionary *core = [GSServerForCore(server) mutableCopy];
    if (password)
        core[@"password"] = password;
    else if (existing)
        core[@"password"] = GSServerForCore(existing)[@"password"] ?: @"";
    if (![core[@"password"] length])
        [core removeObjectForKey:@"password"];
    NSString *path = [server[@"kind"] isEqual:@"smb"] ? server[@"start"] ?: @"/" : @"/";
    self.busy = YES;
    [self.tableView reloadData];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSError *error = nil;
        NSDictionary *reply = GSRequest(
            @{@"op" : @"remote_list",
              @"remote" : core,
              @"path" : path,
              @"cursor" : @0},
            &error);
        NSString *word = error.userInfo[@"GSCoreError"];
        dispatch_async(dispatch_get_main_queue(), ^{
            self.busy = NO;
            [self.tableView reloadData];
            NSString *fingerprint = reply[@"untrusted"];
            if ([fingerprint isKindOfClass:NSString.class] && fingerprint.length == 64) {
                GSAskToTrust(self, fingerprint, [server[@"pin"] length] > 0, ^{
                    server[@"pin"] = fingerprint;
                    [self test:server password:password existing:existing values:values];
                });
                return;
            }
            if (reply) {
                [self store:server password:password];
                return;
            }
            UIAlertController *alert = [UIAlertController
                alertControllerWithTitle:GSL(@"Could not connect")
                                 message:GSRemoteReasonText([word isKindOfClass:NSString.class]
                                                                ? word
                                                                : @"server_error")
                          preferredStyle:UIAlertControllerStyleAlert];
            [alert addAction:[UIAlertAction actionWithTitle:GSL(@"Edit")
                                                      style:UIAlertActionStyleDefault
                                                    handler:^(UIAlertAction *a) {
                                                        [self presentForm:server[@"kind"]
                                                                 existing:existing
                                                                   values:values];
                                                    }]];
            [alert addAction:[UIAlertAction actionWithTitle:GSL(@"Save anyway")
                                                      style:UIAlertActionStyleDefault
                                                    handler:^(UIAlertAction *a) {
                                                        [self store:server password:password];
                                                    }]];
            [alert addAction:[UIAlertAction actionWithTitle:GSL(@"Cancel")
                                                      style:UIAlertActionStyleCancel
                                                    handler:nil]];
            [self presentViewController:alert animated:YES completion:nil];
        });
    });
}
- (void)store:(NSDictionary *)server password:(NSString *)password {
    if (!GSSaveServer(server, password)) {
        GSAlert(self, GSL(@"Network servers"), GSL(@"Could not save the server."));
        return;
    }
    self.servers = GSSavedServers();
    [self.tableView reloadData];
}
@end
