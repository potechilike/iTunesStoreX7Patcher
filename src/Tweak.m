// iTunesStoreFix7 — prototype iOS 7 port of AppStoreFix (Victor Lobe, MIT).
// v0.24.0 and earlier: iTunes Store only (MobileStore + itunesstored),
// coexisting with iTunesStoreX7 on the App Store side.
// v0.24.0: bag synthesis fallback for storefront/search keys
// (see ASFXSynthesizedBagURLs); verbose url-log enabled.
//
// Upstream uses Logos %hook. Here every hook is installed manually with
// objc_getClass + class_getInstanceMethod guards: if iOS 7 renamed or
// removed a class/method, that hook is skipped (and logged) instead of
// crashing the host app. Check the log for "[iTunesStoreFix7] hook ..."
// lines to see what actually installed.

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import "ASFXFileLog.h"
#import <Security/Security.h>
#import <Security/SecureTransport.h>
#import <objc/runtime.h>
#import <dlfcn.h>
#import <substrate.h>
#import "ASFXBootstrapBridge.h"
#import "ASFXStoreCompatibility.h"


// ---------- v0.22.0 verbose URL logging (diagnostic) ----------
#ifdef ASFX_VERBOSE_URL_LOG
static NSString *ASFXTrunc(id value) {
    NSString *text = value ? [value description] : @"(null)";
    if ([text length] > 300)
        text = [[text substringToIndex:300] stringByAppendingString:@"...<truncated>"];
    return text;
}
#define ASFX_VLOG(...) ASFXFileLog(__VA_ARGS__)
#else
static NSString *ASFXTrunc(id value) {
    NSString *text = value ? [value description] : @"(null)";
    if ([text length] > 300)
        text = [[text substringToIndex:300] stringByAppendingString:@"...<truncated>"];
    return text;
}
#define ASFX_VLOG(...) do {} while (0)
#endif

// ---------- TLS 1.0-1.2 constraint (from upstream Tweak.x) ----------

static OSStatus (*OrigSSLHandshake)(SSLContextRef context);

static OSStatus HookSSLHandshake(SSLContextRef context) {
    SSLSetProtocolVersionMin(context, kTLSProtocol1);
    SSLSetProtocolVersionMax(context, kTLSProtocol12);
    OSStatus status = OrigSSLHandshake(context);
    if (status != noErr && status != errSSLWouldBlock &&
        status != errSSLServerAuthCompleted) {
        char peer[256]; // no {0}: armv7 link lacks _memset in this toolchain
        size_t peerLength = sizeof(peer) - 1;
        if (SSLGetPeerDomainName(context, peer, &peerLength) != noErr)
            peerLength = 0;
        peer[peerLength] = '\0';
        ASFXFileLog(@"[iTunesStoreFix7] SecureTransport failed host=%s status=%d",
              peer, (int)status);
    }
    return status;
}

// ---------- final request rewrite (from upstream Tweak.x) ----------

static NSURLRequest *FinalRewrite(NSURLRequest *request) {
    NSString *absolute = [[request URL] absoluteString];
    // v2.1.1-alpha3: Featured syncs with device/account storefront
    // (alpha2 forced JP). Resolve header/cc from request -> observed
    // -> bag -> locale; if unknown, leave the request untouched.
    if ([absolute rangeOfString:@"/wa/storeFront"].location != NSNotFound ||
        [absolute rangeOfString:@"/wa/pandaStoreFront"].location != NSNotFound ||
        [absolute rangeOfString:@"/wa/viewGrouping"].location != NSNotFound ||
        [absolute rangeOfString:@"/wa/viewRoom"].location != NSNotFound ||
        [absolute rangeOfString:@"/wa/viewMultiRoom"].location != NSNotFound ||
        [absolute rangeOfString:@"/wa/viewGenre"].location != NSNotFound ||
        [absolute rangeOfString:@"/wa/viewFeature"].location != NSNotFound ||
        [absolute rangeOfString:@"/wa/viewTop"].location != NSNotFound) {
        NSString *headerSource = nil, *ccSource = nil;
        NSString *header = ASFXResolvedStoreFrontHeader(request, &headerSource);
        NSString *cc = ASFXResolvedCountryCode(request, header, &ccSource);
        if (header == nil && cc == nil)
            return request;
        NSMutableURLRequest *newReq = [request mutableCopy];
        if (header != nil)
            [newReq setValue:header forHTTPHeaderField:@"X-Apple-Store-Front"];
        if (cc != nil)
            [newReq setURL:ASFXURLWithCountryCode([newReq URL], cc)];
        ASFXFileLog(@"[iTunesStoreFix7] featured storefront synced (FinalRewrite): %@ header=%@ (%@) cc=%@ (%@)",
                    [newReq URL], header ?: @"(unchanged)", headerSource,
                    cc ?: @"(unchanged)", ccSource);
        return newReq;
    }
    // alpha2: App Store Enter-search (SSVLoadURLOperation path, bypasses
    // ISStoreURLOperation) lacks clientApplication -> Search_NoResults.
    if (([absolute rangeOfString:@"/WebObjects/MZStore.woa/wa/search"].location != NSNotFound ||
         [absolute rangeOfString:@"/WebObjects/MZSearch.woa/wa/search"].location != NSNotFound) &&
        [absolute rangeOfString:@"media=software"].location != NSNotFound &&
        [absolute rangeOfString:@"clientApplication="].location == NSNotFound) {
        NSMutableURLRequest *newReq = [request mutableCopy];
        [newReq setURL:[NSURL URLWithString:
            [absolute stringByAppendingString:@"&clientApplication=Software"]]];
        ASFXFileLog(@"[iTunesStoreFix7] search clientApplication appended (FinalRewrite): %@ -> %@",
              [request URL], [newReq URL]);
        return newReq;
    }
    if ([absolute hasPrefix:@"https://buy.itunes.apple.com/WebObjects/MZFinance.woa/wa/freeProductCodeWizard"]) {
        NSMutableURLRequest *newReq = [request mutableCopy];
        [newReq setValue:@"iTunes/12.6.2 (Macintosh; OS X 10.9.5) AppleWebKit/625.2.8.11.9.1"
              forHTTPHeaderField:@"User-Agent"];
        return newReq;
    }
    if ([[[request URL] path] rangeOfString:@"/WebObjects/MZFinance.woa/wa/authenticate"].location == NSNotFound)
        return request;
    return ASFXRewriteAuthenticateRequest([request mutableCopy]);
}

