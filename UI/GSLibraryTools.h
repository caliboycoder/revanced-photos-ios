#pragma once
#import <UIKit/UIKit.h>
#import <Photos/Photos.h>

// Library tools opened from Pixel settings. Each controller is pushed onto the
// settings navigation controller.

// Base for the library screens: inset grouped, and section header / footer text
// wraps onto as many lines as it needs instead of being cut off.
@interface GSLibraryTableController : UITableViewController
@end
// Photos and videos with no GoToHP upload and no verified copy; can upload them or
// check them with Google (exact file match).
@interface GSNotBackedUpController : GSLibraryTableController
@end

// Items in Google Photos (found by Check with Google) that Pixel did not upload, to
// upload again with Pixel after the old copy is deleted on photos.google.com.
@interface GSOtherUploadsController : GSLibraryTableController
@end
// Photos and videos proven to be in Google Photos at full quality, offered for
// deletion from this iPhone.
@interface GSFreeUpSpaceController : GSLibraryTableController
@end

// Duplicate and near-duplicate photos taken close together, found on the device.
@interface GSDuplicatesController : GSLibraryTableController
@end

// Uploads that failed or keep retrying, with the reason and Retry / Remove.
@interface GSProblemsController : GSLibraryTableController
@end

// Integrity report: queue files that are damaged or left over, and uploads Check with
// Google did not find afterwards (to check again or upload again).
@interface GSIntegrityController : GSLibraryTableController
@end
// Choose photos and videos: the whole library, newest first, without a limit. Tap to
// select, touch and hold to select a range, Select all / Select not backed up / Deselect
// all, each item's Pixel status, Check with Google for the selection, and Upload, which
// hands the library and the chosen indexes (in library order) to upload.
@interface GSPhotoPickerController : UICollectionViewController
- (instancetype)initWithUpload:(void (^)(PHFetchResult<PHAsset *> *library,
                                         NSArray<NSNumber *> *indexes))upload;
@end
// Camera, file and video details of one photo, video or file.
@interface GSPhotoDetailsController : UITableViewController
- (instancetype)initWithAsset:(PHAsset *)asset;
- (instancetype)initWithFileURL:(NSURL *)url;
@end

// "Photo details" in the share sheet, for one photo, video or file.
@interface GSDetailsActivity : UIActivity
@end

// Number of uploads needing attention (failed or retrying), from the current history.
FOUNDATION_EXPORT NSUInteger GSProblemCount(NSArray<NSDictionary *> *jobs);
