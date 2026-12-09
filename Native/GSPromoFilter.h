#pragma once
#import <Foundation/Foundation.h>

// Hides Google One storage offers that Google Photos shows as promos: the low and
// out-of-storage banners and sheets and the premium upload / onboarding offers.
// Each promo class is matched by name and only its "should display" answers are
// changed; every other promo, and quota itself, is untouched. Off by default; the
// choice applies at the next launch because promos are chosen at startup.
FOUNDATION_EXPORT BOOL GSPromoFilterEnabled(void);
FOUNDATION_EXPORT void GSSetPromoFilter(BOOL enabled);
// Number of promo classes found in this Google Photos version (0: unavailable).
FOUNDATION_EXPORT NSUInteger GSPromoFilterAvailableClasses(void);
// Install at launch; does nothing unless enabled.
FOUNDATION_EXPORT void GSInstallPromoFilter(void);
// Whether the filter was installed in this launch (differs from Enabled until restart).
FOUNDATION_EXPORT BOOL GSPromoFilterInstalledState(void);
FOUNDATION_EXPORT NSDictionary *GSPromoFilterSnapshot(void);
