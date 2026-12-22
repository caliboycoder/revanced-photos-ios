#import "GSRemote.h"
#import <Security/Security.h>

@implementation GSRemoteItem
@end

#pragma mark - Storage
static NSString *const GSServerKeychainService = @"dev.tqmane.gunshot.network-server";
static NSObject *GSServerLock(void) {
    static NSObject *lock;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        lock = [NSObject new];
    });
    return lock;
}
static NSURL *GSTestStorage;
static NSMutableDictionary<NSString *, NSString *> *GSTestSecrets;

void GSRemoteUseTestStorage(NSURL *file) {
    @synchronized(GSServerLock()) {
        GSTestStorage = file;
        GSTestSecrets = file ? [NSMutableDictionary dictionary] : nil;
    }
}
static NSURL *GSServersFile(void) {
    if (GSTestStorage)
        return GSTestStorage;
    NSURL *support = [NSFileManager.defaultManager URLsForDirectory:NSApplicationSupportDirectory
                                                          inDomains:NSUserDomainMask]
                         .firstObject;
    NSURL *folder = [support URLByAppendingPathComponent:@"GoToHP" isDirectory:YES];
    [NSFileManager.defaultManager createDirectoryAtURL:folder
                           withIntermediateDirectories:YES
                                            attributes:@{
                                                NSFilePosixPermissions : @0700
                                            }
                                                 error:nil];
    return [folder URLByAppendingPathComponent:@"servers.plist"];
}
static NSArray<NSDictionary *> *GSReadServers(void) {
    NSData *data = [NSData dataWithContentsOfURL:GSServersFile()];
    id list = data ? [NSPropertyListSerialization propertyListWithData:data
                                                               options:0
                                                                format:NULL
                                                                 error:nil]
                   : nil;
    NSMutableArray *servers = [NSMutableArray array];
    for (id entry in [list isKindOfClass:NSArray.class] ? list : @[])
        if ([entry isKindOfClass:NSDictionary.class] && [entry[@"id"] isKindOfClass:NSString.class])
            [servers addObject:entry];
    return servers;
}
static BOOL GSWriteServers(NSArray<NSDictionary *> *servers) {
    NSData *data = [NSPropertyListSerialization dataWithPropertyList:servers
                                                              format:NSPropertyListBinaryFormat_v1_0
                                                             options:0
                                                               error:nil];
    return data && [data writeToURL:GSServersFile()
                            options:NSDataWritingAtomic |
                                    NSDataWritingFileProtectionCompleteUntilFirstUserAuthentication
                              error:nil];
}
static NSMutableDictionary *GSKeychainQuery(NSString *identifier) {
    return [@{
        (__bridge id)kSecClass : (__bridge id)kSecClassGenericPassword,
        (__bridge id)kSecAttrService : GSServerKeychainService,
        (__bridge id)kSecAttrAccount : identifier
    } mutableCopy];
}
// Called with GSServerLock held.
static BOOL GSStoreSecret(NSString *identifier, NSString *password) {
    if (GSTestSecrets) {
        if (password.length)
            GSTestSecrets[identifier] = password;
        else
            [GSTestSecrets removeObjectForKey:identifier];
        return YES;
    }
    NSMutableDictionary *query = GSKeychainQuery(identifier);
    SecItemDelete((__bridge CFDictionaryRef)query);
    if (!password.length)
        return YES;
    query[(__bridge id)kSecValueData] = [password dataUsingEncoding:NSUTF8StringEncoding];
    query[(__bridge id)kSecAttrAccessible] =
        (__bridge id)kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly;
    return SecItemAdd((__bridge CFDictionaryRef)query, NULL) == errSecSuccess;
}
static NSString *GSReadSecret(NSString *identifier) {
    if (GSTestSecrets)
        return GSTestSecrets[identifier];
    NSMutableDictionary *query = GSKeychainQuery(identifier);
    query[(__bridge id)kSecReturnData] = @YES;
    query[(__bridge id)kSecMatchLimit] = (__bridge id)kSecMatchLimitOne;
    CFTypeRef result = NULL;
    if (SecItemCopyMatching((__bridge CFDictionaryRef)query, &result) != errSecSuccess || !result)
        return nil;
    NSData *data = CFBridgingRelease(result);
    return [data isKindOfClass:NSData.class]
               ? [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding]
               : nil;
}

