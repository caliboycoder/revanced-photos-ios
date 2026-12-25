#pragma once
#import <Foundation/Foundation.h>

// Providers run on the import worker, one item at a time. nil means inaccessible.
typedef id (^GSBatchItemProvider)(NSUInteger index);
typedef void (^GSBatchProgress)(NSDictionary *snapshot);
FOUNDATION_EXPORT BOOL GSStartBatchImport(NSUInteger count, NSString *source, BOOL assets,
                                          GSBatchItemProvider provider, NSString *account,
                                          NSString *identity, GSBatchProgress progress,
                                          GSBatchProgress completion);
// options: @"reupload" YES queues media Pixel already uploaded again (for an item
// Google Photos no longer has); completed uploads of the same media do not absorb it.
// @"plan" a GSBatchPlan of the same items: the batch can resume after it stops.
// Files, and server files with a known size and date, that the account already has
// uploaded or queued are skipped before anything is downloaded ("skipped" counts them).
// Server files download a few at a time.
FOUNDATION_EXPORT BOOL GSStartBatchImportWithOptions(NSUInteger count, NSString *source,
                                                     BOOL assets, GSBatchItemProvider provider,
                                                     NSString *account, NSString *identity,
                                                     NSDictionary *options,
                                                     GSBatchProgress progress,
                                                     GSBatchProgress completion);
// A Files item for a batch with assets NO: one file, or a still and its Live Photo
// video, with a capture date read from a sidecar (nil: the first file's date).
@interface GSFileItem : NSObject
@property (nonatomic, copy) NSArray<NSURL *> *files;
@property (nonatomic, strong) NSDate *date;
@end
// For each item (GSRemoteItem, GSFileItem or NSURL), what the queue knows of it for
// account, by file name, size and date: "uploaded", "queued" (waiting or uploading),
// "failed" (in Problems), "" (not uploaded), or "unknown" (cannot be checked before
// downloading: links, server files without a size or date; or the check failed). Off main.
FOUNDATION_EXPORT NSArray<NSString *> *GSFileStatesForItems(NSArray *items, NSString *account);
// Check with Google for Files items (GSFileItem or NSURL): each file is read on this
// iPhone and its exact contents (SHA-1) looked up in account's Google Photos library;
// nothing is uploaded. Files found count as uploaded from then on, so batches skip them.
// A few items at a time; stops early when Google refuses (operation_failed,
// invalid_request, auth_failed) or cancelled() says so. Blocks; off main. progress gets
// the counts so far on a worker thread. Returns checked, found, failed (items; an item
// is found when Google has all its files), indexes (the items found) and stop (why it
// stopped early).
FOUNDATION_EXPORT NSDictionary *GSCheckFilesWithGoogle(NSArray *items, NSString *account,
                                                       void (^progress)(NSDictionary *counts),
                                                       BOOL (^cancelled)(void));
FOUNDATION_EXPORT void GSStopBatchImport(BOOL backgroundExpired);
FOUNDATION_EXPORT NSDictionary *GSBatchImportSnapshot(void);
// Resolve a bounded page of identifiers off main; never load itemProvider media.
FOUNDATION_EXPORT GSBatchItemProvider GSPhotoIdentifierProvider(NSArray *identifiers);
