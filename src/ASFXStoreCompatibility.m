// ASFXStoreCompatibility — shared storefront/request helpers used
// by both the hooks (Tweak.m) and the relay (ASFXBootstrapBridge.m):
// historical bag-endpoint rewriting, storefront ID repair/sync
// (device/account setting, never a forced region), request
// preparation, authenticate-request rewriting, and sections/tab
// cleanup. Adapted from upstream AppStoreFix (Victor Lobe, MIT).
#import "ASFXStoreCompatibility.h"
#import "ASFXFileLog.h"

static BOOL ASFXIsHistoricalStoreHost(NSString *host) {
    if ([host isEqualToString:@"ax.init.itunes.apple.com"])
        return YES;
    return [host isEqualToString:@"phobos.apple.com"];
}

static BOOL ASFXIsStoreSessionPath(NSString *path) {
    if ([path length] == 0) {
        return NO;
    }

    return [path rangeOfString:@"/bag.xml" options:NSCaseInsensitiveSearch].location != NSNotFound ||
        [path rangeOfString:@"/WebObjects/MZInit.woa/" options:NSCaseInsensitiveSearch].location != NSNotFound;
}

NSURL *ASFXStoreURLForRequest(NSURL *url) {
    if (url == nil) {
        return nil;
    }

    NSString *host = [[url host] lowercaseString];
    NSString *path = [url path];
    if (!ASFXIsHistoricalStoreHost(host) || !ASFXIsStoreSessionPath(path)) {
        return url;
    }


    NSString *scheme = [[url scheme] lowercaseString];
    if ([scheme isEqualToString:@"http"]) {
        return url;
    }

    NSMutableString *rewritten = [NSMutableString stringWithString:@"https://init.itunes.apple.com"];
    [rewritten appendString:path ?: @"/"];

    NSString *query = [url query];
    if ([query length] != 0) {
        [rewritten appendFormat:@"?%@", query];
    }

    NSURL *result = [NSURL URLWithString:rewritten];
    if (result != nil) {
        ASFXFileLog(@"[iTunesStoreFix7] URL bag endpoint: %@ -> %@", url, result);
        return result;
    }

    return url;
}

static const double ASFXCoreFoundationVersionIOS4 = 550.32;
static const double ASFXCoreFoundationVersionIOS6 = 793.00;


static NSString *ASFXNativeStoreFrontPlatform(void) {
    if (kCFCoreFoundationVersionNumber >= ASFXCoreFoundationVersionIOS6) {
        return @",16";
    }
    if (kCFCoreFoundationVersionNumber >= ASFXCoreFoundationVersionIOS4) {
        return @",2";
    }
    return @",4";
}


NSString *ASFXRepairStoreFront(NSString *storeFront) {
    NSRange platform = [storeFront rangeOfString:@",22"];
    if (platform.location == NSNotFound) {
        return storeFront;
    }

    NSUInteger end = NSMaxRange(platform);
    if (end < [storeFront length] &&
        [[NSCharacterSet decimalDigitCharacterSet] characterIsMember:[storeFront characterAtIndex:end]]) {
        return storeFront;
    }

    return [storeFront stringByReplacingCharactersInRange:platform withString:ASFXNativeStoreFrontPlatform()];
}

// no storefront when signed out results in empty pages, so just use the one from the bag
static NSString *ASFXBagStoreFrontID;

// Port note: @synchronized replaced with NSLock — the Linux toolchain
// cannot resolve __Unwind_Resume for the synchronized cleanup path.
static NSLock *ASFXBagLock(void) {
    static NSLock *lock;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ lock = [[NSLock alloc] init]; });
    return lock;
}

void ASFXRememberBagStoreFront(id value) {
    if ([value isKindOfClass:[NSNumber class]]) {
        value = [value stringValue];
    }
    if (![value isKindOfClass:[NSString class]] || [value length] == 0) {
        return;
    }

    [ASFXBagLock() lock];
    BOOL unchanged = [value isEqualToString:ASFXBagStoreFrontID];
    if (!unchanged) {
        ASFXBagStoreFrontID = [value copy];
    }
    [ASFXBagLock() unlock];
    if (unchanged) {
        return;
    }
    ASFXFileLog(@"[iTunesStoreFix7] default storefront from URL bag: %@", value);
}

NSString *ASFXDefaultStoreFront(void) {
    NSString *storeFrontID;
    [ASFXBagLock() lock];
    storeFrontID = ASFXBagStoreFrontID;
    [ASFXBagLock() unlock];
    return storeFrontID ? [storeFrontID stringByAppendingString:ASFXNativeStoreFrontPlatform()] : nil;
}

