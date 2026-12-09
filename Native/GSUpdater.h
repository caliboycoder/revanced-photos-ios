#pragma once
#import <Foundation/Foundation.h>
// "Check for updates": reads release-meta.json of the newest GitHub release of this
// fork and, when the release was built from a later commit, downloads the new
// GunshotJailed.dylib, checks its size and SHA-256 and replaces the loaded file.
// LiveContainer re-signs a changed tweak at the next launch, so the update applies
// after Google Photos is closed and opened again. When the dylib cannot be replaced
// (injected into an IPA, read-only), the release page is offered instead.
// Version of this build, e.g. "a1b2c3d · 9 Dec 2026"; "Local build" without metadata.
FOUNDATION_EXPORT NSString *GSUpdaterCurrentVersion(void);
// Release page of the newest release (or of the pinned test release).
FOUNDATION_EXPORT NSURL *GSUpdaterReleasePage(void);
// Path of the loaded dylib when it can be replaced in place, otherwise nil.
FOUNDATION_EXPORT NSString *GSUpdaterReplaceablePath(void);
// Result keys: available (BOOL), commit, commitTime, releaseTag, sizeBytes, sha256,
// fileName, version. Completion runs on the main queue.
FOUNDATION_EXPORT void GSUpdaterCheck(void (^completion)(NSDictionary *release, NSError *error));
// Downloads, verifies and installs the release from GSUpdaterCheck. Progress (0-1) and
// completion run on the main queue.
FOUNDATION_EXPORT void GSUpdaterInstall(NSDictionary *release, void (^progress)(double fraction),
                                        void (^completion)(NSError *error));
// Result of the last check (cached), or nil. Checked at most every 12 hours.
FOUNDATION_EXPORT NSDictionary *GSUpdaterLastResult(void);
FOUNDATION_EXPORT void GSUpdaterCheckIfDue(void (^completion)(void));
// Set after a successful install until the app restarts.
FOUNDATION_EXPORT BOOL GSUpdaterInstalledPendingRestart(void);
