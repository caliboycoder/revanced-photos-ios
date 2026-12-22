#import <Foundation/Foundation.h>
#import <Photos/Photos.h>
// These methods run on a worker queue. UI callbacks remain on the main queue.
NSArray<NSURL *> *GSExportAsset(PHAsset *asset, NSURL *directory, NSError **error);
// Same, and reports iCloud download progress (0...1 over the whole item) on a PhotoKit
// queue. progress is called only while a resource downloads from iCloud.
NSArray<NSURL *> *GSExportAssetWithProgress(PHAsset *asset, NSURL *directory,
                                            void (^progress)(double fraction), NSError **error);
// The largest file a network download may be (it is downloaded, then copied into the
// queue, leaving the usual margin): > 0 bytes, 0 when there is no room, -1 if unknown.
long long GSRemoteDownloadLimit(void);
// Whether an export failed while downloading from iCloud (a stalled or failed
// download, or a network error): worth trying again later.
BOOL GSExportErrorNeedsICloud(NSError *error);
NSString *GSImportFiles(NSArray<NSURL *> *files, NSString *account, NSString *quality, NSDate *date,
                        NSError **error);
// Same as GSImportFiles, and records the PhotoKit identifier the files came from so
// upload history can be matched with the library (nil when the source is a file).
NSString *GSImportFilesForAsset(NSArray<NSURL *> *files, NSString *account, NSString *quality,
                                NSDate *date, NSString *asset, NSError **error);
// Same; options @"reupload" YES: replace a completed upload of the same media that
// Google Photos no longer has, instead of being absorbed by it.
NSString *GSImportFilesWithOptions(NSArray<NSURL *> *files, NSString *account, NSString *quality,
                                   NSDate *date, NSString *asset, NSDictionary *options,
                                   NSError **error);
// Failure steps of GSImportFiles / GSImportFilesForAsset (error domain
// GSImportErrorDomain; userInfo GSCoreError holds the core's reason, e.g. no_space).
typedef NS_ENUM(NSInteger, GSImportStep) {
    GSImportStepFileInfo = 1,
    GSImportStepFreeSpace = 2,
    GSImportStepBegin = 3,
    GSImportStepOpen = 4,
    GSImportStepRead = 5,
    GSImportStepAppend = 6,
    GSImportStepSeal = 7,
};
FOUNDATION_EXPORT NSString *const GSImportErrorDomain;
// Picks the resource GSExportAsset writes for the asset's current rendition.
PHAssetResource *GSPrimaryResource(PHAsset *asset);
// A still photo whose only original is RAW (ProRAW DNG without a JPEG/HEIC companion).
BOOL GSAssetIsRAWOnly(PHAsset *asset);
// PhotoKit's current rendered image data of a still, non-Live photo (what Google Photos
// fingerprints), or nil. type receives its uniform type identifier. Worker threads only.
NSData *GSRenderedImageData(PHAsset *asset, BOOL allowNetwork, NSString **type);