// ---------- device storefront sync ----------
// Featured must follow the device/account storefront setting,
// not a forced region. Header resolution: request header ->
// observed (SSAccount/SSDevice/header hooks) -> bag -> nil
// (leave untouched). Country code: storefront-ID map -> bag ->
// locale -> request cc= -> Accept-Language -> nil.
static NSString *ASFXObservedStoreFront;
static NSString *ASFXBagCountryCode;

static NSString *ASFXStoreFrontIDFromValue(NSString *value) {
    if (![value isKindOfClass:[NSString class]])
        return nil;
    NSString *trimmed = [value stringByTrimmingCharactersInSet:
        [NSCharacterSet whitespaceCharacterSet]];
    NSString *token = [[trimmed componentsSeparatedByString:@" "]
        objectAtIndex:0];
    NSRange dash = [token rangeOfString:@"-"];
    NSString *ident = dash.location == NSNotFound ? token
        : [token substringToIndex:dash.location];
    if ([ident length] == 0)
        return nil;
    NSCharacterSet *digits = [NSCharacterSet decimalDigitCharacterSet];
    for (NSUInteger i = 0; i < [ident length]; i++) {
        if (![digits characterIsMember:[ident characterAtIndex:i]])
            return nil;
    }
    return ident;
}

static NSString *ASFXNormalizedStoreFrontHeader(NSString *value) {
    NSString *ident = ASFXStoreFrontIDFromValue(value);
    if (ident == nil)
        return nil;
    NSString *trimmed = [value stringByTrimmingCharactersInSet:
        [NSCharacterSet whitespaceCharacterSet]];
    if ([trimmed rangeOfString:@"-"].location != NSNotFound)
        return ASFXRepairStoreFront(trimmed);
    // Bare ID (bag/account): platform suffix as seen on device logs.
    return [NSString stringWithFormat:@"%@-9,21 t:native", ident];
}

void ASFXRememberObservedStoreFront(NSString *value) {
    NSString *normalized = ASFXNormalizedStoreFrontHeader(value);
    if (normalized == nil)
        return;
    [ASFXBagLock() lock];
    BOOL unchanged = [normalized isEqualToString:ASFXObservedStoreFront];
    if (!unchanged)
        ASFXObservedStoreFront = [normalized copy];
    [ASFXBagLock() unlock];
    if (!unchanged)
        ASFXFileLog(@"[iTunesStoreFix7] observed device storefront: %@", normalized);
}

void ASFXRememberBagCountryCode(id value) {
    if (![value isKindOfClass:[NSString class]] || [value length] != 2)
        return;
    NSString *cc = [value lowercaseString];
    [ASFXBagLock() lock];
    BOOL unchanged = [cc isEqualToString:ASFXBagCountryCode];
    if (!unchanged)
        ASFXBagCountryCode = [cc copy];
    [ASFXBagLock() unlock];
    if (!unchanged)
        ASFXFileLog(@"[iTunesStoreFix7] bag country code: %@", cc);
}

NSString *ASFXResolvedStoreFrontHeader(NSURLRequest *request, NSString **sourceOut) {
    NSString *header = ASFXNormalizedStoreFrontHeader(
        [request valueForHTTPHeaderField:@"X-Apple-Store-Front"]);
    if (header != nil) {
        if (sourceOut) *sourceOut = @"request";
        return header;
    }
    [ASFXBagLock() lock];
    header = ASFXObservedStoreFront;
    [ASFXBagLock() unlock];
    if (header != nil) {
        if (sourceOut) *sourceOut = @"observed";
        return header;
    }
    NSString *bagID;
    [ASFXBagLock() lock];
    bagID = ASFXBagStoreFrontID;
    [ASFXBagLock() unlock];
    header = ASFXNormalizedStoreFrontHeader(bagID);
    if (header != nil) {
        if (sourceOut) *sourceOut = @"bag";
        return header;
    }
    if (sourceOut) *sourceOut = @"none";
    return nil;
}

