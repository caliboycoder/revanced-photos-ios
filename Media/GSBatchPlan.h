#pragma once
#import <Foundation/Foundation.h>
// A batch from a network server, links or Files that can continue after the app closes,
// the connection drops or the batch is stopped. Its items are saved when the batch
// starts; as it runs, which items were queued (or skipped as uploaded already). One
// stopped batch is kept; a new batch replaces it, a finished one removes it.

@interface GSBatchPlan : NSObject
// items: GSRemoteItem (a server file with serverID, or a link) or GSFileItem whose files
// are below one of roots (the files and folders picked in Files, accessible now).
// title names the batch ("NAS · /Photos/2023"). nil when an item cannot be saved.
+ (instancetype)planWithItems:(NSArray *)items
                        title:(NSString *)title
                        roots:(NSArray<NSURL *> *)roots;
@property (nonatomic, readonly) NSArray *items;
@property (nonatomic, readonly, copy) NSString *title;
// A resumed Files batch: its picked files and folders, with security-scoped access
// started (the caller stops it when the batch ends).
@property (nonatomic, readonly) NSArray<NSURL *> *roots;

// The batch worker's calls.
// Saves the items (a new plan) for account; NO if they could not be written.
- (BOOL)beginForAccount:(NSString *)account;
// Whether item index was queued or skipped in an earlier run of this plan.
- (BOOL)wasDone:(NSUInteger)index;
- (void)markDone:(NSUInteger)index;
// Writes which items are done, at most every few seconds unless forced.
- (void)saveProgress:(BOOL)force;
// complete: every item is queued or uploaded, so nothing is left to resume.
- (void)finish:(BOOL)complete;
@end

// The stopped batch for the Uploads screen: title, account, total and left; nil if none.
FOUNDATION_EXPORT NSDictionary *GSStoppedBatch(void);
// Loads the stopped batch to resume it, or nil with *reason: server_removed (its server
// is no longer saved), files_unavailable (Files no longer opens the picked items) or
// unreadable. Runs off main.
FOUNDATION_EXPORT GSBatchPlan *GSLoadStoppedBatch(NSString **reason);
FOUNDATION_EXPORT void GSDiscardStoppedBatch(void);
// Tests: keep the stopped batch in this folder.
FOUNDATION_EXPORT void GSBatchPlanUseFolder(NSURL *folder);
