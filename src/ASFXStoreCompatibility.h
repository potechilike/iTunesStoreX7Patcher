#import <Foundation/Foundation.h>

// Shared storefront/request helpers (see ASFXStoreCompatibility.m).
// ASFX = AppStoreFix, the upstream project this was adapted from.

// Historical bag/session endpoints -> modern init host.
FOUNDATION_EXPORT NSURL *ASFXStoreURLForRequest(NSURL *url);

// Storefront ID repair + remembered fallbacks (bag / observed).
FOUNDATION_EXPORT NSString *ASFXRepairStoreFront(NSString *storeFront);
FOUNDATION_EXPORT void ASFXRememberBagStoreFront(id value);
FOUNDATION_EXPORT NSString *ASFXDefaultStoreFront(void);

// Device storefront sync (no forced region): remember what the
// system/account reports, then resolve header + country code for a
// request. sourceOut (optional) names where the value came from,
// for logging.
FOUNDATION_EXPORT void ASFXRememberObservedStoreFront(NSString *value);
FOUNDATION_EXPORT void ASFXRememberBagCountryCode(id value);
FOUNDATION_EXPORT NSString *ASFXResolvedStoreFrontHeader(NSURLRequest *request, NSString **sourceOut);
FOUNDATION_EXPORT NSString *ASFXResolvedCountryCode(NSURLRequest *request, NSString *header, NSString **sourceOut);
FOUNDATION_EXPORT NSURL *ASFXURLWithCountryCode(NSURL *url, NSString *cc);

// Request/sections preparation and bag-data detection.
FOUNDATION_EXPORT NSMutableURLRequest *ASFXPrepareStoreRequest(NSMutableURLRequest *request);
FOUNDATION_EXPORT NSDictionary *ASFXPrepareStoreSectionsDictionary(NSDictionary *dictionary);
FOUNDATION_EXPORT BOOL ASFXLooksLikeStoreURLBagData(id data);
FOUNDATION_EXPORT NSMutableURLRequest *ASFXRewriteAuthenticateRequest(NSMutableURLRequest *request);
FOUNDATION_EXPORT NSURLRequest *ASFXOriginalAuthenticateRequest(NSURLRequest *request);
