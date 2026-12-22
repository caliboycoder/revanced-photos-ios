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
FOUNDATION_EXPORT void GSStopBatchImport(BOOL backgroundExpired);
FOUNDATION_EXPORT NSDictionary *GSBatchImportSnapshot(void);
// Resolve a bounded page of identifiers off main; never load itemProvider media.
FOUNDATION_EXPORT GSBatchItemProvider GSPhotoIdentifierProvider(NSArray *identifiers);
