#import "GSPromoFilter.h"
#import <objc/runtime.h>
#include <string.h>

static NSString *const GSPromoFilterKey = @"dev.revancedphotos.hideStorageOffers";
static NSUInteger GSHiddenClasses;
static BOOL GSPromoFilterInstalled;
// Swift base class of the low-storage main grid promos.
static NSString *const GSStorageContextualPromo =
    @"_TtC88googlemac_iPhone_Photos_Classes_UI_Promos_"
    @"MainGridPromos_StorageContextualMainGridPromos23"
    @"ContextualMainGridPromo";

// Google Photos 8.3.0 class names. A missing class is skipped, so a later version
// that renames them only loses the filter, never crashes.
static NSArray<NSString *> *GSStorageOfferClasses(void) {
    return @[
        @"PHSLowStorage80To90ContextualMainGridPromo",
        @"PHSLowStorage90To100ContextualMainGridPromo",
        @"PHSOutOfStorageContextualMainGridPromo",
        @"PHSOutOfStorageGuideModalPromo",
        @"PHSOutOfStorageShortTermExpandableHeaderPromo",
        @"PHSMultiAccountOutOfStorageModalPromo",
        @"PHSPremiumOnboardingModalPromo",
        @"PHSPremiumUploadMainGridPromo",
        GSStorageContextualPromo,
    ];
}

BOOL GSPromoFilterEnabled(void) {
    return [NSUserDefaults.standardUserDefaults boolForKey:GSPromoFilterKey];
}

void GSSetPromoFilter(BOOL enabled) {
    [NSUserDefaults.standardUserDefaults setBool:enabled forKey:GSPromoFilterKey];
}

static BOOL GSNeverDisplay(id object, SEL selector) {
    return NO;
}

static BOOL GSNeverDisplayOnSurface(id object, SEL selector, long long surface) {
    return NO;
}

// Is the method implemented by this class itself (not only inherited)?
static Method GSOwnMethod(Class cls, SEL selector) {
    unsigned int count = 0;
    Method *methods = class_copyMethodList(cls, &count);
    Method found = NULL;
    for (unsigned int i = 0; i < count && !found; i++)
        if (method_getName(methods[i]) == selector)
            found = methods[i];
    free(methods);
    return found;
}

// Overrides the BOOL getter on this class only. Superclasses and sibling promos keep
// their behaviour; class_addMethod gives a subclass its own implementation.
static BOOL GSOverride(Class cls, NSString *name, const char *encoding, IMP replacement) {
    SEL selector = NSSelectorFromString(name);
    Method inherited = class_getInstanceMethod(cls, selector);
    if (!inherited || strcmp(method_getTypeEncoding(inherited), encoding))
        return NO;
    Method own = GSOwnMethod(cls, selector);
    if (own)
        method_setImplementation(own, replacement);
    else
        class_addMethod(cls, selector, replacement, encoding);
    return YES;
}

NSUInteger GSPromoFilterAvailableClasses(void) {
    NSUInteger count = 0;
    for (NSString *name in GSStorageOfferClasses()) {
        Class cls = NSClassFromString(name);
        Method method = cls ? class_getInstanceMethod(cls, @selector(shouldDisplay)) : NULL;
        if (method && !strcmp(method_getTypeEncoding(method), "B16@0:8"))
            count++;
    }
    return count;
}

void GSInstallPromoFilter(void) {
    if (!GSPromoFilterEnabled() ||
        ![[NSBundle.mainBundle objectForInfoDictionaryKey:@"CFBundleExecutable"]
            isEqual:@"GooglePhotos"])
        return;
    static NSObject *lock;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        lock = [NSObject new];
    });
    @synchronized(lock) {
        if (GSPromoFilterInstalled)
            return;
        GSPromoFilterInstalled = YES;
        for (NSString *name in GSStorageOfferClasses()) {
            Class cls = NSClassFromString(name);
            if (!cls)
                continue;
            if (!GSOverride(cls, @"shouldDisplay", "B16@0:8", (IMP)GSNeverDisplay))
                continue;
            GSOverride(cls, @"shouldDisplayInLimitedAccess", "B16@0:8", (IMP)GSNeverDisplay);
            GSOverride(cls, @"shouldShowForSurfaceType:", "B24@0:8q16",
                       (IMP)GSNeverDisplayOnSurface);
            // Async promos ask through a completion handler whose block type is not
            // public; answering "synchronous" makes the manager use shouldDisplay.
            GSOverride(cls, @"isAsync", "B16@0:8", (IMP)GSNeverDisplay);
            GSHiddenClasses++;
        }
    }
}

BOOL GSPromoFilterInstalledState(void) {
    return GSPromoFilterInstalled;
}
NSDictionary *GSPromoFilterSnapshot(void) {
    return @{
        @"enabled" : @(GSPromoFilterEnabled()),
        @"installed" : @(GSPromoFilterInstalled),
        @"hiddenClasses" : @(GSHiddenClasses),
        @"availableClasses" : @(GSPromoFilterAvailableClasses())
    };
}
