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
// Picks the resource GSExportAsset writes for the asset's current rendition.
PHAssetResource *GSPrimaryResource(PHAsset *asset);
