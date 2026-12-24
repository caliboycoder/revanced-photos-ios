#pragma once
#import <UIKit/UIKit.h>
#import "../Media/GSRemote.h"
// Upload from links and from network servers (SMB, WebDAV). Both hand the chosen items
// back to the Uploads panel, which queues them like files; title names the batch for
// Resume upload ("Links", "NAS · /Photos").

typedef void (^GSRemoteUpload)(NSArray<GSRemoteItem *> *items, NSString *title);

// A text box for pasted links. upload runs after the screen closes.
@interface GSLinksController : UIViewController
- (instancetype)initWithUpload:(GSRemoteUpload)upload;
@end

// Saved servers: add, edit, delete, and browse one to choose photos and videos.
@interface GSServersController : UITableViewController
- (instancetype)initWithUpload:(GSRemoteUpload)upload;
@end