// ---------- ISURLBag ----------

// v0.23.0: on iOS 7 the loaded bag returns nil for the storefront root
// keys even though the server bag.xml (ix=5, os=6/7, verified
// 2026-12-18) contains them. Upstream AppStoreFix does not synthesize
// these; on iOS 6 the bag values come through. Synthesize the exact
// server values as a fallback when the original returns nil.
static NSDictionary *ASFXSynthesizedBagURLs(void) {
    static NSDictionary *urls;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        urls = @{
            @"music": @"https://itunes.apple.com/WebObjects/MZStore.woa/wa/viewMusicMain",
            @"apps": @"https://itunes.apple.com/WebObjects/MZStore.woa/wa/viewAppsMain",
            @"podcasts": @"https://itunes.apple.com/WebObjects/MZStore.woa/wa/viewGrouping?cc=jp&id=1027",
            @"movies": @"https://itunes.apple.com/WebObjects/MZStore.woa/wa/viewMoviesMain",
            @"ringtones": @"https://itunes.apple.com/WebObjects/MZStore.woa/wa/viewRingtones",
            @"audiobooks": @"https://itunes.apple.com/WebObjects/MZStore.woa/wa/viewAudiobooksMain",
            @"itunes-u": @"https://itunes.apple.com/jp/genre/itunes-u/id40000000?mt=10",
            @"music-videos": @"https://itunes.apple.com/WebObjects/MZStore.woa/wa/viewMusicVideosMain?cc=jp",
            // v0.24.0: search keys (exact server bag values, ix=5
            // os=6/7 JP verified 2026-12-18; device log showed
            // urlForKey:p2-music-search / p2-music-searchHints nil).
            @"p2-music-search": @"https://search.itunes.apple.com/WebObjects/MZStore.woa/wa/search?clientApplication=WiFi-Music",
            @"p2-music-searchHints": @"https://search.itunes.apple.com/WebObjects/MZSearchHints.woa/wa/hints?clientApplication=WiFi-Music",
            @"p2-podcasts-search": @"https://search.itunes.apple.com/WebObjects/MZStore.woa/wa/search?clientApplication=Podcasts&media=podcast",
            @"p2-podcasts-searchHints": @"https://search.itunes.apple.com/WebObjects/MZSearchHints.woa/wa/hints?clientApplication=Podcasts&media=podcast",
            @"search": @"https://search.itunes.apple.com/WebObjects/MZStore.woa/wa/search?clientApplication=Software",
            @"searchHints": @"https://search.itunes.apple.com/WebObjects/MZSearchHints.woa/wa/hints?clientApplication=Software",
            @"advancedSearch": @"https://search.itunes.apple.com/WebObjects/MZSearch.woa/wa/advancedSearch?cc=jp",
            @"trending-searches": @"https://search.itunes.apple.com/WebObjects/MZSearchHints.woa/wa/trends",
            // v2.0.0-alpha1: App Store (panda) keys, exact server bag
            // values re-verified 2026-12-18 (ix=5 os=7 JP). App Store
            // search + Near Me (nearby-apps) diagnostic/fix attempt.
            @"p2-panda-search": @"https://search.itunes.apple.com/WebObjects/MZStore.woa/wa/search?clientApplication=Software&media=software",
            @"p2-panda-searchHints": @"https://search.itunes.apple.com/WebObjects/MZSearchHints.woa/wa/hints?clientApplication=Software&media=software",
            @"p2-book-search": @"https://search.itunes.apple.com/WebObjects/MZStore.woa/wa/search?clientApplication=eBooks&media=ebook",
            @"p2-book-searchHints": @"https://search.itunes.apple.com/WebObjects/MZSearchHints.woa/wa/hints?clientApplication=eBooks&media=ebook",
            @"p2-itunesu-search": @"https://search.itunes.apple.com/WebObjects/MZStore.woa/wa/search?clientApplication=iTunesU&media=iTunesU",
            @"p2-itunesu-searchHints": @"https://search.itunes.apple.com/WebObjects/MZSearchHints.woa/wa/hints?clientApplication=iTunesU&media=iTunesU",
            @"ios-search": @"https://search.itunes.apple.com/WebObjects/MZSearch.woa/wa/search?clientApplication=Software", // alpha2: without clientApplication server returns Search_NoResults (325B); with it, full results (verified 2026-12-18)
            @"searchApi": @"https://search.itunes.apple.com/WebObjects/MZSearch.woa/wa/searchApi",
            @"map-apps-search": @"https://search.itunes.apple.com/WebObjects/MZStore.woa/wa/search?clientApplication=Software",
            @"podcast-search-landing": @"https://itunes.apple.com/WebObjects/MZStore.woa/wa/viewGrouping?cc=jp&id=186662",
            @"nearby-apps": @"https://itunes.apple.com/WebObjects/MZStore.woa/wa/nearbyApps",
            @"p2-panda-appRecommendations": @"https://myapp.itunes.apple.com/WebObjects/MZAppPersonalizer.woa/wa/appRecommendations?mt=8",
            @"p2-panda-genres": @"https://itunes.apple.com/WebObjects/MZStore.woa/wa/viewFeaturedSoftwareCategories",
            @"p2-panda-storefront": @"https://itunes.apple.com/WebObjects/MZStore.woa/wa/pandaStoreFront",
            @"p2-panda-top-charts": @"https://itunes.apple.com/WebObjects/MZStore.woa/wa/viewTop?genreId=36",
            @"p2-panda-top-fifty": @"https://itunes.apple.com/WebObjects/MZStore.woa/wa/viewTopFifty?genreId=36",
            @"p2-panda-updates": @"https://itunes.apple.com/WebObjects/MZStore.woa/wa/viewPandaUpdates",
            // v2.1.0-alpha2: wishlist (exact server bag values, ix=5
            // os=7 JP verified 2026-12-18). Native App Store wishlist
            // failed with no request logged, consistent with nil bag URL.
            @"viewWishlistBaseUrl": @"https://se-edge.itunes.apple.com/WebObjects/MZStoreElements.woa/wa/viewWishlist?cc=jp",
            @"addToWishlistBaseUrl": @"https://se.itunes.apple.com/WebObjects/MZStoreElements.woa/wa/addToWishlist",
            @"addItemsToWishlistBaseUrl": @"https://se.itunes.apple.com/WebObjects/MZStoreElements.woa/wa/addAllToWishlist",
            @"removeFromWishlistBaseUrl": @"https://se.itunes.apple.com/WebObjects/MZStoreElements.woa/wa/removeFromWishlist",
            // v2.1.0-alpha3: alias spellings seen in overlay constants.
            @"viewWishlistUrl": @"https://se-edge.itunes.apple.com/WebObjects/MZStoreElements.woa/wa/viewWishlist?cc=jp",
            @"addToWishListBaseUrl": @"https://se.itunes.apple.com/WebObjects/MZStoreElements.woa/wa/addToWishlist",
        };
    });
    return urls;
}

