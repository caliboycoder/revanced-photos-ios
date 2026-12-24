#import "GSBatchPlan.h"
#import "GSBatchImport.h"
#import "GSRemote.h"

// Stored in Application Support/GoToHP/Resume: items.plist (written once when the batch
// starts) and progress.plist (which items are done, rewritten every few seconds). Both
// carry the plan's id, so items and progress of different batches never mix.
static NSObject *GSPlanLock(void) {
    static NSObject *lock;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        lock = [NSObject new];
    });
    return lock;
}
static NSURL *GSPlanTestFolder;
void GSBatchPlanUseFolder(NSURL *folder) {
    @synchronized(GSPlanLock()) {
        GSPlanTestFolder = folder;
    }
}
static NSURL *GSPlanFolder(void) {
    NSURL *folder = GSPlanTestFolder;
    if (!folder) {
        NSURL *support =
            [NSFileManager.defaultManager URLsForDirectory:NSApplicationSupportDirectory
                                                 inDomains:NSUserDomainMask]
                .firstObject;
        folder = [[support URLByAppendingPathComponent:@"GoToHP"
                                           isDirectory:YES] URLByAppendingPathComponent:@"Resume"
                                                                            isDirectory:YES];
    }
    [NSFileManager.defaultManager createDirectoryAtURL:folder
                           withIntermediateDirectories:YES
                                            attributes:@{
                                                NSFilePosixPermissions : @0700
                                            }
                                                 error:nil];
    return folder;
}
static NSURL *GSPlanFile(NSString *name) {
    return [GSPlanFolder() URLByAppendingPathComponent:name];
}
static id GSReadPlist(NSString *name) {
    NSData *data = [NSData dataWithContentsOfURL:GSPlanFile(name)];
    return data ? [NSPropertyListSerialization propertyListWithData:data
                                                            options:0
                                                             format:NULL
                                                              error:nil]
                : nil;
}
static BOOL GSWritePlist(NSString *name, id plist) {
    NSData *data = [NSPropertyListSerialization dataWithPropertyList:plist
                                                              format:NSPropertyListBinaryFormat_v1_0
                                                             options:0
                                                               error:nil];
    return data && [data writeToURL:GSPlanFile(name)
                            options:NSDataWritingAtomic |
                                    NSDataWritingFileProtectionCompleteUntilFirstUserAuthentication
                              error:nil];
}
static NSString *GSString(id value) {
    return [value isKindOfClass:NSString.class] ? value : nil;
}
// The stopped batch's summary (title, account, total, left, id); loaded once.
static NSDictionary *GSStoppedSummary;
static BOOL GSStoppedLoaded;
// Called with GSPlanLock held.
static NSDictionary *GSSummaryOf(NSDictionary *progress) {
    NSString *identifier = GSString(progress[@"id"]), *account = GSString(progress[@"account"]);
    NSUInteger total = [progress[@"total"] unsignedIntegerValue],
               done = [progress[@"doneCount"] unsignedIntegerValue];
    NSData *bits = progress[@"done"];
    if (!identifier.length || !account.length || !total || done > total ||
        ![bits isKindOfClass:NSData.class] || bits.length < (total + 7) / 8)
        return nil;
    return @{
        @"id" : identifier,
        @"title" : GSString(progress[@"title"]) ?: @"",
        @"account" : account,
        @"total" : @(total),
        @"left" : @(total - done)
    };
}
static void GSLoadSummaryLocked(void) {
    if (GSStoppedLoaded)
        return;
    GSStoppedLoaded = YES;
    NSDictionary *progress = GSReadPlist(@"progress.plist");
    GSStoppedSummary = [progress isKindOfClass:NSDictionary.class] ? GSSummaryOf(progress) : nil;
}
NSDictionary *GSStoppedBatch(void) {
    @synchronized(GSPlanLock()) {
        GSLoadSummaryLocked();
        return GSStoppedSummary;
    }
}
static void GSDiscardLocked(void) {
    [NSFileManager.defaultManager removeItemAtURL:GSPlanFile(@"progress.plist") error:nil];
    [NSFileManager.defaultManager removeItemAtURL:GSPlanFile(@"items.plist") error:nil];
    GSStoppedSummary = nil;
    GSStoppedLoaded = YES;
}
void GSDiscardStoppedBatch(void) {
    @synchronized(GSPlanLock()) {
        GSDiscardLocked();
    }
}

