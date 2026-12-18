#import <Foundation/Foundation.h>

FOUNDATION_EXPORT NSURL *ASFXStoreURLForRequest(NSURL *url);
FOUNDATION_EXPORT NSString *ASFXRepairStoreFront(NSString *storeFront);
FOUNDATION_EXPORT void ASFXRememberBagStoreFront(id value);
FOUNDATION_EXPORT NSString *ASFXDefaultStoreFront(void);
// v2.1.1-alpha3: device storefront sync (no forced region).
FOUNDATION_EXPORT void ASFXRememberObservedStoreFront(NSString *value);
FOUNDATION_EXPORT void ASFXRememberBagCountryCode(id value);
FOUNDATION_EXPORT NSString *ASFXResolvedStoreFrontHeader(NSURLRequest *request, NSString **sourceOut);
FOUNDATION_EXPORT NSString *ASFXResolvedCountryCode(NSURLRequest *request, NSString *header, NSString **sourceOut);
FOUNDATION_EXPORT NSURL *ASFXURLWithCountryCode(NSURL *url, NSString *cc);
FOUNDATION_EXPORT NSMutableURLRequest *ASFXPrepareStoreRequest(NSMutableURLRequest *request);
FOUNDATION_EXPORT NSDictionary *ASFXPrepareStoreSectionsDictionary(NSDictionary *dictionary);
FOUNDATION_EXPORT BOOL ASFXLooksLikeStoreURLBagData(id data);
FOUNDATION_EXPORT NSMutableURLRequest *ASFXRewriteAuthenticateRequest(NSMutableURLRequest *request);