static id ASFXSynthesizedBagValue(NSString *key) {
    NSString *url = [ASFXSynthesizedBagURLs() objectForKey:key];
    if (url != nil) return url;
    if ([key isEqualToString:@"mobile-tab-bars"]) {
        // Exact structure from server bag.xml (JP storefront, suffix ,21).
        return @{
            @"WiFi-Music": @{@"url": @"https://itunes.apple.com/WebObjects/MZStore.woa/wa/footerSections?app=wifi", @"version": @"20140108-143462-9,21"},
            @"Software": @{@"url": @"https://itunes.apple.com/WebObjects/MZStore.woa/wa/footerSections?app=app", @"version": @"20140108-143462-9,21"},
            @"eBooks": @{@"url": @"https://itunes.apple.com/WebObjects/MZStore.woa/wa/footerSections?app=eBooks", @"version": @"20140108-143462-9,21"},
            @"iTunesU": @{@"url": @"https://itunes.apple.com/WebObjects/MZStore.woa/wa/footerSections?app=iTunesU", @"version": @"20140108-143462-9,21"},
            @"Podcasts": @{@"url": @"https://itunes.apple.com/WebObjects/MZStore.woa/wa/footerSections?app=Podcasts", @"version": @"20140108-143462-9,21"},
        };
    }

    if ([key isEqualToString:@"p2-client-options"]) {
        // Exact server bag value (ix=5 os=7 JP, verified 2026-12-18);
        // requested 244x returning nil in device log. All
        // origin-access-whitelist entries share the same host list.
        NSArray *hosts = @[@"r.mzstatic.com", @"s.mzstatic.com", @"a4.mzstatic.com", @"a3.mzstatic.com", @"a2.mzstatic.com", @"is2-ssl.mzstatic.com", @"is3-ssl.mzstatic.com", @"a1.mzstatic.com", @"is1-ssl.mzstatic.com", @"is4-ssl.mzstatic.com", @"a5.mzstatic.com", @"is5-ssl.mzstatic.com", @"hdr.dbo.sa.zain.com", @"itunesgw.emome.net", @"login2.fetnet.net", @"acbgw.taiwanmobile.com", @"sdp.phoneytunes.me", @"hap.sp.vodafone.com", @"rphhe.gtcloud.net.tw", @"cbmw.du.ae", @"www.drei.at", @"dcbgw.m1.com.sg", @"dcb.tstartel.com", @"dcb-he.turkcell.com.tr", @"service.smt.docomo.ne.jp", @"acr.dob.telenordigital.com", @"apple.three.com.hk", @"entitlement.smartone.com", @"itunes-prod.proximus.be", @"he-op-acbtfes.stores.docomodigital.io", @"he-op-acbummy.stores.docomodigital.io", @"apple.mifeprod.com", @"dcb.ooredoo.qa", @"vascenter.tieto.com", @"he-op-acbshsg.stores.docomodigital.io", @"appstore.bite.lt", @"appstore.bite.lv", @"applestore.tim.it", @"api.econovation.co.kr", @"sktadcb.sktelecom.com", @"apple-billing.telia.ee", @"api-he.bh.zain.com", @"smart.mifeprod.com", @"www.e-services.com.bh", @"www.stc.com.bh", @"proxy.dcb.pccw.com", @"secure.a1.hr", @"prod-dcb.ais.co.th", @"boku.o2.cz", @"minsert.truecorp.co.th", @"boku-he.zcloud.kw.zain.com", @"acbcmhk-aiproxy.net-m.net", @"web.dhubckh.com", @"aoc.maxis.com.my", @"www.viva.com.bh", @"apigw.sa.zain.com", @"dcbweb.cht.com.tw", @"sg.acr.dob.telenordigital.com", @"id-sk8r-payments.ap.integrator.bango.com", @"id-ka1z-payments.ap.integrator.bango.com", @"id-dn9k-payments.eu.integrator.bango.com", @"id-k7te-payments.ap.integrator.bango.com", @"dcb-auth.ais.th"];
        return @{
            @"always-dispatch-scroll-events": @YES,
            @"suppress-cookie-hosts": hosts,
            @"origin-access-whitelist": @{@"apps.apple.com": hosts, @"appsto.re": hosts, @"books.apple.com": hosts, @"buy.itunes.apple.com": hosts, @"c.itunes.apple.com": hosts, @"finance-app.itunes.apple.com": hosts, @"itun.es": hosts, @"itunes.apple.com": hosts, @"itunesu.itunes.apple.com": hosts, @"macappsto.re": hosts, @"music.apple.com": hosts, @"my.itunes.apple.com": hosts, @"mzstats.itunes.apple.com": hosts, @"play.itunes.apple.com": hosts, @"podcasts.apple.com": hosts, @"sc.itunes.apple.com": hosts, @"se-edge.itunes.apple.com": hosts, @"se.itunes.apple.com": hosts, @"search.itunes.apple.com": hosts, @"su.itunes.apple.com": hosts, @"tv.apple.com": hosts, @"u.itunes.apple.com": hosts},
        };
    }
    if ([key isEqualToString:@"p2-search-parameters"]) {
        // Exact server bag value; not yet requested in log, but search
        // may need it once p2-music-search resolves.
        NSDictionary *music = @{@"4G": @"media=allWithRingtone", @"3G": @"media=allWithRingtone", @"2G": @"media=allWithRingtone", @"WiFi": @"media=allWithRingtone"};
        NSDictionary *podcasts = @{@"4G": @"media=podcast", @"3G": @"media=podcast", @"2G": @"media=podcast", @"WiFi": @"media=podcast"};
        NSDictionary *software = @{@"4G": @"media=software", @"3G": @"media=software", @"2G": @"media=software", @"WiFi": @"media=software"};
        NSDictionary *ebooks = @{@"4G": @"media=ebook", @"3G": @"media=ebook", @"2G": @"media=ebook", @"WiFi": @"media=ebook"};
        NSDictionary *itunesu = @{@"4G": @"media=iTunesU", @"3G": @"media=iTunesU", @"2G": @"media=iTunesU", @"WiFi": @"media=iTunesU"};
        return @{@"WiFi-Music": music, @"Podcasts": podcasts, @"Software": software, @"eBooks": ebooks, @"iTunesU": itunesu};
    }
    if ([key isEqualToString:@"platform-gradients"]) {
        NSDictionary *gradient = @{@"page": @{@"top-color": @"#ebebeb", @"bottom-color": @"#ebebeb"}};
        return @{@"Software": gradient, @"WiFi-Music": gradient};
    }
    return nil;
}