@interface GSBatchPlan ()
@property (nonatomic, readwrite) NSArray *items;
@property (nonatomic, readwrite, copy) NSString *title;
@property (nonatomic, readwrite) NSArray<NSURL *> *roots;
@property (nonatomic, copy) NSString *identifier, *account;
// A new plan's items as saved, and its picked roots: bookmarks (or NSNull) and paths.
@property (nonatomic, strong) NSArray *saved, *bookmarks, *rootPaths;
@property (nonatomic, strong) NSMutableData *done;
@property (nonatomic) NSUInteger doneCount;
@property (nonatomic) BOOL stored, dirty;
@property (nonatomic) NSTimeInterval lastSave;
@end

// The forms a path may take: as given, and with symbolic links resolved (/var and
// /private/var on iOS).
static NSArray<NSString *> *GSPathForms(NSURL *url) {
    NSString *plain = url.path, *resolved = url.URLByResolvingSymlinksInPath.path;
    if (!plain.length)
        return @[];
    return resolved.length && ![resolved isEqual:plain] ? @[ plain, resolved ] : @[ plain ];
}
static NSArray *GSMatchRoot(NSString *path, NSArray<NSArray<NSString *> *> *rootForms) {
    for (NSUInteger i = 0; i < rootForms.count; i++)
        for (NSString *root in rootForms[i]) {
            if ([path isEqual:root])
                return @[ @(i), @"" ];
            NSString *prefix = [root hasSuffix:@"/"] ? root : [root stringByAppendingString:@"/"];
            if ([path hasPrefix:prefix] && path.length > prefix.length)
                return @[ @(i), [path substringFromIndex:prefix.length] ];
        }
    return nil;
}
// A file as @[root index, path inside the root ("" for the root itself)], or nil.
static NSArray *GSRelativeFile(NSURL *file, NSArray<NSArray<NSString *> *> *rootForms) {
    if (![file isKindOfClass:NSURL.class] || !file.isFileURL || !file.path.length)
        return nil;
    // Files found in a picked folder start with its path; resolve links only otherwise.
    return GSMatchRoot(file.path, rootForms)
               ?: GSMatchRoot(file.URLByResolvingSymlinksInPath.path ?: @"", rootForms);
}
static NSDictionary *GSSaveItem(id item, NSArray<NSArray<NSString *> *> *rootForms) {
    if ([item isKindOfClass:GSRemoteItem.class]) {
        GSRemoteItem *remote = item;
        NSMutableDictionary *entry = [NSMutableDictionary dictionary];
        if (remote.url.length) {
            entry[@"u"] = remote.url;
            if (remote.ref.length)
                entry[@"r"] = remote.ref;
        } else if (remote.serverID.length && remote.path.length) {
            entry[@"sid"] = remote.serverID;
            entry[@"p"] = remote.path;
        } else
            return nil;
        if (remote.size > 0)
            entry[@"s"] = @(remote.size);
        if (remote.date)
            entry[@"d"] = @(remote.date.timeIntervalSince1970);
        return entry;
    }
    GSFileItem *group = [item isKindOfClass:GSFileItem.class] ? item : nil;
    NSArray *urls = group ? group.files : ([item isKindOfClass:NSURL.class] ? @[ item ] : nil);
    if (!urls.count || urls.count > 2)
        return nil;
    NSMutableArray *files = [NSMutableArray array];
    for (NSURL *url in urls) {
        NSArray *relative = GSRelativeFile(url, rootForms);
        if (!relative)
            return nil;
        [files addObject:relative];
    }
    NSMutableDictionary *entry = [@{@"f" : files} mutableCopy];
    if (group.date)
        entry[@"d"] = @(group.date.timeIntervalSince1970);
    return entry;
}

