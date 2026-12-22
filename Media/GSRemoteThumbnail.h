#pragma once
#import <CoreGraphics/CoreGraphics.h>
#import <Foundation/Foundation.h>
// Thumbnails of photos and videos on a network server, made from the few parts of the
// file ImageIO and AVFoundation need (an embedded preview, a movie's index and first
// frame), read through the core in pieces (remote_read). No UIKit, so tests run on the
// Mac.

// Reads a file on a server in pieces through the core, keeping the pieces it read.
// Thread-safe; reads are serialized.
@interface GSRemoteReader : NSObject
// server as the core expects it (GSServerForCore), path on it, and its size when known
// (0: learned from the first read).
- (instancetype)initWithServer:(NSDictionary *)server path:(NSString *)path size:(long long)size;
@property (nonatomic, readonly) long long size;
// Bytes asked from the server so far, and the most it may ask for (0: no limit).
@property (atomic, readonly) long long fetched;
@property (atomic) long long budget;
// Set to stop: reads then fail. stop (may be nil) is asked before each server read.
@property (atomic) BOOL cancelled;
@property (atomic, copy) BOOL (^stop)(void);
// Up to length bytes from offset (fewer at the end), or nil if the server could not be
// read, the budget ran out, or the reader was cancelled.
- (NSData *)readAt:(long long)offset length:(NSUInteger)length;
@end

// A thumbnail (longest side at most maxPixels, upright) of the photo or video at path,
// or NULL. Blocks while it reads; cancelled (may be nil) is checked between reads.
// The caller releases the image.
FOUNDATION_EXPORT CGImageRef GSRemoteThumbnailCreate(NSDictionary *server, NSString *path,
                                                     long long size, BOOL video, CGFloat maxPixels,
                                                     BOOL (^cancelled)(void)) CF_RETURNS_RETAINED;

// Tests: the reads each thumbnail made (bytes asked from the server).
FOUNDATION_EXPORT long long GSRemoteThumbnailLastFetched;
