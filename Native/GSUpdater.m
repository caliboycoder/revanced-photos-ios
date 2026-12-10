#import "GSUpdater.h"
#import "../Shared/GSLocalization.h"
#import <CommonCrypto/CommonDigest.h>
#include <dlfcn.h>
#include <mach-o/fat.h>
#include <mach-o/loader.h>
#include <unistd.h>
// Build metadata comes from Jailed/Makefile: -DGS_COMMIT=<sha> -DGS_COMMIT_TIME=<unix>
// and, for test builds, -DGS_UPDATER_TAG=<tag> to read that pre-release instead.
#define GS_STRINGIFY_(x) #x
#define GS_STRINGIFY(x) GS_STRINGIFY_(x)
#ifndef GS_COMMIT_TIME
#define GS_COMMIT_TIME 0
#endif
static NSString *const GSRepository = @"caliboycoder/revanced-photos-ios";
static NSString *const GSLastResultKey = @"dev.revancedphotos.updater.lastResult";
static NSString *const GSLastCheckKey = @"dev.revancedphotos.updater.lastCheck";
static const long long GSMaxMetaBytes = 64 * 1024;
static const long long GSMaxDylibBytes = 300LL * 1024 * 1024;
static BOOL GSInstalled;
static NSString *GSCommit(void) {
#ifdef GS_COMMIT
    return @GS_STRINGIFY(GS_COMMIT);
#else
    return @"";
#endif
}
static NSString *GSPinnedTag(void) {
#ifdef GS_UPDATER_TAG
    return @GS_STRINGIFY(GS_UPDATER_TAG);
#else
    return nil;
#endif
}
static NSError *GSUpdateError(NSString *message) {
    return [NSError errorWithDomain:@"GoToHPUpdater"
                               code:1
                           userInfo:@{NSLocalizedDescriptionKey : message}];
}
static NSString *GSShortCommit(NSString *commit) {
    return commit.length > 7 ? [commit substringToIndex:7] : commit;
}
static NSString *GSDayText(long long seconds) {
    NSDateFormatter *formatter = [NSDateFormatter new];
    formatter.dateStyle = NSDateFormatterMediumStyle;
    formatter.timeStyle = NSDateFormatterShortStyle;
    return [formatter stringFromDate:[NSDate dateWithTimeIntervalSince1970:seconds]];
}
NSString *GSUpdaterCurrentVersion(void) {
    if (GS_COMMIT_TIME <= 0 || !GSCommit().length)
        return GSL(@"Local build");
    NSString *version = [NSString
        stringWithFormat:@"%@ · %@", GSShortCommit(GSCommit()), GSDayText(GS_COMMIT_TIME)];
    if (GSPinnedTag().length)
        version = [version stringByAppendingFormat:@" · %@", GSPinnedTag()];
    return version;
}
NSURL *GSUpdaterReleasePage(void) {
    NSString *tag = GSPinnedTag();
    NSString *path =
        tag.length ? [@"releases/tag/" stringByAppendingString:tag] : @"releases/latest";
    return [NSURL
        URLWithString:[NSString stringWithFormat:@"https://github.com/%@/%@", GSRepository, path]];
}
static BOOL GSAllowedURL(NSURL *url) {
    NSString *host = url.host.lowercaseString;
    return [url.scheme.lowercaseString isEqual:@"https"] && host.length &&
           ([host isEqual:@"github.com"] || [host hasSuffix:@".githubusercontent.com"]);
}
static NSString *GSLoadedPath(void) {
    Dl_info info;
    if (!dladdr((const void *)&GSUpdaterCurrentVersion, &info) || !info.dli_fname)
        return nil;
    return [[NSFileManager.defaultManager stringWithFileSystemRepresentation:info.dli_fname
                                                                      length:strlen(info.dli_fname)]
        stringByResolvingSymlinksInPath];
}
NSString *GSUpdaterReplaceablePath(void) {
#ifdef GS_TEST_UPDATER
    if (getenv("GS_TEST_UPDATER_TARGET"))
        return @(getenv("GS_TEST_UPDATER_TARGET"));
#endif
    NSString *path = GSLoadedPath();
    if (![path.pathExtension isEqual:@"dylib"])
        return nil;
    // Inside an app bundle (injected into an IPA) the file is sealed by the app's
    // signature and cannot be changed; only loose tweaks (LiveContainer) can.
    for (NSString *part in path.pathComponents)
        if ([part.pathExtension isEqual:@"app"] || [part.pathExtension isEqual:@"framework"])
            return nil;
    NSString *folder = path.stringByDeletingLastPathComponent;
    if (access(folder.fileSystemRepresentation, W_OK) != 0 ||
        access(path.fileSystemRepresentation, W_OK) != 0)
        return nil;
    return path;
}
BOOL GSUpdaterInstalledPendingRestart(void) {
    return GSInstalled;
}
#pragma mark - Network
// One HTTPS request that refuses redirects outside GitHub and caps the size.
@interface GSUpdaterTask : NSObject <NSURLSessionDataDelegate, NSURLSessionDownloadDelegate>
@property (nonatomic) long long limit;
@property (nonatomic, strong) NSMutableData *data;
@property (nonatomic, strong) NSURL *file;
@property (nonatomic, strong) NSError *failure;
@property (nonatomic, copy) void (^progress)(double);
@property (nonatomic, copy) void (^finish)(GSUpdaterTask *task, NSError *error);
@end
@implementation GSUpdaterTask
- (void)URLSession:(NSURLSession *)session
                          task:(NSURLSessionTask *)task
    willPerformHTTPRedirection:(NSHTTPURLResponse *)response
                    newRequest:(NSURLRequest *)request
             completionHandler:(void (^)(NSURLRequest *))completionHandler {
    if (GSAllowedURL(request.URL)) {
        completionHandler(request);
        return;
    }
    self.failure = GSUpdateError(GSL(@"The update server redirected to an unexpected address."));
    completionHandler(nil);
    [task cancel];
}
- (void)URLSession:(NSURLSession *)session
              dataTask:(NSURLSessionDataTask *)dataTask
    didReceiveResponse:(NSURLResponse *)response
     completionHandler:(void (^)(NSURLSessionResponseDisposition))completionHandler {
    completionHandler(response.expectedContentLength > self.limit ? NSURLSessionResponseCancel
                                                                  : NSURLSessionResponseAllow);
}
- (void)URLSession:(NSURLSession *)session
          dataTask:(NSURLSessionDataTask *)dataTask
    didReceiveData:(NSData *)data {
    if ((long long)(self.data.length + data.length) > self.limit) {
        self.failure = GSUpdateError(GSL(@"The update is larger than expected."));
        [dataTask cancel];
        return;
    }
    [self.data appendData:data];
}
- (void)URLSession:(NSURLSession *)session
                 downloadTask:(NSURLSessionDownloadTask *)downloadTask
                 didWriteData:(int64_t)bytesWritten
            totalBytesWritten:(int64_t)totalBytesWritten
    totalBytesExpectedToWrite:(int64_t)totalBytesExpectedToWrite {
    if (totalBytesWritten > self.limit) {
        self.failure = GSUpdateError(GSL(@"The update is larger than expected."));
        [downloadTask cancel];
        return;
    }
    if (self.progress && self.limit > 0) {
        double fraction = (double)totalBytesWritten / (double)self.limit;
        void (^progress)(double) = self.progress;
        dispatch_async(dispatch_get_main_queue(), ^{
            progress(MIN(fraction, 1));
        });
    }
}
- (void)URLSession:(NSURLSession *)session
                 downloadTask:(NSURLSessionDownloadTask *)downloadTask
    didFinishDownloadingToURL:(NSURL *)location {
    // The system deletes the file when this returns; keep a copy.
    NSHTTPURLResponse *response = (NSHTTPURLResponse *)downloadTask.response;
    if (![response isKindOfClass:NSHTTPURLResponse.class] || response.statusCode != 200)
        return;
    NSURL *copy =
        [NSURL fileURLWithPath:[NSTemporaryDirectory()
                                   stringByAppendingPathComponent:NSUUID.UUID.UUIDString]];
    if ([NSFileManager.defaultManager moveItemAtURL:location toURL:copy error:nil])
        self.file = copy;
}
- (void)URLSession:(NSURLSession *)session
                    task:(NSURLSessionTask *)task
    didCompleteWithError:(NSError *)error {
    NSHTTPURLResponse *response = (NSHTTPURLResponse *)task.response;
    NSError *result = self.failure;
    if (!result && error)
        result = GSUpdateError(error.localizedDescription ?: GSL(@"Could not reach GitHub."));
    if (!result && (![response isKindOfClass:NSHTTPURLResponse.class] ||
                    !GSAllowedURL(response.URL) || response.statusCode != 200))
        result =
            GSUpdateError(response.statusCode == 404
                              ? GSL(@"No release with update information was found.")
                              : [NSString stringWithFormat:GSL(@"GitHub answered with status %ld."),
                                                           (long)response.statusCode]);
    if (!result && [task isKindOfClass:NSURLSessionDownloadTask.class] && !self.file)
        result = GSUpdateError(GSL(@"The download could not be saved."));
    [session finishTasksAndInvalidate];
    void (^finish)(GSUpdaterTask *, NSError *) = self.finish;
    self.finish = nil;
    if (finish)
        finish(self, result);
}
@end
static NSURLSession *GSUpdaterSession(GSUpdaterTask *task) {
    NSURLSessionConfiguration *configuration =
        NSURLSessionConfiguration.ephemeralSessionConfiguration;
    configuration.requestCachePolicy = NSURLRequestReloadIgnoringLocalCacheData;
    configuration.timeoutIntervalForRequest = 30;
    configuration.timeoutIntervalForResource = 15 * 60;
    NSOperationQueue *queue = [NSOperationQueue new];
    queue.maxConcurrentOperationCount = 1;
    return [NSURLSession sessionWithConfiguration:configuration delegate:task delegateQueue:queue];
}
#pragma mark - Check
static NSURL *GSLatestMetaURL(void) {
    return [NSURL URLWithString:[NSString stringWithFormat:@"https://github.com/%@/releases/latest/"
                                                           @"download/release-meta.json",
                                                           GSRepository]];
}
static NSURL *GSMetaURL(void) {
    NSString *tag = GSPinnedTag();
    NSString *path =
        tag.length ? [NSString stringWithFormat:@"releases/download/%@/release-meta.json", tag]
                   : @"releases/latest/download/release-meta.json";
    return [NSURL
        URLWithString:[NSString stringWithFormat:@"https://github.com/%@/%@", GSRepository, path]];
}
static BOOL GSSafeName(NSString *value) {
    if (!value.length || value.length > 128)
        return NO;
    NSCharacterSet *allowed = [NSCharacterSet
        characterSetWithCharactersInString:@"abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ"
                                           @"0123456789._-"];
    return [value rangeOfCharacterFromSet:allowed.invertedSet].location == NSNotFound &&
           ![value hasPrefix:@"."];
}
static BOOL GSHexDigest(NSString *value) {
    NSCharacterSet *hex = [NSCharacterSet characterSetWithCharactersInString:@"0123456789abcdef"];
    return value.length == 64 &&
           [value rangeOfCharacterFromSet:hex.invertedSet].location == NSNotFound;
}
// Validates release-meta.json and returns the fields the updater uses, or nil.
static NSDictionary *GSParseMeta(NSData *data) {
    NSDictionary *meta = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    if (![meta isKindOfClass:NSDictionary.class])
        return nil;
    NSDictionary *assets = meta[@"assets"];
    NSDictionary *dylib = [assets isKindOfClass:NSDictionary.class] ? assets[@"dylib"] : nil;
    NSNumber *time = meta[@"commitTime"], *size = nil;
    NSString *tag = meta[@"releaseTag"], *commit = meta[@"commit"], *name = nil, *digest = nil;
    if ([dylib isKindOfClass:NSDictionary.class]) {
        size = dylib[@"sizeBytes"];
        name = dylib[@"fileName"];
        digest = dylib[@"sha256"];
    }
    if (![time isKindOfClass:NSNumber.class] || ![size isKindOfClass:NSNumber.class] ||
        ![tag isKindOfClass:NSString.class] || ![commit isKindOfClass:NSString.class] ||
        ![name isKindOfClass:NSString.class] || ![digest isKindOfClass:NSString.class])
        return nil;
    digest = digest.lowercaseString;
    if (!GSSafeName(tag) || !GSSafeName(name) || ![name.pathExtension isEqual:@"dylib"] ||
        !GSHexDigest(digest) || size.longLongValue <= 0 || size.longLongValue > GSMaxDylibBytes ||
        time.longLongValue <= 0 || !GSSafeName(commit))
        return nil;
    NSString *version = [meta[@"version"] isKindOfClass:NSString.class] ? meta[@"version"] : @"";
    return @{
        @"available" : @(time.longLongValue > GS_COMMIT_TIME),
        @"commit" : commit,
        @"commitTime" : time,
        @"releaseTag" : tag,
        @"sizeBytes" : size,
        @"sha256" : digest,
        @"fileName" : name,
        @"version" : version,
        @"checked" : @(NSDate.date.timeIntervalSince1970)
    };
}
// Fetches and validates one release-meta.json. Completion runs on a background queue.
static void GSFetchMeta(NSURL *url, void (^completion)(NSDictionary *, NSError *)) {
    GSUpdaterTask *task = [GSUpdaterTask new];
    task.limit = GSMaxMetaBytes;
    task.data = [NSMutableData data];
    task.finish = ^(GSUpdaterTask *finished, NSError *error) {
        NSDictionary *release = error ? nil : GSParseMeta(finished.data);
        if (!error && !release)
            error = GSUpdateError(GSL(@"The release information is invalid."));
        completion(release, error);
    };
    NSURLSession *session = GSUpdaterSession(task);
    [[session dataTaskWithURL:url] resume];
}
void GSUpdaterCheck(void (^completion)(NSDictionary *, NSError *)) {
    void (^finish)(NSDictionary *, NSError *) = ^(NSDictionary *release, NSError *error) {
        if (release) {
            [NSUserDefaults.standardUserDefaults setObject:release forKey:GSLastResultKey];
            [NSUserDefaults.standardUserDefaults setDouble:NSDate.date.timeIntervalSince1970
                                                    forKey:GSLastCheckKey];
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            completion(release, error);
        });
    };
    if (!GSPinnedTag().length) {
        GSFetchMeta(GSMetaURL(), finish);
        return;
    }
    // A test build reads its own pre-release and also the latest release, and
    // takes the newer one, so it moves on to the main release after a merge.
    GSFetchMeta(GSMetaURL(), ^(NSDictionary *pinned, NSError *pinnedError) {
        GSFetchMeta(GSLatestMetaURL(), ^(NSDictionary *latest, NSError *latestError) {
            if (pinned && latest)
                finish([latest[@"commitTime"] longLongValue] > [pinned[@"commitTime"] longLongValue]
                           ? latest
                           : pinned,
                       nil);
            else
                finish(pinned ?: latest, pinned || latest ? nil : pinnedError);
        });
    });
}
NSDictionary *GSUpdaterLastResult(void) {
    NSDictionary *last = [NSUserDefaults.standardUserDefaults dictionaryForKey:GSLastResultKey];
    if (![last[@"commitTime"] isKindOfClass:NSNumber.class])
        return nil;
    // Recompute against this build: the saved answer may predate an update.
    NSMutableDictionary *result = [last mutableCopy];
    result[@"available"] = @([last[@"commitTime"] longLongValue] > GS_COMMIT_TIME);
    return result;
}
void GSUpdaterCheckIfDue(void (^completion)(void)) {
    static BOOL running;
    NSTimeInterval last = [NSUserDefaults.standardUserDefaults doubleForKey:GSLastCheckKey];
    NSTimeInterval now = NSDate.date.timeIntervalSince1970;
    if (running || (last > 0 && now - last < 12 * 3600 && now >= last))
        return;
    running = YES;
    GSUpdaterCheck(^(NSDictionary *release, NSError *error) {
        running = NO;
        if (completion)
            completion();
    });
}
#pragma mark - Install
static NSString *GSSHA256(NSURL *file, long long *size) {
    NSFileHandle *handle = [NSFileHandle fileHandleForReadingFromURL:file error:nil];
    if (!handle)
        return nil;
    CC_SHA256_CTX context;
    CC_SHA256_Init(&context);
    long long total = 0;
    while (YES) {
        @autoreleasepool {
            NSData *chunk = [handle readDataUpToLength:1 << 20 error:nil];
            if (!chunk.length)
                break;
            total += chunk.length;
            CC_SHA256_Update(&context, chunk.bytes, (CC_LONG)chunk.length);
        }
    }
    [handle closeFile];
    unsigned char digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256_Final(digest, &context);
    NSMutableString *hex = [NSMutableString stringWithCapacity:64];
    for (int i = 0; i < CC_SHA256_DIGEST_LENGTH; i++)
        [hex appendFormat:@"%02x", digest[i]];
    if (size)
        *size = total;
    return hex;
}
// A thin arm64 Mach-O dylib or a universal file; anything else is refused.
static BOOL GSLooksLikeDylib(NSURL *file) {
    NSFileHandle *handle = [NSFileHandle fileHandleForReadingFromURL:file error:nil];
    NSData *header = [handle readDataUpToLength:sizeof(struct mach_header_64) error:nil];
    [handle closeFile];
    if (header.length < sizeof(uint32_t))
        return NO;
    uint32_t magic = *(const uint32_t *)header.bytes;
    if (magic == FAT_CIGAM || magic == FAT_MAGIC)
        return YES;
    if (magic != MH_MAGIC_64 || header.length < sizeof(struct mach_header_64))
        return NO;
    const struct mach_header_64 *mach = header.bytes;
    return mach->cputype == CPU_TYPE_ARM64 && mach->filetype == MH_DYLIB;
}
void GSUpdaterInstall(NSDictionary *release, void (^progress)(double),
                      void (^completion)(NSError *)) {
    void (^done)(NSError *) = ^(NSError *error) {
        dispatch_async(dispatch_get_main_queue(), ^{
            completion(error);
        });
    };
    NSString *target = GSUpdaterReplaceablePath();
    if (!target) {
        done(GSUpdateError(GSL(@"This copy cannot update itself. Download the new version from "
                               @"the release page.")));
        return;
    }
    NSString *tag = release[@"releaseTag"], *name = release[@"fileName"],
             *digest = release[@"sha256"];
    long long expected = [release[@"sizeBytes"] longLongValue];
    if (!GSSafeName(tag) || !GSSafeName(name) || !GSHexDigest(digest) || expected <= 0 ||
        expected > GSMaxDylibBytes) {
        done(GSUpdateError(GSL(@"The release information is invalid.")));
        return;
    }
    NSURL *url = [NSURL URLWithString:[NSString stringWithFormat:@"https://github.com/%@/releases/"
                                                                 @"download/%@/%@",
                                                                 GSRepository, tag, name]];
    GSUpdaterTask *task = [GSUpdaterTask new];
    task.limit = expected;
    task.progress = progress;
    task.finish = ^(GSUpdaterTask *finished, NSError *error) {
        NSURL *file = finished.file;
        NSFileManager *files = NSFileManager.defaultManager;
        if (error) {
            if (file)
                [files removeItemAtURL:file error:nil];
            done(error);
            return;
        }
        long long size = 0;
        NSString *actual = GSSHA256(file, &size);
        if (size != expected || ![actual isEqual:digest] || !GSLooksLikeDylib(file)) {
            [files removeItemAtURL:file error:nil];
            done(GSUpdateError(GSL(@"The download did not match the release. Nothing was "
                                   @"changed.")));
            return;
        }
        // Stage next to the target, then rename over it in one step. The name ends in
        // .disabled so LiveContainer never loads a leftover staging file as a tweak.
        NSString *staging = [target.stringByDeletingLastPathComponent
            stringByAppendingPathComponent:@".GunshotJailed-update.disabled"];
        [files removeItemAtPath:staging error:nil];
        NSError *copyError = nil;
        if (![files copyItemAtPath:file.path toPath:staging error:&copyError]) {
            [files removeItemAtURL:file error:nil];
            done(GSUpdateError(copyError.localizedDescription
                                   ?: GSL(@"The download could not be saved.")));
            return;
        }
        [files removeItemAtURL:file error:nil];
        NSString *check = GSSHA256([NSURL fileURLWithPath:staging], &size);
        if (size != expected || ![check isEqual:digest] ||
            rename(staging.fileSystemRepresentation, target.fileSystemRepresentation) != 0) {
            [files removeItemAtPath:staging error:nil];
            done(GSUpdateError(GSL(@"Could not replace the installed tweak. Nothing was "
                                   @"changed.")));
            return;
        }
        GSInstalled = YES;
        done(nil);
    };
    NSURLSession *session = GSUpdaterSession(task);
    [[session downloadTaskWithURL:url] resume];
}
