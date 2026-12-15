#ifdef GS_TEST_LEGACY
#define GS_ERROR_LABEL errorCode
#define GS_ERROR_TYPE NSInteger
#define GS_NO_ERROR 0
#define GS_FAILURE 73
#else
#define GS_ERROR_LABEL error
#define GS_ERROR_TYPE id
#define GS_NO_ERROR nil
#define GS_FAILURE error
#endif
#import "host_profile.h"
#import "../Native/GSBackupRequests.h"
#import "../Native/GSNativeRouting.h"
#import "native_account_fixture.h"
#import "../Shared/IPCProtocol.h"
#import <objc/runtime.h>
#import <objc/message.h>
#include <assert.h>
#include <stdatomic.h>
static BOOL remoteMatch = YES, holdNativeCompletion;
static atomic_ulong queued, conditionReads, cancelRequests;
static atomic_long uploadedBytes, totalBytes;
static NSUInteger nativeStarts, nativePayload, successes, failures;
static NSUInteger backgroundQueueCompletions;
static BOOL backgroundFingerprintError;
static atomic_bool foreground = YES, online = YES, wifi = YES, charging = YES, paused = NO,
                   holdJob = NO, failJob = NO, switchDuringExport = NO;
static PHSAccount *primaryAccount, *otherAccount;
// Native existence fingerprints expose a SHA-1 hex digest.
@interface GMUFingerprint : NSObject
@property (nonatomic, copy) NSString *sha1HexDigest;
@end
@implementation GMUFingerprint
@end
static GMUFingerprint *fixtureFingerprint;
static atomic_ulong exports;
static atomic_bool writeExport = NO, exportRendered = NO, fixtureRAWOnly = NO;
static NSArray *lastImported;
static atomic_bool renderedFixture = NO;
// PhotoKit's current rendering, which Google Photos fingerprints.
@interface PHImageRequestOptions : NSObject
@property (nonatomic) NSInteger version, deliveryMode;
@property (nonatomic) BOOL networkAccessAllowed;
@end
@implementation PHImageRequestOptions
@end
@interface PHImageManager : NSObject
@end
@implementation PHImageManager
+ (instancetype)defaultManager {
    return [self new];
}
- (int32_t)requestImageDataAndOrientationForAsset:(id)asset
                                          options:(PHImageRequestOptions *)options
                                    resultHandler:(void (^)(NSData *, NSString *, uint32_t,
                                                            NSDictionary *))handler {
    BOOL current = options.version == 0;
    handler(atomic_load(&renderedFixture) && current
                ? [@"rendered-bytes" dataUsingEncoding:NSUTF8StringEncoding]
                : nil,
            @"public.heic", 1, nil);
    return 1;
}
@end
// Test hooks of GSBackupRequests.m: the upload memory in a scratch file.
void GSBackupRequestsUseUploadedAssetsFile(NSURL *url);
NSDictionary *GSBackupRequestsUploadedAsset(NSString *key);
void GSBackupRequestsSetUploadedAsset(NSString *key, NSDictionary *entry);
static NSURL *FreshUploadMemory(void) {
    NSURL *url = [NSURL fileURLWithPath:[NSTemporaryDirectory()
                                            stringByAppendingPathComponent:NSUUID.UUID.UUIDString]];
    GSBackupRequestsUseUploadedAssetsFile(url);
    return url;
}
static void WaitForCount(NSString *key, NSInteger expected) {
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:3];
    while ([GSBackupRequestsSnapshot()[key] integerValue] < expected &&
           deadline.timeIntervalSinceNow > 0)
        [NSRunLoop.currentRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.01]];
    assert([GSBackupRequestsSnapshot()[key] integerValue] == expected);
}
BOOL GSAssetIsRAWOnly(PHAsset *asset) {
    return atomic_load(&fixtureRAWOnly);
}
@implementation PHAsset
@end
@interface GSFixtureBundle : NSBundle
@end
@implementation GSFixtureBundle
- (id)objectForInfoDictionaryKey:(NSString *)key {
    return [key isEqual:@"CFBundleExecutable"] ? @"GooglePhotos" : GSFixtureVersion;
}
@end
static id Bundle(id self, SEL s) {
    return [GSFixtureBundle new];
}
BOOL GSUploadHostForeground(void) {
    return atomic_load(&foreground);
}
NSDictionary *GSEmbeddedRuntimeSnapshot(void) {
    conditionReads++;
    return @{
        @"foreground" : @(atomic_load(&foreground)),
        @"conditionsAccepted" : @YES,
        @"networkOnline" : @(atomic_load(&online)),
        @"wifi" : @(atomic_load(&wifi)),
        @"charging" : @(atomic_load(&charging))
    };
}
NSDictionary *GSRequest(NSDictionary *request, NSError **error) {
    assert(!NSThread.isMainThread);
    if ([request[@"op"] isEqual:@"accounts"])
        return @{@"selected" : @"test@example.com"};
    if ([request[@"op"] isEqual:@"options"])
        return @{
            @"quality" : @"original",
            @"wifiOnly" : @YES,
            @"chargingOnly" : @YES,
            @"paused" : @(atomic_load(&paused))
        };
    if ([request[@"op"] isEqual:@"upload_summary"]) {
        conditionReads++;
        return @{
            @"conditions" : @{
                @"online" : @(atomic_load(&online)),
                @"wifi" : @(atomic_load(&wifi)),
                @"charging" : @(atomic_load(&charging)),
                @"paused" : @(atomic_load(&paused))
            }
        };
    }
    if ([request[@"op"] isEqual:@"job"])
        return atomic_load(&holdJob) ? @{
            @"state" : @"uploading",
            @"uploaded" : @(atomic_load(&uploadedBytes)),
            @"total" : @(atomic_load(&totalBytes))
        }
               : atomic_load(&failJob)
                   ? @{@"state" : @"failed"}
                   : @{@"state" : @"completed", @"mediaKey" : @"real-server-key"};
    if ([request[@"op"] isEqual:@"cancel"])
        cancelRequests++;
    return @{};
}
NSArray *GSExportAsset(PHAsset *asset, NSURL *directory, NSError **error) {
    assert(!NSThread.isMainThread);
    if (atomic_load(&switchDuringExport))
        dispatch_sync(dispatch_get_main_queue(), ^{
            GSFixtureSelectAccount(otherAccount);
        });
    exports++;
    NSURL *file = [directory URLByAppendingPathComponent:@"original.heic"];
    if (atomic_load(&exportRendered)) { // ProRAW: rendered image first, then the DNG.
        NSURL *rendered = [directory URLByAppendingPathComponent:@"rendered.heic"],
              *raw = [directory URLByAppendingPathComponent:@"original.DNG"];
        [[@"rendered-bytes" dataUsingEncoding:NSUTF8StringEncoding] writeToURL:rendered
                                                                    atomically:NO];
        [[@"fixture-bytes" dataUsingEncoding:NSUTF8StringEncoding] writeToURL:raw atomically:NO];
        return @[ rendered, raw ];
    }
    if (atomic_load(&writeExport))
        [[@"fixture-bytes" dataUsingEncoding:NSUTF8StringEncoding] writeToURL:file atomically:NO];
    return @[ file ];
}
NSString *GSImportFiles(NSArray *files, NSString *account, NSString *quality, NSDate *date,
                        NSError **error) {
    assert([quality isEqual:@"original"]);
    @synchronized(PHAsset.class) {
        queued++;
        lastImported = [files valueForKey:@"lastPathComponent"];
    }
    return @"job";
}
NSString *GSImportFilesForAsset(NSArray *files, NSString *account, NSString *quality, NSDate *date,
                                NSString *asset, NSError **error) {
    return GSImportFiles(files, account, quality, date, error);
}
@interface Credentials : NSObject
@property (nonatomic, strong) id accountID;
@end
@implementation Credentials
@end
@interface GMUUploadRequest : NSObject
@property (nonatomic, strong) Credentials *credentials;
@property (nonatomic, strong) id delegate;
- (double)progress;
- (void)startFetcher;
- (_Bool)didStart;
- (void)didCompleteWithSuccess:(_Bool)success
            resultantMediaItem:(id)item
                GS_ERROR_LABEL:(GS_ERROR_TYPE)error;
