// Check for updates: release metadata validation, URL allowlist, Mach-O check, hashing.
// With GS_TEST_ONLINE=1 it also checks and installs the pinned release from GitHub into
// GS_TEST_UPDATER_TARGET (a scratch file).
#define GS_TEST_UPDATER 1
#include "../Native/GSUpdater.m"
#include <assert.h>
static NSData *Meta(NSDictionary *changes) {
    NSMutableDictionary *meta = [@{
        @"schema" : @1,
        @"version" : @"0.3.1",
        @"releaseTag" : @"test-updater-1",
        @"commit" : @"0123456789abcdef0123456789abcdef01234567",
        @"commitTime" : @(GS_COMMIT_TIME + 50),
        @"assets" : @{
            @"dylib" : @{
                @"fileName" : @"GunshotJailed.dylib",
                @"sizeBytes" : @1234,
                @"sha256" : @"ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
            }
        }
    } mutableCopy];
    for (NSString *key in changes) {
        if ([key hasPrefix:@"dylib."]) {
            NSMutableDictionary *assets = [meta[@"assets"] mutableCopy];
            NSMutableDictionary *dylib = [assets[@"dylib"] mutableCopy];
            dylib[[key substringFromIndex:6]] = changes[key] == NSNull.null ? nil : changes[key];
            assets[@"dylib"] = dylib;
            meta[@"assets"] = assets;
        } else
            meta[key] = changes[key] == NSNull.null ? nil : changes[key];
    }
    return [NSJSONSerialization dataWithJSONObject:meta options:0 error:nil];
}
static void RunOnline(void) {
    __block NSDictionary *found = nil;
    __block NSError *failure = nil;
    __block BOOL done = NO;
    GSUpdaterCheck(^(NSDictionary *release, NSError *error) {
        found = release;
        failure = error;
        done = YES;
    });
    while (!done)
        [NSRunLoop.mainRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.1]];
    assert(!failure && found && [found[@"available"] boolValue]);
    done = NO;
    __block double last = 0;
    GSUpdaterInstall(
        found,
        ^(double fraction) {
            assert(fraction >= last);
            last = fraction;
        },
        ^(NSError *error) {
            failure = error;
            done = YES;
        });
    while (!done)
        [NSRunLoop.mainRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.1]];
    assert(!failure && GSUpdaterInstalledPendingRestart());
    long long size = 0;
    NSString *digest = GSSHA256([NSURL fileURLWithPath:@(getenv("GS_TEST_UPDATER_TARGET"))], &size);
    assert([digest isEqual:found[@"sha256"]] && size == [found[@"sizeBytes"] longLongValue]);
    // A tampered digest must leave the installed file alone.
    NSMutableDictionary *tampered = [found mutableCopy];
    tampered[@"sha256"] = [@"" stringByPaddingToLength:64 withString:@"0" startingAtIndex:0];
    done = NO;
    GSUpdaterInstall(tampered, nil, ^(NSError *error) {
        failure = error;
        done = YES;
    });
    while (!done)
        [NSRunLoop.mainRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.1]];
    assert(failure);
    assert([GSSHA256([NSURL fileURLWithPath:@(getenv("GS_TEST_UPDATER_TARGET"))], &size)
        isEqual:found[@"sha256"]]);
    NSLog(@"PASS online check, download, verify and replace (%lld bytes, %@), tampered "
          @"digest refused",
          size, found[@"releaseTag"]);
}
int main(int argc, char **argv) {
    @autoreleasepool {
        NSDictionary *ok = GSParseMeta(Meta(@{}));
        assert(ok && [ok[@"available"] boolValue] && [ok[@"sizeBytes"] longLongValue] == 1234);
        assert(![GSParseMeta(Meta(
            @{@"commitTime" : @(GS_COMMIT_TIME - 50)}))[@"available"] boolValue]);
        assert(![GSParseMeta(Meta(@{@"commitTime" : @(GS_COMMIT_TIME)}))[@"available"] boolValue]);
        assert(GSParseMeta(Meta(@{
            @"dylib.sha256" : @"BA7816BF8F01CFEA414140DE5DAE2223B00361A3"
                              @"96177A9CB410FF61F20015AD"
        })));
        NSArray *bad = @[
            @{@"dylib.sha256" : @"abc"}, @{@"dylib.sha256" : NSNull.null},
            @{@"dylib.fileName" : @"../GunshotJailed.dylib"},
            @{@"dylib.fileName" : @"GunshotJailed.zip"}, @{@"dylib.fileName" : @".dylib"},
            @{@"dylib.sizeBytes" : @0},
            @{@"dylib.sizeBytes" : @(400LL * 1024 * 1024)}, @{@"dylib.sizeBytes" : @"1234"},
            @{@"releaseTag" : @"a/b"}, @{@"releaseTag" : NSNull.null},
            @{@"commitTime" : @0}, @{@"commit" : @"a b"},
            @{@"assets" : @[]}
        ];
        for (NSDictionary *change in bad)
            assert(!GSParseMeta(Meta(change)));
        assert(!GSParseMeta([@"[]" dataUsingEncoding:NSUTF8StringEncoding]));
        assert(!GSParseMeta([@"not json" dataUsingEncoding:NSUTF8StringEncoding]));
        assert(GSAllowedURL([NSURL URLWithString:@"https://github.com/a/b"]));
        assert(GSAllowedURL([NSURL URLWithString:@"https://objects.githubusercontent.com/x"]));
        assert(
            GSAllowedURL([NSURL URLWithString:@"https://release-assets.githubusercontent.com/x"]));
        assert(!GSAllowedURL([NSURL URLWithString:@"http://github.com/a"]));
        assert(!GSAllowedURL([NSURL URLWithString:@"https://evilgithub.com/a"]));
        assert(!GSAllowedURL([NSURL URLWithString:@"https://github.com.evil.example/a"]));
        assert(!GSAllowedURL([NSURL URLWithString:@"https://githubusercontent.com.evil/a"]));
        NSString *abc = [NSTemporaryDirectory() stringByAppendingPathComponent:@"gs-updater-abc"];
        [@"abc" writeToFile:abc atomically:YES encoding:NSUTF8StringEncoding error:nil];
        long long size = 0;
        assert([GSSHA256([NSURL fileURLWithPath:abc], &size)
                   isEqual:@"ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"] &&
               size == 3);
        assert(!GSLooksLikeDylib([NSURL fileURLWithPath:abc]));
        assert(!GSLooksLikeDylib([NSURL fileURLWithPath:@(argv[0])])); // executable
        if (argc > 1)
            assert(GSLooksLikeDylib([NSURL fileURLWithPath:@(argv[1])]));
        NSString *base = @"https://github.com/caliboycoder/revanced-photos-ios/releases/";
        NSString *page = [base stringByAppendingFormat:@"tag/%@", GSPinnedTag()];
        NSString *meta =
            [base stringByAppendingFormat:@"download/%@/release-meta.json", GSPinnedTag()];
        assert([GSUpdaterReleasePage().absoluteString isEqual:page]);
        assert([GSMetaURL().absoluteString isEqual:meta]);
        assert([GSLatestMetaURL().absoluteString
            isEqual:[base stringByAppendingString:@"latest/download/release-meta.json"]]);
        assert([GSUpdaterCurrentVersion() hasPrefix:@"0123456 · "]);
        NSLog(@"PASS updater metadata validation, URL allowlist, Mach-O check and SHA-256");
        if (getenv("GS_TEST_ONLINE"))
            RunOnline();
    }
    return 0;
}