static NSString *ASFXCountryCodeForStoreFrontID(NSString *ident) {
    // Only well-known IDs; unknown IDs fall through to locale/request.
    static NSDictionary *map;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        map = @{
            @"143441": @"us", @"143442": @"fr", @"143443": @"de",
            @"143444": @"gb", @"143445": @"at", @"143446": @"ie",
            @"143447": @"fi", @"143448": @"be", @"143450": @"it",
            @"143452": @"nl", @"143453": @"ch", @"143454": @"es",
            @"143455": @"ca", @"143460": @"au", @"143462": @"jp",
            @"143463": @"hk", @"143464": @"sg", @"143465": @"cn",
            @"143466": @"kr", @"143467": @"in", @"143468": @"mx",
            @"143470": @"nz", @"143471": @"tw", @"143503": @"br",
        };
    });
    return [map objectForKey:ident];
}

NSString *ASFXResolvedCountryCode(NSURLRequest *request, NSString *header,
                                  NSString **sourceOut) {
    NSString *cc = ASFXCountryCodeForStoreFrontID(
        ASFXStoreFrontIDFromValue(header));
    if (cc != nil) {
        if (sourceOut) *sourceOut = @"storefront-id";
        return cc;
    }
    [ASFXBagLock() lock];
    cc = ASFXBagCountryCode;
    [ASFXBagLock() unlock];
    if (cc != nil) {
        if (sourceOut) *sourceOut = @"bag";
        return cc;
    }
    cc = [[NSLocale currentLocale] objectForKey:NSLocaleCountryCode];
    if ([cc length] == 2) {
        if (sourceOut) *sourceOut = @"locale";
        return [cc lowercaseString];
    }
    NSString *query = [[request URL] query];
    for (NSString *pair in [query componentsSeparatedByString:@"&"]) {
        if ([pair hasPrefix:@"cc="] && [pair length] == 5) {
            if (sourceOut) *sourceOut = @"request-cc";
            return [[pair substringFromIndex:3] lowercaseString];
        }
    }
    NSString *lang = [request valueForHTTPHeaderField:@"Accept-Language"];
    NSRange dash = [lang rangeOfString:@"-"];
    if (dash.location != NSNotFound && [lang length] >= dash.location + 3) {
        cc = [lang substringWithRange:NSMakeRange(dash.location + 1, 2)];
        if (sourceOut) *sourceOut = @"accept-language";
        return [cc lowercaseString];
    }
    if (sourceOut) *sourceOut = @"none";
    return nil;
}

NSURL *ASFXURLWithCountryCode(NSURL *url, NSString *cc) {
    if (url == nil || [cc length] != 2)
        return url;
    NSString *absolute = [url absoluteString];
    NSRange ccRange = [absolute rangeOfString:@"cc="];
    NSString *fixed;
    if (ccRange.location != NSNotFound &&
        [absolute length] >= NSMaxRange(ccRange) + 2) {
        fixed = [absolute stringByReplacingCharactersInRange:
            NSMakeRange(NSMaxRange(ccRange), 2) withString:cc];
    } else {
        fixed = [absolute stringByAppendingString:
            ([absolute rangeOfString:@"?"].location == NSNotFound
                ? [@"?cc=" stringByAppendingString:cc]
                : [@"&cc=" stringByAppendingString:cc])];
    }
    return [NSURL URLWithString:fixed] ?: url;
}


