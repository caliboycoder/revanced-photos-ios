#import <Foundation/Foundation.h>
#import <Photos/Photos.h>
// These methods run on a worker queue. UI callbacks remain on the main queue.
NSArray<NSURL *> *GSExportAsset(PHAsset *asset, NSURL *directory, NSError **error);
NSString *GSImportFiles(NSArray<NSURL *> *files, NSString *account, NSString *quality, NSDate *date,
                        NSError **error);
// Same as GSImportFiles, and records the PhotoKit identifier the files came from so
// upload history can be matched with the library (nil when the source is a file).
NSString *GSImportFilesForAsset(NSArray<NSURL *> *files, NSString *account, NSString *quality,
                                NSDate *date, NSString *asset, NSError **error);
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