@end
@implementation GMUUploadRequest
- (double)progress {
    return 0.125;
}
- (void)startFetcher {
    nativePayload++;
}
- (_Bool)didStart {
    return NO;
}
- (void)didCompleteWithSuccess:(_Bool)success
            resultantMediaItem:(id)item
                GS_ERROR_LABEL:(GS_ERROR_TYPE)error {
    if (success && !error)
        successes++;
    else
        failures++;
}
@end
@protocol ProgressRequest <NSObject>
@property (nonatomic, strong) PHAsset *asset;
@property (nonatomic, strong) id delegate;
- (double)progress;
- (void)start;
- (void)cancel;
@end
@interface GMUAssetUploadRequest : GMUUploadRequest <ProgressRequest>
@property (nonatomic, strong) PHAsset *asset;
- (void)fingerprintDidComplete:(id)fingerprint error:(id)error;
- (void)start;
- (_Bool)shouldTimeout;
- (void)cancel;
@end
@implementation GMUAssetUploadRequest
- (void)fingerprintDidComplete:(id)fingerprint error:(id)error {
}
- (void)start {
    nativeStarts++;
    if (fixtureFingerprint)
        [self fingerprintDidComplete:fixtureFingerprint error:nil];
    if (holdNativeCompletion)
        return;
    if (remoteMatch)
        [self didCompleteWithSuccess:YES resultantMediaItem:nil GS_ERROR_LABEL:GS_NO_ERROR];
    else
        [self startFetcher];
}
- (_Bool)shouldTimeout {
    return YES;
}
- (void)cancel {
}
@end
// A separate class as in the real app, not a subclass of GMUAssetUploadRequest.
@interface GMULivePhotoSingleUploadRequest : NSObject <ProgressRequest>
@property (nonatomic, strong) Credentials *credentials;
@property (nonatomic, strong) id delegate;
- (double)progress;
- (_Bool)didStart;
@property (nonatomic, strong) PHAsset *asset;
- (void)start;
- (_Bool)shouldTimeout;
- (void)cancel;
- (void)didCompleteWithError:(id)error resultantMediaItem:(id)item;
@end
@implementation GMULivePhotoSingleUploadRequest
- (double)progress {
    return 0.125;
}
- (_Bool)didStart {
    return NO;
}
- (void)start {
    if ([self didStart])
        return;
    nativeStarts++;
    [self didCompleteWithError:nil resultantMediaItem:@"live-server-item"];
}
- (_Bool)shouldTimeout {
    return YES;
}
- (void)cancel {
}
- (void)didCompleteWithError:(id)error resultantMediaItem:(id)item {
    if (item && !error)
        successes++;
    else
        failures++;
}
@end
@interface GMUBackgroundAssetUploadRequest : NSObject <ProgressRequest>
@property (nonatomic, strong) Credentials *credentials;
@property (nonatomic, strong) id delegate;
- (double)progress;
- (_Bool)didStart;
@property (nonatomic, strong) PHAsset *asset;
- (void)start;
- (_Bool)shouldTimeout;
- (void)cancel;
- (void)finishUpload;
- (void)beginUploadMediaRequestWithFingerprint:(id)fingerprint;
#ifdef GS_TEST_LEGACY
- (void)handleErrorWithCode:(NSInteger)code;
#else
- (void)handleError:(id)error;
#endif
// Unlike the foreground request, this takes an object in both audited IPAs.
- (void)blueprintDidComplete:(_Bool)success mediaItem:(id)item error:(id)error;
@end
@implementation GMUBackgroundAssetUploadRequest
- (double)progress {
    return 0.125;
}
- (_Bool)didStart {
    return NO;
}
- (void)start {
    nativeStarts++;
    if (backgroundFingerprintError) {
#ifdef GS_TEST_LEGACY
        [self handleErrorWithCode:73];
#else
        [self handleError:[NSError errorWithDomain:@"fixture" code:73 userInfo:nil]];
#endif
    } else if (remoteMatch)
        [self finishUpload];
    else
        [self beginUploadMediaRequestWithFingerprint:@"missing-fingerprint"];
}
- (_Bool)shouldTimeout {
    return YES;
}
- (void)cancel {
}
- (void)finishUpload {
    backgroundQueueCompletions++;
    successes++;
}
#ifdef GS_TEST_LEGACY
- (void)handleErrorWithCode:(NSInteger)code {
    assert(code);
    backgroundQueueCompletions++;
    failures++;
}
#else
- (void)handleError:(id)error {
    assert(error);
    backgroundQueueCompletions++;
    failures++;
}
#endif
- (void)beginUploadMediaRequestWithFingerprint:(id)fingerprint {
    // The real class sends through a background NSURLSession, bypassing startFetcher.
    nativePayload++;
    [self blueprintDidComplete:YES mediaItem:nil error:nil];
}
- (void)blueprintDidComplete:(_Bool)success mediaItem:(id)item error:(id)error {
    if (success && !error)
        successes++;
    else
        failures++;
}
@end
// A separate Live Photo scheduler variant with the same live completion.
@interface GMULivePhotoUploadRequest : NSObject <ProgressRequest>
@property (nonatomic, strong) Credentials *credentials;
@property (nonatomic, strong) id delegate;
- (double)progress;
- (_Bool)didStart;
@property (nonatomic, strong) PHAsset *asset;
- (void)start;
- (_Bool)shouldTimeout;
- (void)cancel;
- (void)didCompleteWithError:(id)error resultantMediaItem:(id)item;
@end
@implementation GMULivePhotoUploadRequest
- (double)progress {
    return 0.125;
}
- (_Bool)didStart {
    return NO;
}
- (void)start {
    if ([self didStart])
        return;
    nativeStarts++;
    [self didCompleteWithError:nil resultantMediaItem:@"live-upload-server-item"];
}
- (_Bool)shouldTimeout {
    return YES;
}
- (void)cancel {
}
- (void)didCompleteWithError:(id)error resultantMediaItem:(id)item {
    if (item && !error)
        successes++;
    else
        failures++;
}
@end
// Locked Folder requests are identified by class or by their locked delegate.
@interface PHSLockedPhotoMediaUploadRequest : GMUAssetUploadRequest
@end
@implementation PHSLockedPhotoMediaUploadRequest
@end
@interface PHSLockedPhotoBackupControllerImpl : NSObject
@end
@implementation PHSLockedPhotoBackupControllerImpl
@end
static id Request(Class c, id account) {
    id r = [c new];
    PHAsset *asset = [PHAsset new];
    asset.localIdentifier = NSUUID.UUID.UUIDString;
    [r setAsset:asset];
    Credentials *cred = [Credentials new];
    cred.accountID = account;
    [r setCredentials:cred];
    return r;
}
@interface PHSLocalAsset : NSObject
@property (nonatomic, strong) PHAsset *phAsset;
@property (nonatomic) _Bool isLocked;
@end
@implementation PHSLocalAsset
@end
static id lastManualRequest;
@interface PHSBackupActionBehaviorImpl : NSObject
- (void)backupLocalAssets:(id)assets;
@end
@implementation PHSBackupActionBehaviorImpl
- (void)backupLocalAssets:(id)assets {
    lastManualRequest = Request(GMUAssetUploadRequest.class,
                                [[GIPGaiaAccountID alloc] initWithGaiaID:@"fixture-user-A"]);
    [lastManualRequest start];
}
@end
@interface PHSActionsGridModel : PHSBackupActionBehaviorImpl
@end
@implementation PHSActionsGridModel
- (void)backupLocalAssets:(id)assets {
    [super backupLocalAssets:assets];
}
@end
void GSPresentRoutedAssets(NSArray *assets, NSString *account) {
    assert(!"manual action bypassed native completion");
}
static void Await(BOOL (^done)(void)) {
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:5];
    while (!done() && deadline.timeIntervalSinceNow > 0)
        [NSRunLoop.currentRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.01]];
    assert(done());
}
static void Drain(NSUInteger expected) {
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:5];
    while (successes + failures < expected && deadline.timeIntervalSinceNow > 0)
        [NSRunLoop.currentRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.01]];
    assert(successes + failures == expected);
}
static void Scotty(id object, SEL selector, id asset, BOOL cellular, BOOL background, id start,
                   id progress, void (^released)(void), void (^done)(id, id)) {
    nativePayload++;
    if (released)
        released();
    if (done)
        done(@"native-result", nil);
}
static void Stateless(id object, SEL selector, id asset, BOOL cellular, id progress,
                      void (^done)(id, id)) {
    nativePayload++;
    if (done)
        done(@"native-result", nil);
}
// The audited manual dialog aggregates request.progress when this delegate fires.
@interface ProgressDelegate : NSObject
@property (nonatomic) NSUInteger notifications;
@property (nonatomic) double displayedProgress;
- (void)uploadRequestDidProgress:(id)request;
@end
@implementation ProgressDelegate
- (void)uploadRequestDidProgress:(id)request {
    assert(NSThread.isMainThread);
    self.notifications++;
    self.displayedProgress = [(id<ProgressRequest>)request progress];
    assert(self.displayedProgress >= 0 && self.displayedProgress <= 1);
}
@end
static void CheckProgress(void) {
    for (Class c in @[
             GMUAssetUploadRequest.class, GMULivePhotoSingleUploadRequest.class,
             GMUBackgroundAssetUploadRequest.class, GMULivePhotoUploadRequest.class
         ]) {
        id<ProgressRequest> r = Request(c, primaryAccount.accountID);
        [r asset].mediaType = PHAssetMediaTypeVideo;
        ProgressDelegate *dialog = [ProgressDelegate new];
        [r setDelegate:dialog];
        assert([r progress] == 0.125); // Unintercepted native progress is unchanged.
        NSUInteger before = queued, finished = successes + failures;
        holdJob = YES;
        uploadedBytes = 100;
        totalBytes = 0;
        [r start];
        Await(^BOOL {
            return queued == before + 1;
        });
        assert([r progress] == 0 && dialog.notifications == 0); // Unknown length is not NaN/100%.
        totalBytes = 400;
        Await(^BOOL {
            return dialog.displayedProgress == 0.25;
        });
        assert(successes + failures == finished);
        uploadedBytes = 300;
        Await(^BOOL {
            return dialog.displayedProgress == 0.75;
        });
        // Paused/unchanged byte counts do not simulate progress or spam the delegate.
        NSUInteger events = dialog.notifications;
        [NSRunLoop.currentRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:1.1]];
        assert(dialog.notifications == events && dialog.displayedProgress == 0.75);
        uploadedBytes = 400;
        Await(^BOOL {
            return dialog.displayedProgress == 1;
        });
        assert(successes + failures == finished); // Transfer progress never completes the job.
        holdJob = NO;
        Drain(finished + 1);
        assert([r progress] == 1 && nativePayload == 0);
    }
    // A cancelled native dialog must not receive further Go progress callbacks.
    id<ProgressRequest> r = Request(GMUAssetUploadRequest.class, primaryAccount.accountID);
    ProgressDelegate *dialog = [ProgressDelegate new];
    [r setDelegate:dialog];
    holdJob = YES;
    uploadedBytes = 100;
    totalBytes = 400;
    [r start];
    Await(^BOOL {
        return dialog.displayedProgress == 0.25;
    });
    [r cancel];
    NSUInteger events = dialog.notifications;
    uploadedBytes = 300;
    [NSRunLoop.currentRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:1.1]];
    assert(dialog.notifications == events && [r progress] == 0.125);
    holdJob = NO;
    NSLog(@"PASS native video/Live Photo progress 25/75/100%%, unknown totals, unchanged progress, "
          @"cancellation and separate native completion");
}
static void CheckBackground(void) {
    for (NSString *outcome in @[ @"match", @"missing", @"fingerprint-error", @"go-error" ]) {
        remoteMatch = ![outcome isEqual:@"missing"];
        backgroundFingerprintError = [outcome isEqual:@"fingerprint-error"];
        failJob = [outcome isEqual:@"go-error"];
        BOOL success = [outcome isEqual:@"match"];
        NSUInteger before = queued, finished = successes + failures, passed = successes,
                   payload = nativePayload, released = backgroundQueueCompletions;
        NSDictionary *prior = GSBackupRequestsSnapshot();
        GMUBackgroundAssetUploadRequest *request =
            Request(GMUBackgroundAssetUploadRequest.class, primaryAccount.accountID);
        request.asset.mediaType = PHAssetMediaTypeVideo;
        [request start];
        Drain(finished + 1);
        assert(queued == before + 1 && successes == passed + (success ? 1 : 0) &&
               nativePayload == payload);
        assert(backgroundQueueCompletions ==
               released + 1); // Failures must release the native queue too.
        NSDictionary *after = GSBackupRequestsSnapshot();
        assert([after[@"nativeReconciled"] unsignedIntegerValue] ==
               [prior[@"nativeReconciled"] unsignedIntegerValue] + (success ? 1 : 0));
        assert([after[@"reconcileFailed"] unsignedIntegerValue] ==
               [prior[@"reconcileFailed"] unsignedIntegerValue] + (!success && !failJob ? 1 : 0));
        assert([after[@"nativePayloadBlocked"] unsignedIntegerValue] ==
               [prior[@"nativePayloadBlocked"] unsignedIntegerValue] +
                   ([outcome isEqual:@"missing"] ? 1 : 0));
        // A stale reconciliation ID would keep blocking even after routing is disabled.
        GSSetNativeRouting(NO, nil);
        [[GMUUploadRequest new] startFetcher];
        [Request(GMUBackgroundAssetUploadRequest.class, primaryAccount.accountID)
            beginUploadMediaRequestWithFingerprint:@"plain"];
        assert(nativePayload == payload + 2);
        GSSetNativeRouting(YES, @"test@example.com");
    }
    remoteMatch = YES;
    backgroundFingerprintError = NO;
    failJob = NO;
    NSLog(@"PASS background existence-match cleanup, fingerprint error cleanup, Go failure queue "
          @"release, native payload blocking and routing disabled passthrough");
}
static void CheckOverlappingReconciliation(void) {
    for (NSNumber *cancelFirst in @[ @NO, @YES ]) {
        NSUInteger before = queued, starts = nativeStarts, payload = nativePayload;
        GMUAssetUploadRequest *first =
            Request(GMUAssetUploadRequest.class, primaryAccount.accountID);
        GMUAssetUploadRequest *second =
            Request(GMUAssetUploadRequest.class, primaryAccount.accountID);
        GMUAssetUploadRequest *aborted =
            Request(GMUAssetUploadRequest.class, primaryAccount.accountID);
        second.asset = first.asset;
        aborted.asset = first.asset;
        holdJob = YES;
        holdNativeCompletion = YES;
        // All requests start before either Go job enters native reconciliation.
        [first start];
        [second start];
        [aborted start];
        [aborted cancel];
        Await(^BOOL {
            return queued == before + 2;
        });
        holdJob = NO;
        Await(^BOOL {
            return nativeStarts == starts + 2;
        });
        GSSetNativeRouting(NO, nil);
        // A request that never registered must not remove another request's guard.
        [aborted cancel];
        [[GMUUploadRequest new] startFetcher];
        assert(nativePayload == payload);
        if (cancelFirst.boolValue)
            [first cancel];
        else
            [first didCompleteWithSuccess:YES resultantMediaItem:nil GS_ERROR_LABEL:GS_NO_ERROR];
        [[GMUUploadRequest new] startFetcher];
        assert(nativePayload == payload);
        // Repeated cancellation and a late callback must not decrement twice.
        [first cancel];
        [first didCompleteWithSuccess:YES resultantMediaItem:nil GS_ERROR_LABEL:GS_NO_ERROR];
        [[GMUUploadRequest new] startFetcher];
        assert(nativePayload == payload);
        [second didCompleteWithSuccess:YES resultantMediaItem:nil GS_ERROR_LABEL:GS_NO_ERROR];
        [[GMUUploadRequest new] startFetcher];
        assert(nativePayload == payload + 1);
        holdNativeCompletion = NO;
        GSSetNativeRouting(YES, @"test@example.com");
    }
    NSLog(@"PASS overlapping same-asset reconciliation, completion/cancellation ownership, late "
          @"callbacks and final guard cleanup");
}
int main(void) {
    @autoreleasepool {
        method_setImplementation(class_getClassMethod(NSBundle.class, @selector(mainBundle)),
                                 (IMP)Bundle);
        primaryAccount = GSFixtureMakeAccount(@"fixture-user-A", @"test@example.com");
        otherAccount = GSFixtureMakeAccount(@"fixture-user-B", @"other@example.com");
        GSFixtureSelectAccount(primaryAccount);
        assert([GSNativeAccountSummary()[@"identifier"] isEqual:@"fixture-user-A"]);
        assert(GSNativeAccountMatches(primaryAccount.accountID));
        assert(!GSNativeAccountMatches(@"fixture-user-A")); // A native ID is never the SSO string.
        assert(GSNativeIdentityMatches(@"fixture-user-A"));
        assert(!GSNativeIdentityMatches(@"fixture-user-B") && !GSNativeIdentityMatches(nil) &&
               !GSNativeIdentityMatches(@""));
        assert(!GSNativeIdentityMatches((NSString *)primaryAccount.accountID));

#ifndef GS_TEST_LEGACY
        Class sc =
            objc_allocateClassPair(NSObject.class,
                                   "_TtC84googlemac_iPhone_Shared_Photos_Upload_Request_Scotty_"
                                   "ScottyUploadServiceImpl_ImplLib23ScottyUploadServiceImpl",
                                   0);
        SEL upload =
            NSSelectorFromString(@"uploadWithAsset:shouldAllowCellular:useBackgroundSession:start:"
                                 @"progress:onDataReleased:completionHandler:");
        SEL stateless = NSSelectorFromString(
            @"statelessUploadWithAsset:shouldAllowCellular:progress:completionHandler:");
        class_addMethod(sc, upload, (IMP)Scotty,
                        "v64@0:8@\"GMUUploadAsset\"16B24B28@?<v@?B>32@?<v@?d>40@?<v@?>48@?<v@?@"
                        "\"NSData\"@\"NSError\">56");
        class_addMethod(
            sc, stateless, (IMP)Stateless,
            "v44@0:8@\"GMUUploadAsset\"16B24@?<v@?d>28@?<v@?@\"NSData\"@\"NSError\">36");
        objc_registerClassPair(sc);
#endif

        GSInstallNativeRouting();
        assert(GSBackupRequestsAvailable() && GSNativeRoutingAvailable());
        GSSetNativeRouting(NO, nil);
        id plain = Request(GMUAssetUploadRequest.class,
                           [[GIPGaiaAccountID alloc] initWithGaiaID:@"fixture-user-A"]);
        [plain start];
        assert(nativeStarts == 1 && queued == 0);
        GSSetNativeRouting(YES, @"test@example.com");
        [[PHSBackupActionBehaviorImpl new] backupLocalAssets:@[ [PHAsset new] ]];
        id manual = lastManualRequest;
        [manual start];
        assert([manual didStart] && ![manual shouldTimeout]);
        assert(nativeStarts == 1);
        Drain(2);
        assert(queued == 1 && nativeStarts == 2 && nativePayload == 0);
        // The automatic scheduler uses this same asset request, with no UI action.
        id automatic = Request(GMUAssetUploadRequest.class,
                               [[GIPGaiaAccountID alloc] initWithGaiaID:@"fixture-user-A"]);
        [automatic start];
        Drain(3);
        assert(queued == 2 && nativePayload == 0);
        id wrong = Request(GMUAssetUploadRequest.class, otherAccount.accountID);
        [wrong start];
        Drain(4);
        assert(queued == 2 && failures == 1);
        // The failed check is recorded without account data.
        NSDictionary *why = GSBackupRequestsSnapshot()[@"lastMismatch"];
        assert([why[@"routingAccountMatches"] boolValue] &&
               ![why[@"backupAccountMatches"] boolValue]);
        assert([GSBackupRequestsSnapshot()[@"mismatchBackupAccount"] unsignedIntegerValue] == 1);
        assert(![why.description containsString:@"example.com"]);
        // Google's sign-in email differs from the routing account only in letter case:
        // the same account, so it routes.
        GSFixtureSelectAccount(GSFixtureMakeAccount(@"fixture-user-A", @"Test@Example.COM"));
        id cased = Request(GMUAssetUploadRequest.class,
                           [[GIPGaiaAccountID alloc] initWithGaiaID:@"fixture-user-A"]);
        [cased start];
        Drain(5);
        assert(queued == 3 && failures == 1);
        GSFixtureSelectAccount(primaryAccount);
        remoteMatch = NO;
        id missing = Request(GMUAssetUploadRequest.class,
                             [[GIPGaiaAccountID alloc] initWithGaiaID:@"fixture-user-A"]);
        [missing start];
        Drain(6);
        assert(queued == 4 && nativePayload == 0 && failures == 2);
        id live = Request(GMULivePhotoSingleUploadRequest.class,
                          [[GIPGaiaAccountID alloc] initWithGaiaID:@"fixture-user-A"]);
        [live start];
        Drain(7);
        assert(queued == 5 && successes == 5);
        id cancel = Request(GMUAssetUploadRequest.class,
                            [[GIPGaiaAccountID alloc] initWithGaiaID:@"fixture-user-A"]);
        [cancel start];
        [cancel cancel];
        [NSRunLoop.currentRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.1]];
        assert(queued == 5);
#ifndef GS_TEST_LEGACY
        __block NSUInteger released = 0, denied = 0;
        ((void (*)(id, SEL, id, BOOL, BOOL, id, id, id, id))objc_msgSend)(
            [sc new], upload, nil, NO, YES, nil, nil,
            ^{
                released++;
            },
            ^(id data, id error) {
                assert(!data && error);
                denied++;
            });
        ((void (*)(id, SEL, id, BOOL, id, id))objc_msgSend)([sc new], stateless, nil, NO, nil,
                                                            ^(id data, id error) {
                                                                assert(!data && error);
                                                                denied++;
                                                            });
        assert(released == 1 && denied == 2 && nativePayload == 0);
        NSDictionary *d = GSBackupRequestsSnapshot();
        assert([d[@"nativeReconciled"] integerValue] == 4 &&
               [d[@"nativePayloadBlocked"] integerValue] == 3);
#else
        NSDictionary *d = GSBackupRequestsSnapshot();
        assert([d[@"nativeReconciled"] integerValue] == 4 &&
               [d[@"nativePayloadBlocked"] integerValue] == 1);
#endif
        remoteMatch = YES;
        [[PHSActionsGridModel new] backupLocalAssets:@[ [PHAsset new] ]];
        Drain(8);
        assert(queued == 6 && successes == 6 && nativePayload == 0);
        // The native scheduler must wait for each configured condition, then hand off
        // without opening settings, spending retries, or starting native payloads.
        atomic_bool *conditions[] = {&online, &wifi, &charging, &paused};
        for (NSUInteger i = 0; i < 4; i++) {
            NSUInteger before = queued, reads = conditionReads, finished = successes + failures;
            atomic_store(conditions[i], i == 3 ? YES : NO);
            id waiting = Request(GMUAssetUploadRequest.class,
                                 [[GIPGaiaAccountID alloc] initWithGaiaID:@"fixture-user-A"]);
            [waiting start];
            Await(^BOOL {
                return conditionReads > reads;
            });
            assert(queued == before);
            atomic_store(conditions[i], i == 3 ? NO : YES);
            Drain(finished + 1);
            assert(queued == before + 1 && nativePayload == 0);
        }
        // No native success until Go reports a committed item. Daemon jobs survive
        // the native scheduler cancelling its request as the app backgrounds.
        holdJob = YES;
        NSUInteger before = queued, finished = successes + failures, starts = nativeStarts;
        id background = Request(GMUAssetUploadRequest.class,
                                [[GIPGaiaAccountID alloc] initWithGaiaID:@"fixture-user-A"]);
        [background start];
        Await(^BOOL {
            return queued == before + 1;
        });
        assert(successes + failures == finished && nativeStarts == starts);
        foreground = NO;
        [background cancel];
        [NSRunLoop.currentRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.1]];
        assert(cancelRequests == 0);
        foreground = YES;
        id cancelled = Request(GMUAssetUploadRequest.class,
                               [[GIPGaiaAccountID alloc] initWithGaiaID:@"fixture-user-A"]);
        [cancelled start];
        Await(^BOOL {
            return queued == before + 2;
        });
        [cancelled cancel];
        Await(^BOOL {
            return cancelRequests == 1;
        });
        holdJob = NO;
        failJob = YES;
        id failed = Request(GMUAssetUploadRequest.class,
                            [[GIPGaiaAccountID alloc] initWithGaiaID:@"fixture-user-A"]);
        [failed start];
        Drain(finished + 1);
        assert(nativeStarts == starts && nativePayload == 0);
        failJob = NO;
        before = queued;
        finished = successes + failures;
        switchDuringExport = YES;
        id switched = Request(GMUAssetUploadRequest.class,
                              [[GIPGaiaAccountID alloc] initWithGaiaID:@"fixture-user-A"]);
        [switched start];
        Drain(finished + 1);
        assert(queued == before && nativeStarts == starts);
        switchDuringExport = NO;
        GSFixtureSelectAccount(primaryAccount);
        // A raw SSO string with the right value is still not native credentials.
        before = queued;
        finished = successes + failures;
        id stringCredential = Request(GMUAssetUploadRequest.class, @"fixture-user-A");
        [stringCredential start];
        Drain(finished + 1);
        assert(queued == before && nativeStarts == starts);
        // Signing out while preserving the account object also blocks transfer.
        ((GSFixtureIdentity *)primaryAccount->_ssoIdentity).hasValidAuth = NO;
        finished = successes + failures;
        assert(!GSNativeIdentityMatches(@"fixture-user-A"));
        id invalidAuth = Request(GMUAssetUploadRequest.class, primaryAccount.accountID);
        [invalidAuth start];
        Drain(finished + 1);
        assert(queued == before && nativeStarts == starts);
        ((GSFixtureIdentity *)primaryAccount->_ssoIdentity).hasValidAuth = YES;
        assert(GSNativeIdentityMatches(@"fixture-user-A"));
        // Locked Folder media stays private: it fails distinctly without being
        // exported, queued to Go, or sent through the native payload path.
        NSUInteger payload = nativePayload;
        before = queued;
        finished = successes + failures;
        id lockedClass = Request(PHSLockedPhotoMediaUploadRequest.class,
                                 [[GIPGaiaAccountID alloc] initWithGaiaID:@"fixture-user-A"]);
        [lockedClass start];
        Drain(finished + 1);
        id lockedDelegate = Request(GMUAssetUploadRequest.class,
                                    [[GIPGaiaAccountID alloc] initWithGaiaID:@"fixture-user-A"]);
        [(GMUUploadRequest *)lockedDelegate setDelegate:[PHSLockedPhotoBackupControllerImpl new]];
        [lockedDelegate start];
        Drain(finished + 2);
        assert(queued == before && nativeStarts == starts && nativePayload == payload);
        assert([GSBackupRequestsSnapshot()[@"lockedFolderSkipped"] integerValue] == 2);
        // A finished upload is reused for the same asset revision, so a rescan of an
        // item Google Photos does not recognise (ProRAW) neither exports nor uploads it.
        NSURL *memory = FreshUploadMemory();
        PHAsset *proRAW = [PHAsset new];
        proRAW.localIdentifier = NSUUID.UUID.UUIDString;
        proRAW.modificationDate = [NSDate dateWithTimeIntervalSince1970:1000];
        atomic_store(&writeExport, YES);
        fixtureFingerprint = [GMUFingerprint new];
        fixtureFingerprint.sha1HexDigest = @"986923BD9259CE04552DE3ED555657157B86255A";
        NSUInteger exported = exports;
        before = queued;
        finished = successes + failures;
        for (NSUInteger pass = 0; pass < 3; pass++) {
            if (pass == 1) // Google Photos checks other bytes: diagnose, do not re-upload.
                fixtureFingerprint.sha1HexDigest = @"0000000000000000000000000000000000000000";
            if (pass == 2) { // An edit is a new revision and is exported again.
                proRAW.modificationDate = [NSDate dateWithTimeIntervalSince1970:2000];
                fixtureFingerprint = nil;
            }
            id rescan = Request(GMUAssetUploadRequest.class,
                                [[GIPGaiaAccountID alloc] initWithGaiaID:@"fixture-user-A"]);
            [rescan setAsset:proRAW];
            [rescan start];
            Drain(finished + pass + 1);
            NSUInteger uploads = pass == 2 ? 2 : 1;
            assert(exports == exported + uploads && queued == before + uploads);
        }
        // A ProRAW export whose rendered image failed uploads the DNG but is not final:
        // the next rescan adds only the rendered image instead of reusing the DNG.
        atomic_store(&fixtureRAWOnly, YES);
        atomic_store(&writeExport, YES);
        PHAsset *unrendered = [PHAsset new];
        unrendered.localIdentifier = NSUUID.UUID.UUIDString;
        unrendered.modificationDate = [NSDate dateWithTimeIntervalSince1970:4000];
        exported = exports;
        before = queued;
        finished = successes + failures;
        for (NSUInteger pass = 0; pass < 2; pass++) {
            atomic_store(&exportRendered, pass == 1);
            id retry = Request(GMUAssetUploadRequest.class,
                               [[GIPGaiaAccountID alloc] initWithGaiaID:@"fixture-user-A"]);
            [retry setAsset:unrendered];
            [retry start];
            Drain(finished + pass + 1);
            assert(exports == exported + pass + 1 && queued == before + pass + 1);
            assert([lastImported isEqual:pass ? @[ @"rendered.heic" ] : @[ @"original.heic" ]]);
        }
        // An upload made before the rendered image existed keeps its DNG and adds only
        // the rendered image Google Photos fingerprints; the next rescan reuses both.
        atomic_store(&fixtureRAWOnly, YES);
        atomic_store(&exportRendered, YES);
        PHAsset *legacy = [PHAsset new];
        legacy.localIdentifier = NSUUID.UUID.UUIDString;
        legacy.modificationDate = [NSDate dateWithTimeIntervalSince1970:3000];
        NSString *legacyKey = [NSString stringWithFormat:@"%@\n%@\n%@", GSNativeRoutingAccount(),
                                                         @"original", legacy.localIdentifier];
        GSBackupRequestsSetUploadedAsset(
            legacyKey, @{
                @"r" : @3000,
                @"j" : @"job",
                @"s" : @[ @"986923bd9259ce04552de3ed555657157b86255a" ]
            });
        exported = exports;
        before = queued;
        finished = successes + failures;
        for (NSUInteger pass = 0; pass < 2; pass++) {
            id upgrade = Request(GMUAssetUploadRequest.class,
                                 [[GIPGaiaAccountID alloc] initWithGaiaID:@"fixture-user-A"]);
            [upgrade setAsset:legacy];
            [upgrade start];
            Drain(finished + pass + 1);
            assert(exports == exported + 1 && queued == before + 1);
            assert([lastImported isEqual:@[ @"rendered.heic" ]]);
        }
        atomic_store(&fixtureRAWOnly, NO);
        atomic_store(&exportRendered, NO);
        atomic_store(&writeExport, NO);
        NSDictionary *fingerprints = GSBackupRequestsSnapshot();
        assert([fingerprints[@"renderedAddedToRAW"] integerValue] == 2);
        assert([fingerprints[@"reusedUpload"] integerValue] == 2);
        assert([fingerprints[@"fingerprintMatchesUpload"] integerValue] == 1);
        assert([fingerprints[@"fingerprintDiffersFromUpload"] integerValue] == 1);
        WaitForCount(@"fingerprintRenderedUnavailable", 1);
        // Fingerprinted by its rendered image (an edited or imported photo): the next
        // rescan exports once more and sends only the rendered bytes; afterwards the
        // upload is reused, and a persistent mismatch is not retried again.
        atomic_store(&renderedFixture, YES);
        atomic_store(&writeExport, YES);
        PHAsset *edited = [PHAsset new];
        edited.localIdentifier = NSUUID.UUID.UUIDString;
        edited.modificationDate = [NSDate dateWithTimeIntervalSince1970:5000];
        fixtureFingerprint = [GMUFingerprint new];
        fixtureFingerprint.sha1HexDigest = @"fc6d9350c6f3ecaeb748f046e85bfedb1d71c793";
        NSString *editedKey = [NSString stringWithFormat:@"%@\n%@\n%@", GSNativeRoutingAccount(),
                                                         @"original", edited.localIdentifier];
        exported = exports;
        before = queued;
        finished = successes + failures;
        for (NSUInteger pass = 0; pass < 3; pass++) {
            atomic_store(&exportRendered, pass == 1); // The exporter now sends the rendering.
            id rescan = Request(GMUAssetUploadRequest.class,
                                [[GIPGaiaAccountID alloc] initWithGaiaID:@"fixture-user-A"]);
            [rescan setAsset:edited];
            [rescan start];
            Drain(finished + pass + 1);
            if (pass == 0)
                WaitForCount(@"renderedRetryScheduled", 1);
            NSUInteger uploads = pass == 0 ? 1 : 2;
            assert(exports == exported + uploads && queued == before + uploads);
            if (pass)
                assert([lastImported isEqual:@[ @"rendered.heic" ]]);
        }
        assert([GSBackupRequestsSnapshot()[@"renderedReexported"] integerValue] == 1);
        assert([GSBackupRequestsSnapshot()[@"fingerprintMatchesUpload"] integerValue] == 3);
        // Forget the rendered upload: the mismatch returns but the one retry is used.
        NSMutableDictionary *entry = [GSBackupRequestsUploadedAsset(editedKey) mutableCopy];
        assert([entry[@"x"] integerValue] == 1 && ![entry[@"stale"] boolValue]);
        entry[@"s"] = @[ @"986923bd9259ce04552de3ed555657157b86255a" ];
        GSBackupRequestsSetUploadedAsset(editedKey, entry);
        for (NSUInteger pass = 0; pass < 2; pass++) {
            id rescan = Request(GMUAssetUploadRequest.class,
                                [[GIPGaiaAccountID alloc] initWithGaiaID:@"fixture-user-A"]);
            [rescan setAsset:edited];
            [rescan start];
            Drain(finished + 4 + pass);
            if (pass == 0)
                WaitForCount(@"renderedRetryExhausted", 1);
            assert(exports == exported + 2 && queued == before + 2);
        }
        atomic_store(&renderedFixture, NO);
        atomic_store(&exportRendered, NO);
        atomic_store(&writeExport, NO);
        fixtureFingerprint = nil;
        // The memory survives a restart: it is written to its file.
        [NSRunLoop.currentRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:2.5]];
        NSDictionary *saved = GSBackupRequestsUploadedAsset(editedKey);
        GSBackupRequestsUseUploadedAssetsFile(memory); // Reload from the file.
        assert(saved && [GSBackupRequestsUploadedAsset(editedKey) isEqual:saved]);
        [NSFileManager.defaultManager removeItemAtURL:memory error:nil];
        CheckProgress();
        CheckBackground();
        CheckOverlappingReconciliation();
        NSLog(@"PASS native manual UI through Go and native completion, automatic request handoff, "
              @"background video and live-upload proxying, original resources, account binding, "
              @"duplicate start, Locked Folder privacy, rescan reuse, fingerprint diagnostics, "
              @"cancellation and native fallback blocking");
        return 0;
    }
}