@implementation GSBatchPlan
+ (instancetype)planWithItems:(NSArray *)items
                        title:(NSString *)title
                        roots:(NSArray<NSURL *> *)roots {
    if (!items.count)
        return nil;
    NSMutableArray *rootForms = [NSMutableArray array], *bookmarks = [NSMutableArray array],
                   *rootPaths = [NSMutableArray array];
    for (NSURL *root in roots) {
        if (![root isKindOfClass:NSURL.class] || !root.isFileURL || !root.path.length)
            return nil;
        [rootForms addObject:GSPathForms(root)];
        [rootPaths addObject:root.path];
        // Made while the picked item is open; resolving it later reopens it.
        NSData *bookmark = [root bookmarkDataWithOptions:0
                          includingResourceValuesForKeys:nil
                                           relativeToURL:nil
                                                   error:nil];
        [bookmarks addObject:bookmark ?: NSNull.null];
    }
    NSMutableArray *saved = [NSMutableArray arrayWithCapacity:items.count];
    for (id item in items) {
        @autoreleasepool {
            NSDictionary *entry = GSSaveItem(item, rootForms);
            if (!entry)
                return nil;
            [saved addObject:entry];
        }
    }
    GSBatchPlan *plan = [GSBatchPlan new];
    plan.items = [items copy];
    plan.title = title ?: @"";
    plan.identifier = NSUUID.UUID.UUIDString;
    plan.saved = saved;
    plan.bookmarks = bookmarks;
    plan.rootPaths = rootPaths;
    plan.roots = @[];
    plan.done = [NSMutableData dataWithLength:(items.count + 7) / 8];
    return plan;
}
// Called with GSPlanLock held.
- (BOOL)writeProgressLocked {
    NSDictionary *progress = @{
        @"version" : @1,
        @"id" : self.identifier,
        @"title" : self.title,
        @"account" : self.account ?: @"",
        @"total" : @(self.items.count),
        @"done" : self.done,
        @"doneCount" : @(self.doneCount)
    };
    if (!GSWritePlist(@"progress.plist", progress))
        return NO;
    GSStoppedSummary = GSSummaryOf(progress);
    GSStoppedLoaded = YES;
    self.dirty = NO;
    self.lastSave = NSProcessInfo.processInfo.systemUptime;
    return YES;
}
- (BOOL)beginForAccount:(NSString *)account {
    if (!account.length)
        return NO;
    self.account = account;
    if (self.stored) // A resumed plan.
        return YES;
    NSDictionary *list = @{
        @"version" : @1,
        @"id" : self.identifier,
        @"title" : self.title,
        @"items" : self.saved ?: @[],
        @"roots" : self.bookmarks ?: @[],
        @"rootPaths" : self.rootPaths ?: @[]
    };
    @synchronized(GSPlanLock()) {
        // The old progress goes first, so no crash leaves these items with it.
        GSDiscardLocked();
        if (!GSWritePlist(@"items.plist", list) || ![self writeProgressLocked]) {
            GSDiscardLocked();
            return NO;
        }
        self.stored = YES;
    }
    self.saved = nil;
    return YES;
}
- (BOOL)wasDone:(NSUInteger)index {
    if (index >= self.items.count)
        return NO;
    const uint8_t *bits = self.done.bytes;
    return (bits[index / 8] >> (index % 8)) & 1;
}
- (void)markDone:(NSUInteger)index {
    if (index >= self.items.count || [self wasDone:index])
        return;
    uint8_t *bits = self.done.mutableBytes;
    bits[index / 8] |= (uint8_t)(1 << (index % 8));
    self.doneCount++;
    self.dirty = YES;
}
- (void)saveProgress:(BOOL)force {
    if (!self.stored || !self.dirty)
        return;
    if (!force && NSProcessInfo.processInfo.systemUptime - self.lastSave < 2)
        return;
    @synchronized(GSPlanLock()) {
        // Only while this plan is the stored one (never over a newer batch).
        GSLoadSummaryLocked();
        if ([GSStoppedSummary[@"id"] isEqual:self.identifier])
            [self writeProgressLocked];
    }
}
- (void)finish:(BOOL)complete {
    if (!self.stored)
        return;
    if (!complete) {
        [self saveProgress:YES];
        return;
    }
    @synchronized(GSPlanLock()) {
        GSLoadSummaryLocked();
        if ([GSStoppedSummary[@"id"] isEqual:self.identifier])
            GSDiscardLocked();
    }
}
@end