static id (*OrigBagValueForKey)(id, SEL, NSString *);
static id HookBagValueForKey(id self, SEL _cmd, NSString *key) {
    id value = OrigBagValueForKey(self, _cmd, key);
#ifdef ASFX_VERBOSE_URL_LOG
    ASFX_VLOG(@"[iTunesStoreFix7] url-log bag valueForKey:%@ -> %@", key, ASFXTrunc(value));
#endif
    if (ASFXDefaultStoreFront() == nil) {
        ASFXRememberBagStoreFront([key isEqualToString:@"storeFrontId"]
            ? value : OrigBagValueForKey(self, _cmd, @"storeFrontId"));
    }
    if ([key isEqualToString:@"country-code"] ||
        [key isEqualToString:@"countryCode"] ||
        [key isEqualToString:@"storefront-country-code"]) {
        ASFXRememberBagCountryCode(value);
    }
    if ([key isEqualToString:@"authenticateAccount"] &&
        [value isKindOfClass:[NSString class]] && ![value hasSuffix:@"/"]) {
        ASFX_VLOG(@"[iTunesStoreFix7] url-log bag authenticateAccount slash appended");
        return [value stringByAppendingString:@"/"];
    }
    if (value == nil) {
        id synthesized = ASFXSynthesizedBagValue(key);
        if (synthesized != nil) {
            ASFXFileLog(@"[iTunesStoreFix7] bag valueForKey:%@ synthesized -> %@",
                        key, ASFXTrunc(synthesized));
            return synthesized;
        }
    }
    return value;
}

