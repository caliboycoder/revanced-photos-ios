#pragma once
#import <Foundation/Foundation.h>
// Uploads from links and network servers (SMB and WebDAV). The core downloads each file
// into a temporary folder; the batch importer then queues it like a file from Files.

// One file behind a link, or on a server, for GSStartBatchImport (assets NO).
@interface GSRemoteItem : NSObject
// A link (http or https), or nil.
@property (nonatomic, copy) NSString *url;
// One photo or video of the shared album at url (from remote_expand), or nil.
@property (nonatomic, copy) NSString *ref;
// The server as the core expects it (GSServerForCore, with its password), and the
// file's path on it ("/share/folder/IMG_1.HEIC" on SMB, "/folder/IMG_1.HEIC" on WebDAV).
@property (nonatomic, copy) NSDictionary *server;
@property (nonatomic, copy) NSString *path;
// The saved server's id (GSSavedServers), so a stopped batch can resume with it.
@property (nonatomic, copy) NSString *serverID;
// From the folder listing, when known: the file's size and modification date.
@property (nonatomic) long long size;
@property (nonatomic, strong) NSDate *date;
@end

// Saved servers, without passwords: id, name, kind ("smb" / "webdav"), and for SMB
// host, port (optional), start (the folder to open first, "/" lists the shares); for
// WebDAV url; user, domain (SMB, optional), pin (a trusted certificate's SHA-256).
FOUNDATION_EXPORT NSArray<NSDictionary *> *GSSavedServers(void);
// Adds (no "id") or replaces (with "id") a server and returns its id, or nil if it is
// invalid. password nil keeps the saved one. Passwords go to the keychain.
FOUNDATION_EXPORT NSString *GSSaveServer(NSDictionary *server, NSString *password);
FOUNDATION_EXPORT void GSDeleteServer(NSString *identifier);
// The server as the core expects it, including its password from the keychain.
FOUNDATION_EXPORT NSDictionary *GSServerForCore(NSDictionary *saved);
// A one-line description: "SMB · nas.local" or "WebDAV · https://nas.local/dav".
FOUNDATION_EXPORT NSString *GSServerSummary(NSDictionary *saved);

// Parses what the user typed as a server address into the saved fields (host / port /
// start for SMB, url for WebDAV), or nil.
// SMB: "nas.local", "192.168.1.5:445", "smb://nas/Photos/2023", "\\nas\Photos",
//      "[fe80::1]".
// WebDAV: "https://nas.local:5006/photos", "nas.local/dav" (https is assumed), "http://...".
FOUNDATION_EXPORT NSDictionary *GSParseServerAddress(NSString *kind, NSString *address);

// The http and https links in pasted text, in order, without duplicates, at most limit.
FOUNDATION_EXPORT NSArray<NSString *> *GSParseLinks(NSString *text, NSUInteger limit);

// Joins a folder path and a name ("/" + "Photos" = "/Photos").
FOUNDATION_EXPORT NSString *GSRemoteJoin(NSString *folder, NSString *name);

// Tests: keep servers in this file and passwords in memory instead of the keychain.
FOUNDATION_EXPORT void GSRemoteUseTestStorage(NSURL *file);