NSMutableURLRequest *ASFXPrepareStoreRequest(NSMutableURLRequest *request) {
    if (![request isKindOfClass:[NSMutableURLRequest class]]) {
        return request;
    }

    NSString *requestStoreFront = [request valueForHTTPHeaderField:@"X-Apple-Store-Front"];
    NSString *repairedStoreFront = ASFXRepairStoreFront(requestStoreFront);
    if (requestStoreFront != nil && ![repairedStoreFront isEqualToString:requestStoreFront]) {
        [request setValue:repairedStoreFront forHTTPHeaderField:@"X-Apple-Store-Front"];
    }

    NSURL *url = [request URL];
    NSString *absolute = [url absoluteString];
    // App Store Enter-search omits clientApplication and the
    // server answers Search_NoResults; append it. Hint-tap
    // search already carries it / uses a different URL.
    if (([absolute rangeOfString:@"/WebObjects/MZStore.woa/wa/search"].location != NSNotFound ||
         [absolute rangeOfString:@"/WebObjects/MZSearch.woa/wa/search"].location != NSNotFound) &&
        [absolute rangeOfString:@"media=software"].location != NSNotFound &&
        [absolute rangeOfString:@"clientApplication="].location == NSNotFound) {
        NSString *fixed = [absolute stringByAppendingString:@"&clientApplication=Software"];
        NSURL *fixedURL = [NSURL URLWithString:fixed];
        if (fixedURL != nil) {
            [request setURL:fixedURL];
            ASFXFileLog(@"[iTunesStoreFix7] search clientApplication appended: %@ -> %@", url, fixedURL);
            url = fixedURL;
            absolute = fixed;
        }
    }
    if ([absolute rangeOfString:@"/WebObjects/MZStore.woa/wa/search"].location != NSNotFound) {
        NSString *rewritten = [absolute stringByReplacingOccurrencesOfString:@"MZStore.woa"
                                                                    withString:@"MZSearch.woa"];
        NSString *storeFront = [request valueForHTTPHeaderField:@"X-Apple-Store-Front"];
        if ([storeFront hasSuffix:@",4"]) {
            storeFront = [storeFront stringByReplacingOccurrencesOfString:@",4" withString:@",2"];
            [request setValue:storeFront forHTTPHeaderField:@"X-Apple-Store-Front"];
            if ([rewritten rangeOfString:@"submit=edit&clientApplication=Software"].location != NSNotFound &&
                [rewritten rangeOfString:@"media=software"].location == NSNotFound) {
                rewritten = [rewritten stringByAppendingString:@"&media=software"];
            }
        }

        NSURL *searchURL = [NSURL URLWithString:rewritten];
        if (searchURL != nil) {
            [request setURL:searchURL];
            ASFXFileLog(@"[iTunesStoreFix7] search endpoint rewritten: %@ -> %@", url, searchURL);
        }
    } else if ([absolute rangeOfString:@"/WebObjects/MZBuy.woa/wa/buyProduct"].location != NSNotFound &&
               [[request HTTPMethod] isEqualToString:@"POST"] &&
               [request valueForHTTPHeaderField:@"Content-Type"] == nil) {
        [request setValue:@"application/x-www-form-urlencoded" forHTTPHeaderField:@"Content-Type"];
    }

    // 6.1+ adds the signature later, so only rewrite the old (6.0 and older) requests here
    NSString *contentType = [request valueForHTTPHeaderField:@"Content-Type"];
    if ([[request HTTPMethod] isEqualToString:@"GET"] || [contentType hasPrefix:@"multipart/form-data"]) {
        return ASFXRewriteAuthenticateRequest(request);
    }
    return request;
}

static NSString *ASFXFormDecode(NSString *str) {
    str = [str stringByReplacingOccurrencesOfString:@"+" withString:@" "];
    NSString *decoded = [str stringByReplacingPercentEscapesUsingEncoding:NSUTF8StringEncoding];
    return decoded ?: str;
}

static NSData *ASFXPlistDataFromQuery(NSString *query) {
    NSMutableDictionary *dict = [NSMutableDictionary dictionary];
    for (NSString *pair in [query componentsSeparatedByString:@"&"]) {
        if ([pair length] == 0) continue;
        NSRange eq = [pair rangeOfString:@"="];
        NSString *k = (eq.location == NSNotFound) ? pair : [pair substringToIndex:eq.location];
        NSString *v = (eq.location == NSNotFound) ? @"" : [pair substringFromIndex:NSMaxRange(eq)];
        k = ASFXFormDecode(k);
        v = ASFXFormDecode(v);
        if ([k length] != 0) [dict setObject:v forKey:k];
    }
    NSString *error = nil;
    return [NSPropertyListSerialization dataFromPropertyList:dict format:NSPropertyListXMLFormat_v1_0 errorDescription:&error];
}


static NSData *ASFXPlistDataFromMultipart(NSData *body, NSString *contentType) {
    NSRange boundaryRange = [contentType rangeOfString:@"boundary="];
    if (boundaryRange.location == NSNotFound) {
        return nil;
    }

    NSString *boundary = [contentType substringFromIndex:NSMaxRange(boundaryRange)];
    boundary = [boundary stringByTrimmingCharactersInSet:[NSCharacterSet characterSetWithCharactersInString:@"\" "]];
    NSString *text = [[NSString alloc] initWithData:body encoding:NSUTF8StringEncoding];
    if ([boundary length] == 0 || text == nil) {
        return nil;
    }

    NSMutableDictionary *dict = [NSMutableDictionary dictionary];
    NSString *separator = [@"--" stringByAppendingString:boundary];
    for (NSString *part in [text componentsSeparatedByString:separator]) {
        NSRange headerEnd = [part rangeOfString:@"\r\n\r\n"];
        NSRange nameStart = [part rangeOfString:@"name=\""];
        if (headerEnd.location == NSNotFound || nameStart.location == NSNotFound || nameStart.location > headerEnd.location) {
            continue;
        }

        NSUInteger start = NSMaxRange(nameStart);
        NSRange nameEnd = [part rangeOfString:@"\"" options:0 range:NSMakeRange(start, headerEnd.location - start)];
        if (nameEnd.location == NSNotFound) {
            continue;
        }

        NSString *name = [part substringWithRange:NSMakeRange(start, nameEnd.location - start)];
        NSString *value = [part substringFromIndex:NSMaxRange(headerEnd)];
        if ([value hasSuffix:@"\r\n"]) {
            value = [value substringToIndex:[value length] - 2];
        }
        if ([name length] != 0) {
            [dict setObject:value forKey:name];
        }
    }
    if ([dict count] == 0) {
        return nil;
    }

    NSString *error = nil;
    return [NSPropertyListSerialization dataFromPropertyList:dict format:NSPropertyListXMLFormat_v1_0 errorDescription:&error];
}

