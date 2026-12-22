#import "../Shared/GSLocalization.h"
#import "../Shared/IPCProtocol.h"
#import <UIKit/UIKit.h>
#import <Network/Network.h>
#import "libgotohp.h"
#import "../Native/GSNativeAccount.h"

// No external IPC in the jailed host. SSO can wait on main, so runtime snapshots
// must never wait on the core queue (including when exporting diagnostics).
static dispatch_queue_t GSCoreQueue;
// Library lookups go to Google and can take a second each; they must not hold up
// the queue that settings, imports and uploads use.
static dispatch_queue_t GSLookupQueue;
static dispatch_queue_t GSRemoteQueue;
static BOOL GSReady;
static NSTimeInterval GSLastInitAttempt;
static UIBackgroundTaskIdentifier GSBackgroundTask; // 0 == UIBackgroundTaskInvalid
static NSString *const GSBackgroundUploadsKey = @"dev.revancedphotos.backgroundUploads";
BOOL GSBackgroundUploadsEnabled(void) {
    return [NSUserDefaults.standardUserDefaults boolForKey:GSBackgroundUploadsKey];
}
static nw_path_monitor_t GSMonitor;
static NSLock *GSStateLock;
static NSMutableDictionary *GSState;
static void GSStateInitialize(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        GSStateLock = [NSLock new];
        GSState = [@{
            @"coreReady" : @NO,
            @"conditionsAccepted" : @NO,
            @"foreground" : @NO,
            @"path" : @"unknown",
            @"networkOnline" : @NO,
            @"wifi" : @NO,
            @"charging" : @NO,
            @"authorization" : @"not_checked"
        } mutableCopy];
    });
}
static void GSRecord(NSDictionary *values) {
    GSStateInitialize();
    [GSStateLock lock];
    [GSState addEntriesFromDictionary:values];
    [GSStateLock unlock];
}
NSDictionary *GSEmbeddedRuntimeSnapshot(void) {
    GSStateInitialize();
    [GSStateLock lock];
    NSDictionary *snapshot = [GSState copy];
    [GSStateLock unlock];
    return snapshot;
}
// Reason word of the last failed core reply on the calling thread (no_space, ...).
static _Thread_local __unsafe_unretained NSString *GSLastCoreError;
static NSDictionary *GSCall(NSDictionary *request, const char *role) {
    GSLastCoreError = nil;
    NSData *data = [NSJSONSerialization dataWithJSONObject:request options:0 error:nil];
    if (!data || data.length > GS_MAX_JSON)
        return nil;
    NSString *json = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
    char *raw = GunshotRequest((char *)json.UTF8String, (char *)role);
    if (!raw)
        return nil;
    NSData *reply = [NSData dataWithBytes:raw length:strlen(raw)];
    GunshotFree(raw);
    id parsed = [NSJSONSerialization JSONObjectWithData:reply options:0 error:nil];
    if (![parsed isKindOfClass:NSDictionary.class] || ![parsed[@"ok"] boolValue]) {
        id kind = [parsed isKindOfClass:NSDictionary.class] ? parsed[@"error"] : nil;
        // Only the fixed reason words the core sends; literals live for the process.
        for (NSString *known in @[
                 @"no_space", @"queue_full", @"invalid_request", @"storage_error", @"permission",
                 @"operation_failed", @"auth_failed", @"not_found", @"unreachable", @"timeout",
                 @"not_media", @"unsupported_link", @"cancelled", @"server_error",
                 @"untrusted_certificate", @"connection_refused", @"no_share_list"
             ])
            if ([kind isEqual:known])
                GSLastCoreError = known;
        return nil;
    }
    id payload = parsed[@"data"];
    if (!payload || payload == NSNull.null)
        return @{};
    return [payload isKindOfClass:NSDictionary.class] ? payload : nil; // Issue #77.
}
static void GSConditions(void) {
    NSDictionary *state = GSEmbeddedRuntimeSnapshot();
    if (!GSReady)
        return;
    // ObjC relational/logical expressions have type int: @(a && b) becomes JSON
    // 1/0, which Go correctly rejects for a bool field. Always box real booleans.
    NSDictionary *result = GSCall(
        @{
            @"op" : @"conditions",
            @"online" : ([state[@"foreground"] boolValue] && [state[@"networkOnline"] boolValue])
                ? @YES
                : @NO,
            @"wifi" : [state[@"wifi"] boolValue] ? @YES : @NO,
            @"charging" : [state[@"charging"] boolValue] ? @YES : @NO
        },
        "daemon");
    GSRecord(@{@"conditionsAccepted" : result ? @YES : @NO});
}
static void GSUpdateBackgroundTask(BOOL background) {
    UIApplication *app = UIApplication.sharedApplication;
    if (background && GSBackgroundTask == UIBackgroundTaskInvalid) {
        // Ask iOS for the usual extra time after leaving the app (about 30 s), so a
        // running upload survives a quick app switch and is otherwise stopped cleanly
        // after the core's grace period. With background uploads on, a LiveContainer
        // multitask window may keep the process running longer than that.
        GSBackgroundTask = [app beginBackgroundTaskWithName:@"GoToHP uploads"
                                          expirationHandler:^{
                                              UIBackgroundTaskIdentifier task = GSBackgroundTask;
                                              GSBackgroundTask = UIBackgroundTaskInvalid;
                                              GSRecord(@{@"backgroundTask" : @NO});
                                              if (task != UIBackgroundTaskInvalid)
                                                  [app endBackgroundTask:task];
                                          }];
        GSRecord(@{@"backgroundTask" : @(GSBackgroundTask != UIBackgroundTaskInvalid)});
    } else if (!background && GSBackgroundTask != UIBackgroundTaskInvalid) {
        UIBackgroundTaskIdentifier task = GSBackgroundTask;
        GSBackgroundTask = UIBackgroundTaskInvalid;
        GSRecord(@{@"backgroundTask" : @NO});
        [app endBackgroundTask:task];
    }
}
static void GSSampleApplication(void) {
    // Scene lifecycle matters for scene-based hosts and container guests. Inactive
    // foreground scenes still count, e.g. while a system sheet is presented.
    BOOL foreground =
        UIApplication.sharedApplication.applicationState != UIApplicationStateBackground;
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes)
        if (scene.activationState == UISceneActivationStateForegroundActive ||
            scene.activationState == UISceneActivationStateForegroundInactive) {
            foreground = YES;
            break;
        }
    GSUpdateBackgroundTask(!foreground);
    // With background uploads on, a running process counts as present: iOS stops it
    // when it suspends the app, and the queue resumes when the app returns.
    if (!foreground && GSBackgroundUploadsEnabled())
        foreground = YES;
    UIDeviceBatteryState state = UIDevice.currentDevice.batteryState;
    GSRecord(@{
        @"foreground" : @(foreground),
        @"charging" : (state == UIDeviceBatteryStateCharging || state == UIDeviceBatteryStateFull)
            ? @YES
            : @NO
    });
    dispatch_async(GSCoreQueue, ^{
        GSConditions();
    });
}
// Runs on GSCoreQueue. A failure (for example a protected file system right after a
// reboot) is retried later instead of disabling the service until relaunch (issue #77).
static void GSInitializeCore(void) {
    if (GSReady)
        return;
    NSTimeInterval now = NSProcessInfo.processInfo.systemUptime;
    if (GSLastInitAttempt > 0 && now - GSLastInitAttempt < 5)
        return;
    GSLastInitAttempt = now;
    NSURL *support = [NSFileManager.defaultManager URLsForDirectory:NSApplicationSupportDirectory
                                                          inDomains:NSUserDomainMask]
                         .firstObject;
    NSURL *root = [support URLByAppendingPathComponent:@"GoToHP" isDirectory:YES];
    if (!root || ![NSFileManager.defaultManager
                            createDirectoryAtURL:root
                     withIntermediateDirectories:YES
                                      attributes:@{
                                          NSFilePosixPermissions : @0700,
                                          NSFileProtectionKey :
                                              NSFileProtectionCompleteUntilFirstUserAuthentication
                                      }
                                           error:nil])
        return;
    [root setResourceValue:@YES forKey:NSURLIsExcludedFromBackupKey error:nil];
    GunshotSetHostBearerProvider((uintptr_t)&GSNativeBearer);
    GSReady = GunshotInitialize((char *)root.path.UTF8String) == 0;
    GSRecord(@{@"coreReady" : @(GSReady)});
    GSConditions();
}
static void GSStart(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        GSStateInitialize();
        GSCoreQueue = dispatch_queue_create("dev.tqmane.gunshot.embedded", DISPATCH_QUEUE_SERIAL);
        GSLookupQueue = dispatch_queue_create("dev.revancedphotos.lookup", DISPATCH_QUEUE_SERIAL);
        // Network downloads run for minutes; progress and cancel must reach them meanwhile.
        GSRemoteQueue =
            dispatch_queue_create("dev.revancedphotos.remote", DISPATCH_QUEUE_CONCURRENT);
        dispatch_async(GSCoreQueue, ^{
            GSInitializeCore();
        });
        dispatch_async(dispatch_get_main_queue(), ^{
            UIDevice.currentDevice.batteryMonitoringEnabled = YES;
            for (NSString *name in @[
                     UIApplicationDidBecomeActiveNotification,
                     UIApplicationDidEnterBackgroundNotification,
                     UIApplicationWillEnterForegroundNotification, UISceneDidActivateNotification,
                     UISceneWillDeactivateNotification, UISceneDidEnterBackgroundNotification,
                     UISceneWillEnterForegroundNotification,
                     UIDeviceBatteryStateDidChangeNotification
                 ])
                [NSNotificationCenter.defaultCenter addObserverForName:name
                                                                object:nil
                                                                 queue:NSOperationQueue.mainQueue
                                                            usingBlock:^(NSNotification *note) {
                                                                GSSampleApplication();
                                                            }];
            GSSampleApplication();
        });
        GSMonitor = nw_path_monitor_create();
        nw_path_monitor_set_update_handler(GSMonitor, ^(nw_path_t path) {
            nw_path_status_t status = nw_path_get_status(path);
            GSRecord(@{
                @"path" : status == nw_path_status_satisfied ? @"satisfied"
                : status == nw_path_status_satisfiable       ? @"requires_connection"
                                                             : @"unsatisfied",
                @"networkOnline" : status == nw_path_status_satisfied ? @YES : @NO,
                @"wifi" : @(nw_path_uses_interface_type(path, nw_interface_type_wifi))
            });
            dispatch_async(GSCoreQueue, ^{
                GSConditions();
            });
        });
        // Do not starve path callbacks behind SSO / Google endpoint validation.
        nw_path_monitor_set_queue(
            GSMonitor, dispatch_queue_create("dev.tqmane.gunshot.network", DISPATCH_QUEUE_SERIAL));
        nw_path_monitor_start(GSMonitor);
    });
}
void GSSetBackgroundUploads(BOOL enabled) {
    [NSUserDefaults.standardUserDefaults setBool:enabled forKey:GSBackgroundUploadsKey];
    dispatch_async(dispatch_get_main_queue(), ^{
        GSSampleApplication();
    });
}
NSDictionary *GSRequest(NSDictionary *request, NSError **error) {
    GSStart();
    // Repair missed lifecycle notifications when a settings page starts polling.
    if (NSThread.isMainThread)
        GSSampleApplication();
    else
        dispatch_async(dispatch_get_main_queue(), ^{
            GSSampleApplication();
        });
    NSString *op = request[@"op"];
    // Lookups (a network check, or reading two files for live_pair) run beside the
    // queue's serial core queue so they never hold up uploads.
    BOOL remote = [op hasPrefix:@"remote_"] && ![op isEqual:@"remote_hash"];
    BOOL lookup = [op isEqual:@"remote_hash"] || [op isEqual:@"live_pair"] || remote;
    NSObject *lock = [NSObject new];
    __block NSDictionary *result = nil;
    __block NSString *coreError = nil;
    __block BOOL abandoned = NO;
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    dispatch_block_t work = ^{
        @autoreleasepool {
            if (!GSReady && !lookup)
                GSInitializeCore(); // Only ever on GSCoreQueue.
            NSDictionary *value = nil;
            if (GSReady && ![op isEqual:@"conditions"]) {
                if (lookup) {
                    value = GSCall(request, "settings");
                } else {
                    GSConditions();
                    BOOL native = [op isEqual:@"account_native"];
                    if (native)
                        GSRecord(@{@"authorization" : @"checking"});
                    value =
                        GSCall(request,
                               [@[ @"begin", @"append", @"seal", @"account_native", @"album_batch" ]
                                   containsObject:op]
                                   ? "googlephotos"
                                   : "settings");
                    if (value && [op isEqual:@"upload_summary"])
                        GSRecord(@{@"uploadSummary" : value});
                    if (native)
                        GSRecord(@{@"authorization" : value ? @"validated" : @"failed"});
                }
            }
            NSString *kind = value ? nil : GSLastCoreError;
            @synchronized(lock) {
                if (!abandoned) {
                    result = value;
                    coreError = kind;
                }
            }
            dispatch_semaphore_signal(done);
        }
    };
    if (lookup && !GSReady && !NSThread.isMainThread)
        dispatch_sync(GSCoreQueue, ^{
            GSInitializeCore();
        });
    dispatch_queue_t queue = remote ? GSRemoteQueue : lookup ? GSLookupQueue : GSCoreQueue;
    if (NSThread.isMainThread) {
        // The core can wait on the main queue for a sign-in token. Waiting for it
        // here without a limit would deadlock the UI (issue #77), so give up after a
        // few seconds; the work still finishes in the background.
        dispatch_async(queue, work);
        if (dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC))) {
            @synchronized(lock) {
                abandoned = YES;
                result = nil;
            }
        }
    } else {
        dispatch_sync(queue, work);
    }
    if (!result && error) {
        NSMutableDictionary *info = [@{
            NSLocalizedDescriptionKey : GSL(@"Pixel request failed. Check the account, "
                                            @"storage and queue in this app.")
        } mutableCopy];
        if (coreError)
            info[@"GSCoreError"] = coreError; // no_space, queue_full, invalid_request, ...
        *error = [NSError errorWithDomain:@"Gunshot" code:1 userInfo:info];
    }
    return result;
}