// A path saved inside a root must stay inside it.
static BOOL GSSafeRelative(NSString *relative) {
    if (!relative)
        return NO;
    for (NSString *part in [relative componentsSeparatedByString:@"/"])
        if ([part isEqual:@".."])
            return NO;
    return YES;
}
GSBatchPlan *GSLoadStoppedBatch(NSString **reason) {
    NSDictionary *list = nil, *progress = nil;
    @synchronized(GSPlanLock()) {
        list = GSReadPlist(@"items.plist");
        progress = GSReadPlist(@"progress.plist");
    }
    NSString *why = @"unreadable";
    GSBatchPlan *plan = nil;
    NSMutableArray<NSURL *> *started = [NSMutableArray array];
    NSDictionary *summary =
        [progress isKindOfClass:NSDictionary.class] ? GSSummaryOf(progress) : nil;
    NSArray *saved = [list isKindOfClass:NSDictionary.class] ? list[@"items"] : nil;
    NSArray *bookmarks = [list isKindOfClass:NSDictionary.class] ? list[@"roots"] : nil;
    NSArray *rootPaths = [list isKindOfClass:NSDictionary.class] ? list[@"rootPaths"] : nil;
    if (summary && [list[@"id"] isEqual:summary[@"id"]] && [saved isKindOfClass:NSArray.class] &&
        saved.count == [summary[@"total"] unsignedIntegerValue] &&
        [bookmarks isKindOfClass:NSArray.class] && [rootPaths isKindOfClass:NSArray.class] &&
        bookmarks.count == rootPaths.count) {
        plan = [GSBatchPlan new];
        plan.identifier = summary[@"id"];
        plan.title = summary[@"title"];
        plan.account = summary[@"account"];
        plan.done = [progress[@"done"] mutableCopy];
        plan.doneCount = [progress[@"doneCount"] unsignedIntegerValue];
        NSMutableDictionary *servers = [NSMutableDictionary dictionary];
        NSArray<NSDictionary *> *known = nil;
        // Picked roots, opened when the first Files item needs them: NSURL, or NSNull
        // when Files no longer opens it.
        NSMutableArray *roots = nil;
        NSMutableArray *items = [NSMutableArray arrayWithCapacity:saved.count];
        plan.items = saved; // Counts only: wasDone: checks the index range.
        for (NSUInteger index = 0; plan && index < saved.count; index++) {
            NSDictionary *entry = saved[index];
            if (![entry isKindOfClass:NSDictionary.class]) {
                plan = nil;
                break;
            }
            NSDate *date = [entry[@"d"] isKindOfClass:NSNumber.class]
                               ? [NSDate dateWithTimeIntervalSince1970:[entry[@"d"] doubleValue]]
                               : nil;
            if (GSString(entry[@"u"]).length || GSString(entry[@"sid"]).length) {
                GSRemoteItem *item = [GSRemoteItem new];
                item.size = [entry[@"s"] longLongValue];
                item.date = date;
                if (GSString(entry[@"u"]).length) {
                    item.url = entry[@"u"];
                    item.ref = GSString(entry[@"r"]);
                } else {
                    NSString *identifier = entry[@"sid"];
                    if (!servers[identifier]) {
                        known = known ?: GSSavedServers();
                        for (NSDictionary *s in known)
                            if ([s[@"id"] isEqual:identifier])
                                servers[identifier] = GSServerForCore(s);
                    }
                    if (!servers[identifier] || !GSString(entry[@"p"]).length) {
                        why = servers[identifier] ? @"unreadable" : @"server_removed";
                        plan = nil;
                        break;
                    }
                    item.server = servers[identifier];
                    item.serverID = identifier;
                    item.path = entry[@"p"];
                }
                [items addObject:item];
                continue;
            }
            NSArray *files = entry[@"f"];
            if (![files isKindOfClass:NSArray.class] || !files.count || files.count > 2) {
                plan = nil;
                break;
            }
            if (!roots) {
                roots = [NSMutableArray array];
                for (id data in bookmarks) {
                    BOOL stale = NO;
                    NSURL *root =
                        [data isKindOfClass:NSData.class]
                            ? [NSURL URLByResolvingBookmarkData:data
                                                        options:NSURLBookmarkResolutionWithoutUI
                                                  relativeToURL:nil
                                            bookmarkDataIsStale:&stale
                                                          error:nil]
                            : nil;
                    if (root && [root startAccessingSecurityScopedResource])
                        [started addObject:root];
                    if (root && ![NSFileManager.defaultManager fileExistsAtPath:root.path])
                        root = nil;
                    [roots addObject:root ?: NSNull.null];
                }
            }
            NSMutableArray<NSURL *> *urls = [NSMutableArray array];
            for (NSArray *file in files) {
                NSUInteger rootIndex = [file isKindOfClass:NSArray.class] && file.count == 2
                                           ? [file[0] unsignedIntegerValue]
                                           : NSNotFound;
                NSString *relative = rootIndex != NSNotFound ? GSString(file[1]) : nil;
                if (rootIndex >= roots.count || !GSSafeRelative(relative) ||
                    ![rootPaths[rootIndex] isKindOfClass:NSString.class]) {
                    plan = nil;
                    break;
                }
                NSURL *root = [roots[rootIndex] isKindOfClass:NSURL.class] ? roots[rootIndex] : nil;
                if (!root && ![plan wasDone:index]) {
                    // Files no longer opens it, and this item still needs uploading.
                    why = @"files_unavailable";
                    plan = nil;
                    break;
                }
                // A done item of a root that is gone keeps its place; it is skipped.
                root = root ?: [NSURL fileURLWithPath:rootPaths[rootIndex]];
                [urls
                    addObject:relative.length ? [root URLByAppendingPathComponent:relative] : root];
            }
            if (!plan)
                break;
            GSFileItem *item = [GSFileItem new];
            item.files = urls;
            item.date = date;
            [items addObject:item];
        }
        if (plan) {
            plan.items = items;
            plan.roots = started;
            plan.stored = YES;
        }
    }
    if (!plan) {
        for (NSURL *root in started)
            [root stopAccessingSecurityScopedResource];
        if (reason)
            *reason = why;
    }
    return plan;
}