// Login-relay support adapted from AppStoreFix 3.2/3.3 by
// Victor Lobe (MIT), incl. Pod's relay idea: remember the
// original authenticate request so the relay can alternate
// endpoints, and give login up to 90s of retries.
static NSString *const ASFXOriginalLoginKey =
    @"com.muse.isx7patcher.original-login";

NSURLRequest *ASFXOriginalAuthenticateRequest(NSURLRequest *request) {
    NSDictionary *original =
        [NSURLProtocol propertyForKey:ASFXOriginalLoginKey inRequest:request];
    NSURL *url = [NSURL URLWithString:[original objectForKey:@"url"] ?: @""];
    if ([[url host] length] == 0) return nil;
    NSString *path = [url path];
    if (![path hasSuffix:@"/"]) path = [path stringByAppendingString:@"/"];
    NSMutableString *absolute = [NSMutableString stringWithFormat:
        @"%@://%@%@", [url scheme], [url host], path];
    if ([url query] != nil) [absolute appendFormat:@"?%@", [url query]];
    NSMutableURLRequest *login = [request mutableCopy];
    [login setURL:[NSURL URLWithString:absolute]];
    [login setHTTPMethod:[original objectForKey:@"method"]];
    [login setValue:[original objectForKey:@"type"]
        forHTTPHeaderField:@"Content-Type"];
    [login setHTTPBody:[original objectForKey:@"body"]];
    [login setValue:nil forHTTPHeaderField:@"X-Apple-ActionSignature"];
    return login;
}

NSMutableURLRequest *ASFXRewriteAuthenticateRequest(NSMutableURLRequest *request) {
    if (![request isKindOfClass:[NSMutableURLRequest class]]) return request;
    NSURL *url = [request URL];
    // Guard: data: URLs have a nil path; nil rangeOfString:
    // returns location 0 (not NSNotFound) and false-matched
    // authenticate, rewriting artwork to auth (beta2 bug).
    NSString *scheme = [[url scheme] lowercaseString];
    if (![scheme isEqualToString:@"http"] &&
        ![scheme isEqualToString:@"https"]) return request;
    if ([url path] == nil) return request;
    if ([[url path] rangeOfString:@"/WebObjects/MZFinance.woa/wa/authenticate"].location == NSNotFound) return request;
    if ([request timeoutInterval] < 90.0) [request setTimeoutInterval:90.0];
    if ([request valueForHTTPHeaderField:@"X-Apple-ActionSignature"] != nil) return request;
    NSMutableDictionary *original = [NSMutableDictionary dictionary];
    [original setValue:[[request URL] absoluteString] forKey:@"url"];
    [original setValue:[request HTTPMethod] forKey:@"method"];
    [original setValue:[request valueForHTTPHeaderField:@"Content-Type"]
                forKey:@"type"];
    [original setValue:[request HTTPBody] forKey:@"body"];
    [NSURLProtocol setProperty:original forKey:ASFXOriginalLoginKey
                     inRequest:request];
    NSString *method = [request HTTPMethod];
    NSString *query = [url query];
    NSString *contentType = [request valueForHTTPHeaderField:@"Content-Type"];
    [request setURL:[NSURL URLWithString:@"https://auth.itunes.apple.com/auth/v1/native/fast"]];
    if ([method isEqualToString:@"GET"]) {
        [request setHTTPMethod:@"POST"];
        [request setValue:@"application/x-www-form-urlencoded" forHTTPHeaderField:@"Content-Type"];
        [request setHTTPBody:ASFXPlistDataFromQuery(query)];
    } else if ([contentType hasPrefix:@"multipart/form-data"]) {
        NSData *plist = ASFXPlistDataFromMultipart([request HTTPBody], contentType);
        if (plist != nil) {
            [request setValue:@"application/x-www-form-urlencoded" forHTTPHeaderField:@"Content-Type"];
            [request setHTTPBody:plist];
        }
    }
    ASFXFileLog(@"[iTunesStoreFix7] authenticate rewritten to %@ (method=%@ bodyLen=%lu)", [request URL], [request HTTPMethod], (unsigned long)[[request HTTPBody] length]);
    return request;
}