static NSURL *(*OrigBagURLForKey)(id, SEL, NSString *);
static NSURL *HookBagURLForKey(id self, SEL _cmd, NSString *key) {
    NSURL *result;
    if ([key isEqualToString:@"authenticateAccount"]) {
        id value = [self valueForKey:key];
        result = [value isKindOfClass:[NSString class]]
            ? [NSURL URLWithString:value] : nil;
    } else {
        result = OrigBagURLForKey(self, _cmd, key);
        if (result == nil) {
            NSString *synthesized = [ASFXSynthesizedBagURLs() objectForKey:key];
            if (synthesized != nil) {
                result = [NSURL URLWithString:synthesized];
                ASFXFileLog(@"[iTunesStoreFix7] bag urlForKey:%@ synthesized -> %@",
                            key, synthesized);
            }
        }
    }
#ifdef ASFX_VERBOSE_URL_LOG
    ASFX_VLOG(@"[iTunesStoreFix7] url-log bag urlForKey:%@ -> %@", key, ASFXTrunc(result));
#endif
    return result;
}

// ---------- ISURLOperation ----------

static id (*OrigOpNewRequest)(id, SEL, NSURL *);
static id HookOpNewRequest(id self, SEL _cmd, NSURL *url) {
    NSURL *rewritten = ASFXStoreURLForRequest(url);
#ifdef ASFX_VERBOSE_URL_LOG
    ASFX_VLOG(@"[iTunesStoreFix7] url-log ISURLOperation newRequestWithURL:%@ -> %@",
              ASFXTrunc(url), ASFXTrunc(rewritten));
#endif
    return OrigOpNewRequest(self, _cmd, rewritten);
}

static BOOL (*OrigOpRunRequest)(id, SEL, NSURL *);
static BOOL HookOpRunRequest(id self, SEL _cmd, NSURL *url) {
    NSURL *rewritten = ASFXStoreURLForRequest(url);
#ifdef ASFX_VERBOSE_URL_LOG
    ASFX_VLOG(@"[iTunesStoreFix7] url-log ISURLOperation _runRequestWithURL:%@ -> %@",
              ASFXTrunc(url), ASFXTrunc(rewritten));
#endif
    BOOL result = OrigOpRunRequest(self, _cmd, rewritten);
#ifdef ASFX_VERBOSE_URL_LOG
    ASFX_VLOG(@"[iTunesStoreFix7] url-log ISURLOperation _runRequestWithURL result=%d url=%@",
              result, ASFXTrunc(rewritten));
#endif
    return result;
}

static BOOL (*OrigOpTrustEV)(id, SEL, SecTrustRef);
static BOOL HookOpTrustEV(id self, SEL _cmd, SecTrustRef trust) {
    if (!trust) return NO;
    SecTrustResultType result = kSecTrustResultInvalid;
    OSStatus status = SecTrustEvaluate(trust, &result);
    BOOL accepted = status == errSecSuccess &&
        (result == kSecTrustResultProceed ||
         result == kSecTrustResultUnspecified);
    if (!accepted)
        ASFXFileLog(@"[iTunesStoreFix7] trust rejected status=%d result=%d",
              (int)status, (int)result);
    return accepted;
}

// ---------- ISStoreURLOperation ----------

static id (*OrigStoreOpNewRequest)(id, SEL, NSURL *);
static id HookStoreOpNewRequest(id self, SEL _cmd, NSURL *url) {
    id request = OrigStoreOpNewRequest(self, _cmd, url);
    id prepared = ASFXPrepareStoreRequest(request);
#ifdef ASFX_VERBOSE_URL_LOG
    ASFX_VLOG(@"[iTunesStoreFix7] url-log ISStoreURLOperation newRequestWithURL:%@ -> requestURL=%@",
              ASFXTrunc(url), ASFXTrunc([prepared URL]));
#endif
    return prepared;
}

// ---------- ISCertificate ----------

static BOOL (*OrigCertCheck)(id, SEL, id, id);
static BOOL HookCertCheck(id self, SEL _cmd, id data, id signature) {
    if (ASFXLooksLikeStoreURLBagData(data)) {
        ASFXFileLog(@"[iTunesStoreFix7] accepted Store URL bag signature");
        return YES;
    }
    return OrigCertCheck(self, _cmd, data, signature);
}

// ---------- SUSectionsResponse ----------

static id (*OrigSections)(id, SEL, NSDictionary *);
static id HookSections(id self, SEL _cmd, NSDictionary *dictionary) {
    return OrigSections(self, _cmd,
                        ASFXPrepareStoreSectionsDictionary(dictionary));
}

// ---------- SSAccount / SSDevice ----------

static NSString *(*OrigAccountStoreFront)(id, SEL);
static NSString *HookAccountStoreFront(id self, SEL _cmd) {
    NSString *storeFront = ASFXRepairStoreFront(OrigAccountStoreFront(self, _cmd));
    ASFXRememberObservedStoreFront(storeFront);
    return storeFront;
}