NSArray<NSDictionary *> *GSSavedServers(void) {
    @synchronized(GSServerLock()) {
        return GSReadServers();
    }
}
static NSString *GSString(id value) {
    return [value isKindOfClass:NSString.class] ? value : @"";
}
NSString *GSSaveServer(NSDictionary *server, NSString *password) {
    NSString *kind = GSString(server[@"kind"]);
    NSMutableDictionary *clean = [NSMutableDictionary dictionary];
    clean[@"kind"] = kind;
    if ([kind isEqual:@"smb"]) {
        NSString *host = GSString(server[@"host"]);
        NSInteger port = [server[@"port"] integerValue];
        if (!host.length || port < 0 || port > 65535)
            return nil;
        clean[@"host"] = host;
        if (port)
            clean[@"port"] = @(port);
        NSString *start = GSString(server[@"start"]);
        clean[@"start"] = [start hasPrefix:@"/"] ? start : @"/";
        if (GSString(server[@"domain"]).length)
            clean[@"domain"] = server[@"domain"];
    } else if ([kind isEqual:@"webdav"]) {
        NSURLComponents *url = [NSURLComponents componentsWithString:GSString(server[@"url"])];
        if (!url.host.length || !([url.scheme isEqual:@"https"] || [url.scheme isEqual:@"http"]))
            return nil;
        clean[@"url"] = server[@"url"];
        if (GSString(server[@"pin"]).length == 64)
            clean[@"pin"] = server[@"pin"];
    } else
        return nil;
    NSString *name = [GSString(server[@"name"])
        stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    clean[@"name"] =
        name.length ? name
                    : (clean[@"host"] ?: [NSURLComponents componentsWithString:clean[@"url"]].host);
    if (GSString(server[@"user"]).length)
        clean[@"user"] = server[@"user"];
    @synchronized(GSServerLock()) {
        NSMutableArray *servers = [GSReadServers() mutableCopy];
        NSString *identifier = GSString(server[@"id"]);
        NSUInteger index = NSNotFound;
        for (NSUInteger i = 0; identifier.length && i < servers.count; i++)
            if ([servers[i][@"id"] isEqual:identifier])
                index = i;
        if (index == NSNotFound)
            identifier = NSUUID.UUID.UUIDString;
        clean[@"id"] = identifier;
        if (password && !GSStoreSecret(identifier, password))
            return nil;
        if (index == NSNotFound)
            [servers addObject:clean];
        else
            servers[index] = clean;
        return GSWriteServers(servers) ? identifier : nil;
    }
}
void GSDeleteServer(NSString *identifier) {
    if (!identifier.length)
        return;
    @synchronized(GSServerLock()) {
        NSMutableArray *servers = [NSMutableArray array];
        for (NSDictionary *s in GSReadServers())
            if (![s[@"id"] isEqual:identifier])
                [servers addObject:s];
        GSWriteServers(servers);
        GSStoreSecret(identifier, nil);
    }
}
NSDictionary *GSServerForCore(NSDictionary *saved) {
    NSMutableDictionary *core = [NSMutableDictionary dictionary];
    for (NSString *key in @[ @"kind", @"host", @"url", @"user", @"domain", @"pin" ])
        if (GSString(saved[key]).length)
            core[key] = saved[key];
    if ([saved[@"port"] integerValue] > 0)
        core[@"port"] = saved[@"port"];
    NSString *password = nil, *identifier = GSString(saved[@"id"]);
    if (identifier.length)
        @synchronized(GSServerLock()) {
            password = GSReadSecret(identifier);
        }
    if (password.length)
        core[@"password"] = password;
    return core;
}
NSString *GSServerSummary(NSDictionary *saved) {
    if ([saved[@"kind"] isEqual:@"smb"]) {
        NSString *host = GSString(saved[@"host"]);
        if ([saved[@"port"] integerValue] > 0)
            host = [NSString stringWithFormat:[host containsString:@":"] ? @"[%@]:%@" : @"%@:%@",
                                              host, saved[@"port"]];
        return [@"SMB · " stringByAppendingString:host];
    }
    return [@"WebDAV · " stringByAppendingString:GSString(saved[@"url"])];
}

#pragma mark - Parsing
static BOOL GSValidHost(NSString *host) {
    return host.length > 0 && host.length <= 253 &&
           [host rangeOfCharacterFromSet:[NSCharacterSet
                                             characterSetWithCharactersInString:@" /\\@?#\t\r\n"]]
                   .location == NSNotFound;
}
NSDictionary *GSParseServerAddress(NSString *kind, NSString *address) {
    NSString *text =
        [address stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if (!text.length || text.length > 2048)
        return nil;
    if ([kind isEqual:@"smb"]) {
        if ([text hasPrefix:@"\\\\"])
            text =
                [@"smb:" stringByAppendingString:[text stringByReplacingOccurrencesOfString:@"\\"
                                                                                 withString:@"/"]];
        else if (![text containsString:@"://"])
            text = [@"smb://" stringByAppendingString:text];
        NSURLComponents *url = [NSURLComponents componentsWithString:text];
        if (!url || ![url.scheme.lowercaseString isEqual:@"smb"] || url.user || url.password ||
            !GSValidHost(url.host) || url.query || url.fragment)
            return nil;
        NSInteger port = url.port.integerValue;
        if (url.port && (port < 1 || port > 65535))
            return nil;
        NSString *path =
            [url.path stringByTrimmingCharactersInSet:[NSCharacterSet
                                                          characterSetWithCharactersInString:@"/"]];
        if ([[path componentsSeparatedByString:@"/"] containsObject:@".."])
            return nil;
        NSString *host = url.host;
        if ([host hasPrefix:@"["] && [host hasSuffix:@"]"])
            host = [host substringWithRange:NSMakeRange(1, host.length - 2)]; // IPv6
        if (!GSValidHost(host))
            return nil;
        NSMutableDictionary *result = [@{
            @"kind" : @"smb",
            @"host" : host,
            @"start" : [@"/" stringByAppendingString:path ?: @""]
        } mutableCopy];
        if (url.port)
            result[@"port"] = url.port;
        return result;
    }
    if ([kind isEqual:@"webdav"]) {
        if (![text containsString:@"://"])
            text = [@"https://" stringByAppendingString:text];
        NSURLComponents *url = [NSURLComponents componentsWithString:text];
        NSString *scheme = url.scheme.lowercaseString;
        if (!url || !([scheme isEqual:@"https"] || [scheme isEqual:@"http"]) || url.user ||
            url.password || !GSValidHost(url.host))
            return nil;
        if (url.port && (url.port.integerValue < 1 || url.port.integerValue > 65535))
            return nil;
        url.scheme = scheme;
        url.query = nil;
        url.fragment = nil;
        if (!url.percentEncodedPath.length)
            url.percentEncodedPath = @"/";
        return url.string ? @{@"kind" : @"webdav", @"url" : url.string} : nil;
    }
    return nil;
}

NSArray<NSString *> *GSParseLinks(NSString *text, NSUInteger limit) {
    NSMutableArray *links = [NSMutableArray array];
    NSMutableSet *seen = [NSMutableSet set];
    NSCharacterSet *edges = [NSCharacterSet characterSetWithCharactersInString:@"<>()[]\"'`,;"];
    for (NSString *word in
         [text componentsSeparatedByCharactersInSet:NSCharacterSet
                                                        .whitespaceAndNewlineCharacterSet]) {
        if (links.count >= limit)
            break;
        NSString *candidate = [word stringByTrimmingCharactersInSet:edges];
        if (!candidate.length || candidate.length > 4096)
            continue;
        NSURLComponents *url = [NSURLComponents componentsWithString:candidate];
        NSString *scheme = url.scheme.lowercaseString;
        if (!([scheme isEqual:@"https"] || [scheme isEqual:@"http"]) || !url.host.length ||
            url.user || [seen containsObject:candidate])
            continue;
        [seen addObject:candidate];
        [links addObject:candidate];
    }
    return links;
}

NSString *GSRemoteJoin(NSString *folder, NSString *name) {
    NSString *base = [folder hasSuffix:@"/"] ? folder : [folder stringByAppendingString:@"/"];
    if (![base hasPrefix:@"/"])
        base = [@"/" stringByAppendingString:base];
    return [base stringByAppendingString:name];
}