static NSArray *ASFXSectionIdentifiers(NSDictionary *dictionary) {
    id tabs = [dictionary objectForKey:@"tabs"];
    if ([tabs isKindOfClass:[NSDictionary class]]) {
        return ASFXSectionIdentifiers(tabs);
    }
    if (![tabs isKindOfClass:[NSArray class]]) {
        return nil;
    }

    NSMutableArray *identifiers = [NSMutableArray array];
    for (id tab in tabs) {
        id identifier = [tab isKindOfClass:[NSDictionary class]] ? [tab objectForKey:@"canonical-name"] : nil;
        if ([identifier isKindOfClass:[NSString class]]) {
            [identifiers addObject:identifier];
        }
    }
    return identifiers;
}


static void ASFXResetStaleTabOrdering(NSDictionary *dictionary) {
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    NSArray *ordering = [defaults arrayForKey:@"SURootSections"];
    NSArray *identifiers = ASFXSectionIdentifiers(dictionary);
    if (ordering == nil || [identifiers count] == 0 || [ordering isEqualToArray:identifiers]) {
        return;
    }
    if (![ordering containsObject:@"genius"] && ![identifiers containsObject:@"genius"]) {
        return;
    }

    [defaults removeObjectForKey:@"SURootSections"];
    [defaults synchronize];
    ASFXFileLog(@"[iTunesStoreFix7] tab ordering reset: %@ -> %@",
          [ordering componentsJoinedByString:@","], [identifiers componentsJoinedByString:@","]);
}


NSDictionary *ASFXPrepareStoreSectionsDictionary(NSDictionary *dictionary) {
    if (![dictionary isKindOfClass:[NSDictionary class]]) {
        return dictionary;
    }
    // Only the stale tab-ordering reset remains here: a saved
    // ordering that disagrees with the server tabs (Genius era)
    // leaves the tab bar broken, so drop it and let it rebuild.
    ASFXResetStaleTabOrdering(dictionary);
    return dictionary;
}

static BOOL ASFXDictionaryLooksLikeStoreBag(NSDictionary *dictionary) {
    if (dictionary == nil) {
        return NO;
    }

    NSArray *markers = @[
        @"certs",
        @"protocols",
        @"urls",
        @"storefront",
        @"storefront-version",
        @"country-code"
    ];
    for (NSString *key in markers) {
        if ([dictionary objectForKey:key] != nil) {
            return YES;
        }
    }
    
    return NO;
}

BOOL ASFXLooksLikeStoreURLBagData(id data) {
    if ([data isKindOfClass:[NSDictionary class]]) {
        return ASFXDictionaryLooksLikeStoreBag((NSDictionary *)data);
    }

    if (![data isKindOfClass:[NSData class]]) {
        return NO;
    }

    NSData *bytes = (NSData *)data;
    if (!bytes.length) {
        return NO;
    }

    NSString *error = nil;
    id propertyList = [NSPropertyListSerialization propertyListFromData:bytes
                                                         mutabilityOption:NSPropertyListImmutable
                                                                   format:NULL
                                                         errorDescription:&error];
    if ([propertyList isKindOfClass:[NSDictionary class]] && ASFXDictionaryLooksLikeStoreBag(propertyList)) {
        return YES;
    }
    

    NSString *text = [[NSString alloc] initWithData:bytes encoding:NSUTF8StringEncoding];
    BOOL hasAppleURL = [text rangeOfString:@"itunes.apple.com"
                                   options:NSCaseInsensitiveSearch].location != NSNotFound;
    BOOL hasBagField = [text rangeOfString:@"storefront"
                                   options:NSCaseInsensitiveSearch].location != NSNotFound ||
                       [text rangeOfString:@"certs"
                                   options:NSCaseInsensitiveSearch].location != NSNotFound;
    if (hasAppleURL && hasBagField) {
        return YES;
    }

    return NO;
}