static void (*OrigAccountSetStoreFront)(id, SEL, NSString *);
static void HookAccountSetStoreFront(id self, SEL _cmd, NSString *storeFront) {
    ASFXRememberObservedStoreFront(storeFront);
    OrigAccountSetStoreFront(self, _cmd, ASFXRepairStoreFront(storeFront));
}

static NSString *(*OrigDeviceStoreFront)(id, SEL);
static NSString *HookDeviceStoreFront(id self, SEL _cmd) {
    NSString *storeFront = OrigDeviceStoreFront(self, _cmd);
    if (storeFront == nil)
        storeFront = ASFXDefaultStoreFront();
    storeFront = ASFXRepairStoreFront(storeFront);
    ASFXRememberObservedStoreFront(storeFront);
    return storeFront;
}

// ---------- NSMutableURLRequest ----------

static void (*OrigSetValue)(id, SEL, NSString *, NSString *);
static void HookSetValue(id self, SEL _cmd, NSString *value, NSString *field) {
    if ([field caseInsensitiveCompare:@"X-Apple-Store-Front"] == NSOrderedSame) {
        value = ASFXRepairStoreFront(value);
        ASFXRememberObservedStoreFront(value);
    }
#ifdef ASFX_VERBOSE_URL_LOG
    if ([field hasPrefix:@"X-Apple"] || [field caseInsensitiveCompare:@"Authorization"] == NSOrderedSame ||
        [field caseInsensitiveCompare:@"User-Agent"] == NSOrderedSame) {
        BOOL secret = [field caseInsensitiveCompare:@"Authorization"] == NSOrderedSame ||
                      [field rangeOfString:@"Token" options:NSCaseInsensitiveSearch].location != NSNotFound ||
                      [field rangeOfString:@"Password" options:NSCaseInsensitiveSearch].location != NSNotFound;
        ASFX_VLOG(@"[iTunesStoreFix7] url-log header set %@=%@ url=%@", field,
                  secret ? [NSString stringWithFormat:@"<len=%lu>", (unsigned long)[value length]] : ASFXTrunc(value),
                  ASFXTrunc([self URL]));
    }
#endif
    OrigSetValue(self, _cmd, value, field);
}

static void (*OrigAddValue)(id, SEL, NSString *, NSString *);
static void HookAddValue(id self, SEL _cmd, NSString *value, NSString *field) {
    if ([field caseInsensitiveCompare:@"X-Apple-Store-Front"] == NSOrderedSame) {
        value = ASFXRepairStoreFront(value);
        ASFXRememberObservedStoreFront(value);
    }
#ifdef ASFX_VERBOSE_URL_LOG
    if ([field hasPrefix:@"X-Apple"] || [field caseInsensitiveCompare:@"Authorization"] == NSOrderedSame ||
        [field caseInsensitiveCompare:@"User-Agent"] == NSOrderedSame) {
        BOOL secret = [field caseInsensitiveCompare:@"Authorization"] == NSOrderedSame ||
                      [field rangeOfString:@"Token" options:NSCaseInsensitiveSearch].location != NSNotFound ||
                      [field rangeOfString:@"Password" options:NSCaseInsensitiveSearch].location != NSNotFound;
        ASFX_VLOG(@"[iTunesStoreFix7] url-log header add %@=%@ url=%@", field,
                  secret ? [NSString stringWithFormat:@"<len=%lu>", (unsigned long)[value length]] : ASFXTrunc(value),
                  ASFXTrunc([self URL]));
    }
#endif
    OrigAddValue(self, _cmd, value, field);
}

// ---------- NSURLConnection ----------

static id (*OrigConnInit3)(id, SEL, NSURLRequest *, id, BOOL);
static id HookConnInit3(id self, SEL _cmd, NSURLRequest *request, id delegate, BOOL start) {
    NSURLRequest *rewritten = FinalRewrite(request);
#ifdef ASFX_VERBOSE_URL_LOG
    ASFX_VLOG(@"[iTunesStoreFix7] url-log NSURLConnection init3 method=%@ url=%@ -> %@ start=%d delegate=%@",
              [request HTTPMethod], ASFXTrunc([request URL]), ASFXTrunc([rewritten URL]),
              start, NSStringFromClass([delegate class]));
#endif
    return OrigConnInit3(self, _cmd, rewritten, delegate, start);
}

static id (*OrigConnInit2)(id, SEL, NSURLRequest *, id);
static id HookConnInit2(id self, SEL _cmd, NSURLRequest *request, id delegate) {
    NSURLRequest *rewritten = FinalRewrite(request);
#ifdef ASFX_VERBOSE_URL_LOG
    ASFX_VLOG(@"[iTunesStoreFix7] url-log NSURLConnection init2 method=%@ url=%@ -> %@ delegate=%@",
              [request HTTPMethod], ASFXTrunc([request URL]), ASFXTrunc([rewritten URL]),
              NSStringFromClass([delegate class]));
#endif
    return OrigConnInit2(self, _cmd, rewritten, delegate);
}

// ---------- connection failure logging (v2.0.0-alpha1) ----------

