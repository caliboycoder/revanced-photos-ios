#pragma once
#import <Foundation/Foundation.h>
#import "GSBatchImport.h"
// Files from the Files app or an external drive, grouped into upload items. Runs off main.

// The capture date written in an XMP sidecar (exif:DateTimeOriginal, then
// photoshop:DateCreated, xmp:CreateDate (or the older xap:), exif:DateTimeDigitized), or nil. A date without
// a time zone is local time, as in EXIF. Dates before 1826 or more than a day in the
// future are ignored.
FOUNDATION_EXPORT NSDate *GSXMPCaptureDate(NSData *xmp);

// Whether a file name is a photo or video Google Photos accepts (by extension). macOS
// "._" metadata files are not.
FOUNDATION_EXPORT BOOL GSIsMediaFileName(NSString *name);

// Whether a sidecar file name (".xmp", any letter case) should be read, not uploaded.
FOUNDATION_EXPORT BOOL GSIsSidecarFile(NSURL *url);

// Groups media files (in their upload order) into GSFileItems:
// - A still and a video with the same name in the same folder ("IMG_1.HEIC" and
//   "IMG_1.MOV") become one Live Photo item when isLivePair says so; any other files
//   stay separate items. Only one still and one video per name are paired.
// - A sidecar "IMG_1.HEIC.xmp" or "IMG_1.xmp" in the same folder gives the item its
//   capture date.
// livePairs counts the Live Photo items made.
FOUNDATION_EXPORT NSArray<GSFileItem *> *
GSGroupFiles(NSArray<NSURL *> *media, NSArray<NSURL *> *sidecars,
             BOOL (^isLivePair)(NSURL *still, NSURL *video), NSUInteger *livePairs,
             NSUInteger *datedBySidecar);
