#pragma once
#import <Foundation/Foundation.h>
#import <Photos/Photos.h>

// Links GoToHP's upload history to the photo library. Every function that talks to
// the queue, PhotoKit or Google runs off the main thread.

typedef NS_ENUM(NSInteger, GSLibraryStatus) {
    GSLibraryStatusNone = 0, // No GoToHP upload and no verified copy.
    GSLibraryStatusQueued,   // Waiting, preparing or uploading.
    GSLibraryStatusFailed,   // The last GoToHP upload failed.
    GSLibraryStatusUploaded, // Uploaded by GoToHP.
    GSLibraryStatusVerified, // Found in Google Photos by an exact file match.
    GSLibraryStatusMissing,  // Checked: not found in Google Photos.
};

// A snapshot of the upload history, matched with library assets.
@interface GSHistoryIndex : NSObject
// Loads every history page from the queue. Returns nil when the queue is unavailable.
+ (instancetype)fetchFromQueue;
@property (nonatomic, readonly) NSUInteger jobCount;
// Status from GoToHP history only (exact identifier, or name and capture time for
// uploads made before identifiers were recorded).
- (GSLibraryStatus)statusForAsset:(PHAsset *)asset;
// The completion time of an upload whose job recorded exactly this asset. 0 if none.
// Only these (and verified checks) are treated as proof by Free up space.
- (NSTimeInterval)exactUploadTimeForAsset:(PHAsset *)asset fullQuality:(BOOL *)fullQuality;
// Library identifiers of completed uploads that recorded their asset (history and
// remembered uploads).
- (NSArray<NSString *> *)uploadedAssetIdentifiers;
@end

// Results of "Check with Google", kept in the app's private storage.
@interface GSAuditStore : NSObject
+ (instancetype)shared;
// Verified or Missing when the asset was checked and has not changed since; else None.
- (GSLibraryStatus)statusForAsset:(PHAsset *)asset;
// Same, and when the check was made (Unix time; 0 if checked before this was recorded).
- (GSLibraryStatus)statusForAsset:(PHAsset *)asset checkedAt:(NSTimeInterval *)checkedAt;
- (void)recordAsset:(PHAsset *)asset found:(BOOL)found;
- (void)save;
@end

// Images and videos of the library, newest first.
FOUNDATION_EXPORT PHFetchResult<PHAsset *> *GSFetchLibrary(void);

// The combined status: audit results win over history.
FOUNDATION_EXPORT GSLibraryStatus GSStatusForAsset(PHAsset *asset, GSHistoryIndex *history);

// Asks Google whether the library of the selected account holds an exact copy of the
// asset (its current rendition or its unedited original). Downloads from iCloud only
// when allowed. Returns Verified, Missing, or None (could not check; see *error).
FOUNDATION_EXPORT GSLibraryStatus GSCheckAssetWithGoogle(PHAsset *asset, BOOL allowNetwork,
                                                         BOOL (^cancelled)(void), NSError **error);

// Bytes of the asset's resources as PhotoKit reports them (0 if unknown).
FOUNDATION_EXPORT long long GSAssetSize(PHAsset *asset);
// In Google Photos (found by Check with Google, not edited since) without a Pixel
// upload: uploaded another way, for example by Google Photos' own backup.
FOUNDATION_EXPORT BOOL GSUploadedOutsidePixel(PHAsset *asset, GSHistoryIndex *history);

// Deletes assets from this iPhone. iOS asks the user to confirm; the items move to
// Recently Deleted. Completion runs on the main queue.
FOUNDATION_EXPORT void GSDeleteAssets(NSArray<PHAsset *> *assets,
                                      void (^completion)(BOOL deleted, NSError *error));

// Short text for a status, for lists.
FOUNDATION_EXPORT NSString *GSLibraryStatusText(GSLibraryStatus status);