static void (*OrigDidFailSSV)(id, SEL, NSURLConnection *, NSError *);
static void HookDidFailSSV(id self, SEL _cmd, NSURLConnection *connection,
                           NSError *error) {
    ASFXFileLog(@"[iTunesStoreFix7] connection FAILED class=%@ url=%@ error=%@",
          NSStringFromClass([self class]),
          ASFXTrunc([[connection currentRequest] URL]),
          ASFXTrunc(error));
    if (OrigDidFailSSV) OrigDidFailSSV(self, _cmd, connection, error);
}
static void (*OrigDidFailISU)(id, SEL, NSURLConnection *, NSError *);
static void HookDidFailISU(id self, SEL _cmd, NSURLConnection *connection,
                           NSError *error) {
    ASFXFileLog(@"[iTunesStoreFix7] connection FAILED class=%@ url=%@ error=%@",
          NSStringFromClass([self class]),
          ASFXTrunc([[connection currentRequest] URL]),
          ASFXTrunc(error));
    if (OrigDidFailISU) OrigDidFailISU(self, _cmd, connection, error);
}

// ---------- guarded installer ----------

static void InstallHook(const char *className, SEL selector,
                        void *replacement, void **original) {
    Class cls = objc_getClass(className);
    if (cls == Nil) {
        ASFXFileLog(@"[iTunesStoreFix7] hook SKIPPED: class %s not found", className);
        return;
    }
    if (class_getInstanceMethod(cls, selector) == NULL) {
        ASFXFileLog(@"[iTunesStoreFix7] hook SKIPPED: %s does not respond to %s",
              className, sel_getName(selector));
        return;
    }
    MSHookMessageEx(cls, selector, (IMP)replacement, (IMP *)original);
    ASFXFileLog(@"[iTunesStoreFix7] hook installed: %s %s",
          className, sel_getName(selector));
}

// Class-existence census: tells us how the store frameworks are shaped
// on this iOS version, independent of which hooks installed.
static void LogClassCensus(void) {
    static const char *classes[] = {
        "ISURLBag", "ISURLOperation", "ISStoreURLOperation",
        "ISCertificate", "SUSectionsResponse", "SSAccount", "SSDevice",
        "NSMutableURLRequest", "NSURLConnection",
        // Other store-related names the code/URLs reference; presence or
        // absence helps map the iOS 7 structure.
        "SURootSections", "SUSectionNavigationPath",
        "MZStore", "MZInit", "MZFinance", "MZSearch", "MZBuy",
        NULL
    };
    for (int i = 0; classes[i] != NULL; i++) {
        Class cls = objc_getClass(classes[i]);
        ASFXFileLog(@"[iTunesStoreFix7] census: %s %@",
              classes[i], cls != Nil ? @"present" : @"ABSENT");
    }
}

#ifndef ASFX_VERSION_STR
#define ASFX_VERSION_STR "0.6.0"
#endif

// Variant E (v0.11.0): step-by-step init logging. The banner is the
// absolute first statement and deliberately avoids UIDevice/UIKit
// (the minimal variant that loads fine does not touch UIKit in its
// banner). Every init step logs before/after. The
// last "step ... begin" line without a matching "done" pinpoints
// where full init dies on device.
// NOTE: @try/@catch is not usable here — this Linux toolchain cannot
// resolve __Unwind_Resume (same reason @synchronized was replaced
// with NSLock in ASFXStoreCompatibility.m). Begin/done pairs still
// pinpoint the dying step.
#define ASFX_STEP(stepname, ...) do { \
    ASFXFileLog(@"[iTunesStoreFix7] step begin: %s", stepname); \
    __VA_ARGS__; \
    ASFXFileLog(@"[iTunesStoreFix7] step done: %s", stepname); \
} while (0)

#ifdef ASFX_BANNER_ONLY
// Variant F (v0.12.0): ALL full source files are linked (same objects
// as v0.11.0), but the constructor ONLY writes the banner and returns
// — no census, no BootstrapBridge install, no hooks. v0.11.0 (full
// code, banner-first step logging) left NO log lines at all on
// device, while minimal variants load fine, so something dies before
// or at the banner. If this variant logs, the init call chain is the
// killer (bisect init steps next). If it does not log, the problem
// is in +load/static initializers/class registration/linked objects
// (bisect source files next). Volatile refs below keep the linker
// from dead-stripping the full objects.
static volatile void *ASFXBannerOnlyRefs[] = {
    (void *)&HookSSLHandshake, (void *)&FinalRewrite,
    (void *)&HookBagValueForKey, (void *)&HookBagURLForKey,
    (void *)&HookOpNewRequest, (void *)&HookOpRunRequest,
    (void *)&HookOpTrustEV, (void *)&HookStoreOpNewRequest,
    (void *)&HookCertCheck, (void *)&HookSections,
    (void *)&HookAccountStoreFront, (void *)&HookAccountSetStoreFront,
    (void *)&HookDeviceStoreFront, (void *)&HookSetValue,
    (void *)&HookAddValue, (void *)&HookConnInit3,
    (void *)&HookConnInit2, (void *)&InstallHook,
    (void *)&LogClassCensus,
    (void *)&ASFXStoreURLForRequest, (void *)&ASFXRepairStoreFront,
    (void *)&ASFXRememberBagStoreFront, (void *)&ASFXDefaultStoreFront,
    (void *)&ASFXPrepareStoreRequest,
    (void *)&ASFXPrepareStoreSectionsDictionary,
    (void *)&ASFXLooksLikeStoreURLBagData,
    (void *)&ASFXRewriteAuthenticateRequest,
};
#endif

