#import "../Media/GSRemote.h"
#include <assert.h>

static void ExpectSMB(NSString *address, NSString *host, NSNumber *port, NSString *start) {
    NSDictionary *r = GSParseServerAddress(@"smb", address);
    if (!host) {
        assert(!r);
        return;
    }
    assert([r[@"kind"] isEqual:@"smb"] && [r[@"host"] isEqual:host] &&
           ((!port && !r[@"port"]) || [r[@"port"] isEqual:port]) && [r[@"start"] isEqual:start]);
}
static void ExpectDAV(NSString *address, NSString *url) {
    NSDictionary *r = GSParseServerAddress(@"webdav", address);
    if (!url) {
        assert(!r);
        return;
    }
    assert([r[@"kind"] isEqual:@"webdav"] && [r[@"url"] isEqual:url]);
}
int main(void) {
    @autoreleasepool {
        ExpectSMB(@"nas.local", @"nas.local", nil, @"/");
        ExpectSMB(@" 192.168.1.5:4445 ", @"192.168.1.5", @4445, @"/");
        ExpectSMB(@"smb://nas/Photos/2023/", @"nas", nil, @"/Photos/2023");
        ExpectSMB(@"SMB://nas/My%20Photos", @"nas", nil, @"/My Photos");
        ExpectSMB(@"\\\\nas\\Photos", @"nas", nil, @"/Photos");
        ExpectSMB(@"[fe80::1]:445", @"fe80::1", @445, @"/");
        for (NSString *bad in @[
                 @"", @"smb://user:pw@nas", @"http://nas", @"nas:99999", @"smb://", @"na s",
                 @"smb://nas/a/../b", @"smb://nas/?x=1"
             ])
            ExpectSMB(bad, nil, nil, nil);
        ExpectDAV(@"nas.local/dav", @"https://nas.local/dav");
        ExpectDAV(@"http://192.168.1.5:5005", @"http://192.168.1.5:5005/");
        ExpectDAV(@"HTTPS://nas:5006/photos/?a=1#x", @"https://nas:5006/photos/");
        ExpectDAV(@"https://cloud.example/remote.php/dav/files/ram%20k/",
                  @"https://cloud.example/remote.php/dav/files/ram%20k/");
        for (NSString *bad in
             @[ @"", @"ftp://nas", @"https://u:p@nas", @"https://", @"https://na s" ])
            ExpectDAV(bad, nil);

        NSArray *links =
            GSParseLinks(@"Here: https://a.example/1.jpg, and <http://b.example/2.mov>\n"
                         @"(https://a.example/1.jpg) ftp://x/y javascript:alert(1) "
                         @"www.no-scheme.com https://u:p@c.example/3.jpg "
                         @"https://www.dropbox.com/s/x/y.jpg?dl=0",
                         100);
        assert([links isEqual:(@[
                          @"https://a.example/1.jpg", @"http://b.example/2.mov",
                          @"https://www.dropbox.com/s/x/y.jpg?dl=0"
                      ])]);
        assert(GSParseLinks(@"https://a/1 https://a/2 https://a/3", 2).count == 2);

        assert([GSRemoteJoin(@"/", @"Photos") isEqual:@"/Photos"] &&
               [GSRemoteJoin(@"/Photos", @"2023") isEqual:@"/Photos/2023"] &&
               [GSRemoteJoin(@"/Photos/", @"a b.jpg") isEqual:@"/Photos/a b.jpg"]);

        NSURL *file =
            [NSURL fileURLWithPath:[NSTemporaryDirectory()
                                       stringByAppendingPathComponent:NSUUID.UUID.UUIDString]];
        GSRemoteUseTestStorage(file);
        assert(GSSavedServers().count == 0);
        assert(!GSSaveServer(@{@"kind" : @"ftp", @"host" : @"x"}, nil));
        assert(!GSSaveServer(@{@"kind" : @"smb"}, nil));
        assert(!GSSaveServer(@{@"kind" : @"webdav", @"url" : @"ftp://x"}, nil));
        NSString *smb = GSSaveServer(
            @{
                @"kind" : @"smb",
                @"host" : @"nas.local",
                @"port" : @4445,
                @"start" : @"/Photos",
                @"user" : @"ram",
                @"domain" : @"WORKGROUP",
                @"password" : @"must not be saved here",
                @"junk" : @"dropped"
            },
            @"S3cret!");
        NSString *dav = GSSaveServer(
            @{@"kind" : @"webdav", @"url" : @"https://nas/dav", @"name" : @" Home "}, nil);
        assert(smb && dav && ![smb isEqual:dav]);
        NSArray *saved = GSSavedServers();
        assert(saved.count == 2);
        NSDictionary *first = saved[0];
        assert([first[@"name"] isEqual:@"nas.local"] && !first[@"password"] && !first[@"junk"] &&
               [first[@"start"] isEqual:@"/Photos"] && [saved[1][@"name"] isEqual:@"Home"]);
        NSData *raw = [NSData dataWithContentsOfURL:file];
        assert(raw && [raw rangeOfData:[@"S3cret!" dataUsingEncoding:NSUTF8StringEncoding]
                               options:0
                                 range:NSMakeRange(0, raw.length)]
                              .location == NSNotFound);
        NSDictionary *core = GSServerForCore(first);
        assert([core isEqual:(@{
                         @"kind" : @"smb",
                         @"host" : @"nas.local",
                         @"port" : @4445,
                         @"user" : @"ram",
                         @"domain" : @"WORKGROUP",
                         @"password" : @"S3cret!"
                     })]);
        assert([GSServerSummary(first) isEqual:@"SMB · nas.local:4445"]);
        assert([GSServerSummary(saved[1]) isEqual:@"WebDAV · https://nas/dav"]);
        // Editing without a password keeps it; an empty one clears it.
        NSMutableDictionary *edit = [first mutableCopy];
        edit[@"name"] = @"NAS";
        edit[@"pin"] = @"ignored for SMB";
        assert([GSSaveServer(edit, nil) isEqual:smb] && GSSavedServers().count == 2);
        assert([GSServerForCore(GSSavedServers()[0])[@"password"] isEqual:@"S3cret!"] &&
               [GSSavedServers()[0][@"name"] isEqual:@"NAS"] && !GSSavedServers()[0][@"pin"]);
        assert([GSSaveServer(edit, @"") isEqual:smb] &&
               !GSServerForCore(GSSavedServers()[0])[@"password"]);
        GSSaveServer(edit, @"again");
        GSDeleteServer(smb);
        assert(GSSavedServers().count == 1 &&
               !GSServerForCore(@{@"id" : smb, @"kind" : @"smb"})[@"password"]);
        [NSFileManager.defaultManager removeItemAtURL:file error:nil];
        GSRemoteUseTestStorage(nil);
        NSLog(@"PASS server addresses (SMB, WebDAV), pasted links, saved servers without passwords "
              @"and secrets kept apart");
    }
    return 0;
}