__attribute__((constructor))
static void iTunesStoreFix7Init(void) {
    ASFXFileLog(@"[iTunesStoreFix7] loading v" ASFX_VERSION_STR
#ifdef ASFX_BANNER_ONLY
          " BANNER-ONLY (full objects linked, no init)"
#else
          " FULL"
#endif
          " in process=%@ bundle=%@ (CF %.2f) home=%@",
          [[NSProcessInfo processInfo] processName],
          [[NSBundle mainBundle] bundleIdentifier] ?: @"(none)",
          kCFCoreFoundationVersionNumber, NSHomeDirectory());

#ifdef ASFX_BANNER_ONLY
    ASFXFileLog(@"[iTunesStoreFix7] banner-only refs: bridge=%@ hook=%p census=%p compat=%p",
          NSStringFromClass([ASFXBootstrapBridge class]),
          ASFXBannerOnlyRefs[0], ASFXBannerOnlyRefs[2],
          ASFXBannerOnlyRefs[3]);
    ASFXFileLog(@"[iTunesStoreFix7] banner-only load complete (no init called)");
    return;
#endif

    ASFX_STEP("class census", LogClassCensus());

    ASFX_STEP("BootstrapBridge install", [ASFXBootstrapBridge install]);

    ASFX_STEP("SSLHandshake hook", {
        void *sslFn = dlsym(RTLD_DEFAULT, "SSLHandshake");
        if (sslFn) {
            MSHookFunction(sslFn, (void *)HookSSLHandshake,
                           (void **)&OrigSSLHandshake);
            ASFXFileLog(@"[iTunesStoreFix7] hook installed: SSLHandshake");
        } else {
            ASFXFileLog(@"[iTunesStoreFix7] hook SKIPPED: SSLHandshake not found");
        }
    });

    ASFX_STEP("ISURLBag hooks", {
        InstallHook("ISURLBag", @selector(valueForKey:),
                    (void *)HookBagValueForKey, (void **)&OrigBagValueForKey);
        InstallHook("ISURLBag", @selector(urlForKey:),
                    (void *)HookBagURLForKey, (void **)&OrigBagURLForKey);
    });

    ASFX_STEP("ISURLOperation hooks", {
        InstallHook("ISURLOperation", @selector(newRequestWithURL:),
                    (void *)HookOpNewRequest, (void **)&OrigOpNewRequest);
        InstallHook("ISURLOperation", @selector(_runRequestWithURL:),
                    (void *)HookOpRunRequest, (void **)&OrigOpRunRequest);
        InstallHook("ISURLOperation", @selector(_isTrustExtendedValidation:),
                    (void *)HookOpTrustEV, (void **)&OrigOpTrustEV);
    });

    ASFX_STEP("ISStoreURLOperation hook",
        InstallHook("ISStoreURLOperation", @selector(newRequestWithURL:),
                    (void *)HookStoreOpNewRequest, (void **)&OrigStoreOpNewRequest));

    ASFX_STEP("ISCertificate hook",
        InstallHook("ISCertificate", @selector(checkData:againstSignature:),
                    (void *)HookCertCheck, (void **)&OrigCertCheck));

    ASFX_STEP("SUSectionsResponse hook",
        InstallHook("SUSectionsResponse", @selector(_newSectionsFromDictionary:),
                    (void *)HookSections, (void **)&OrigSections));

    ASFX_STEP("SSAccount hooks", {
        InstallHook("SSAccount", @selector(storeFrontIdentifier),
                    (void *)HookAccountStoreFront, (void **)&OrigAccountStoreFront);
        InstallHook("SSAccount", @selector(setStoreFrontIdentifier:),
                    (void *)HookAccountSetStoreFront,
                    (void **)&OrigAccountSetStoreFront);
    });

    ASFX_STEP("SSDevice hook",
        InstallHook("SSDevice", @selector(storeFrontIdentifier),
                    (void *)HookDeviceStoreFront, (void **)&OrigDeviceStoreFront));

    ASFX_STEP("NSMutableURLRequest hooks", {
        InstallHook("NSMutableURLRequest", @selector(setValue:forHTTPHeaderField:),
                    (void *)HookSetValue, (void **)&OrigSetValue);
        InstallHook("NSMutableURLRequest", @selector(addValue:forHTTPHeaderField:),
                    (void *)HookAddValue, (void **)&OrigAddValue);
    });

    ASFX_STEP("NSURLConnection hooks", {
        InstallHook("NSURLConnection",
                    @selector(initWithRequest:delegate:startImmediately:),
                    (void *)HookConnInit3, (void **)&OrigConnInit3);
        InstallHook("NSURLConnection", @selector(initWithRequest:delegate:),
                    (void *)HookConnInit2, (void **)&OrigConnInit2);
    });


    ASFX_STEP("didFail logging hooks", {
        InstallHook("SSVLoadURLOperation",
                    @selector(connection:didFailWithError:),
                    (void *)HookDidFailSSV, (void **)&OrigDidFailSSV);
        InstallHook("ISURLOperation",
                    @selector(connection:didFailWithError:),
                    (void *)HookDidFailISU, (void **)&OrigDidFailISU);
    });

    ASFXFileLog(@"[iTunesStoreFix7] load complete");
}
