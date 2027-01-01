// ASFXBootstrapBridge — buffered NSURLProtocol relay.
//
// Why a relay at all: several store pages only render after the
// modern server response is normalized for iOS 7 (string adamIds,
// modern minimumOSVersion, missing JS bridge functions, empty
// audiobook sections, ...). This file intercepts those narrow URL
// classes, re-fetches them itself (marked with ASFXRelayMarker so
// the re-fetch is not re-intercepted), patches the buffered body,
// and hands it to the original client with a corrected
// Content-Length. Everything else passes through untouched.
//
// Layout: URL classification, JS/JSON patchers, then the relay
// connection delegate and the NSURLProtocol entry points.
#import "ASFXBootstrapBridge.h"
#import "ASFXFileLog.h"
#import "ASFXStoreCompatibility.h"

// Verbose URL logging (diagnostic; on in releases so user
// bug reports come with a usable log)
#ifdef ASFX_VERBOSE_URL_LOG
static NSString *ASFXBridgeTrunc(id value) {
    NSString *text = value ? [value description] : @"(null)";
    if ([text length] > 300)
        text = [[text substringToIndex:300] stringByAppendingString:@"...<truncated>"];
    return text;
}
#define ASFX_BVLOG(...) ASFXFileLog(__VA_ARGS__)
#else
#define ASFX_BVLOG(...) do {} while (0)
#endif


static NSString * const ASFXRelayMarker = @"com.seiichirou.itunesstorefix7.storefront-relay";

// ---- Login relay ----
// Adapted from AppStoreFix 3.2/3.3 ASFXLoginRelay by Victor Lobe
// (MIT); relay/retry idea credited upstream to Pod. iOS 7
// adjustments: native/fast with AND without trailing slash are
// relay targets; the alternate endpoint is authenticate/ (keep
// ActionSignature: the signed native body is sent there) or,
// coming from authenticate, native/fast with the
// signature stripped (upstream behaviour). Fresh NSURLConnection
// per attempt, Accept-Encoding identity, Connection close,
// Retry-After respected, 404 endpoint dropped, 75s total.
static BOOL ASFXIsNativeFastURL(NSURL *url) {
    NSString *path = [url path];
    return [[url host] isEqualToString:@"auth.itunes.apple.com"] &&
           ([path isEqualToString:@"/auth/v1/native/fast"] ||
            [path isEqualToString:@"/auth/v1/native/fast/"]);
}
static BOOL ASFXIsAuthenticateURL(NSURL *url) {
    NSString *path = [url path];
    return [[url host] hasSuffix:@"itunes.apple.com"] &&
           ([path hasSuffix:@"/WebObjects/MZFinance.woa/wa/authenticate"] ||
            [path hasSuffix:@"/WebObjects/MZFinance.woa/wa/authenticate/"]);
}
// Intercept predicate for login requests. Kept broader than the
// alternate-endpoint matching above: any native/fast* path on the
// auth host, or any MZFinance authenticate path.
static BOOL ASFXIsLoginRelayURL(NSURL *url) {
    // Guard: data: URLs have a nil path, and messaging nil with
    // rangeOfString: returns location 0 (not NSNotFound), which
    // false-matched authenticate and rewrote artwork requests
    // to the auth endpoint (beta2 bug). http/https only.
    NSString *scheme = [[url scheme] lowercaseString];
    NSString *path = [url path];
    if (![scheme isEqualToString:@"http"] &&
        ![scheme isEqualToString:@"https"])
        return NO;
    if (path == nil)
        return NO;
    return ([[url host] isEqualToString:@"auth.itunes.apple.com"] &&
            [path hasPrefix:@"/auth/v1/native/fast"]) ||
           [path rangeOfString:@"/WebObjects/MZFinance.woa/wa/authenticate"].location != NSNotFound;
}
static BOOL ASFXIsStoreAnswer(NSInteger status, NSData *body) {
    if (status == 429 || status >= 500 || [body length] == 0) return NO;
    id plist = [NSPropertyListSerialization propertyListWithData:body
        options:NSPropertyListImmutable format:NULL error:NULL];
    if ([plist isKindOfClass:[NSDictionary class]])
        return [plist count] != 0;
    NSString *text = [[NSString alloc] initWithData:body
        encoding:NSUTF8StringEncoding];
    return text && [text rangeOfString:@"<plist"].location != NSNotFound &&
           [text rangeOfString:@"<key>"].location != NSNotFound;
}
static NSMutableURLRequest *ASFXAlternateLoginRequest(NSURLRequest *req) {
    NSURL *url = [req URL];
    if (ASFXIsNativeFastURL(url)) {
        NSURLRequest *original = ASFXOriginalAuthenticateRequest(req);
        if (original) return [original mutableCopy];
        NSMutableURLRequest *alt = [req mutableCopy];
        [alt setURL:[NSURL URLWithString:
            @"https://buy.itunes.apple.com/WebObjects/MZFinance.woa/wa/authenticate/"]];
        // Keep X-Apple-ActionSignature on the signed native
        // request sent to authenticate/.
        return alt;
    }
    if (ASFXIsAuthenticateURL(url)) {
        NSMutableURLRequest *alt = [req mutableCopy];
        [alt setURL:[NSURL URLWithString:
            @"https://auth.itunes.apple.com/auth/v1/native/fast"]];
        [alt setValue:nil forHTTPHeaderField:@"X-Apple-ActionSignature"];
        return alt;
    }
    return nil;
}

// viewGrouping ids (MobileStore): audiobook / music-video Featured,
// plus the 21xxx band the audiobook category segmented control uses.
static NSString * const ASFXAudiobookGroupingId = @"1019";
static NSString * const ASFXMusicVideoGroupingId = @"1028";
static const NSInteger ASFXCategoryGroupingIdMin = 21000;
static const NSInteger ASFXCategoryGroupingIdMax = 21999;
// Audiobook genre tree (50000024 = all audiobooks, 500000xx = category).
static NSString * const ASFXAudiobookGenreIdPrefix = @"500000";
// Caps for synthesized sections (related movies / audiobook charts).
static const NSUInteger ASFXMaxSynthesizedItems = 15;
static const NSUInteger ASFXMaxSynthesizedSections = 3;


// ---------- URL classification ----------
static BOOL ASFXIsStorefrontHost(NSString *host) {
    return [host isEqualToString:@"itunes.apple.com"] ||
           [host hasSuffix:@".itunes.apple.com"] ||
           [host isEqualToString:@"apps.apple.com"] ||
           [host hasSuffix:@".apps.apple.com"] ||
           [host isEqualToString:@"music.apple.com"] ||
           [host isEqualToString:@"books.apple.com"] ||
           [host isEqualToString:@"podcasts.apple.com"];
}

static BOOL ASFXNeedsStorefrontScriptPatch(NSURL *url) {
    NSString *leaf = [[url path] lastPathComponent];
    return [leaf isEqualToString:@"p2-storefront-base.js"] ||
           [leaf isEqualToString:@"k2-storefront-base.js"];
}

// Preview overlay: stock lockup text is white-on-white (the
// .iphone body class that turns it black never lands) and .buy
// clips below .info in the 44px bar. CSS + fallback renderer are
// injected into this single overlay document only; injecting JS
// into every storefront .js/HTML crashed.
static BOOL ASFXIsPreviewOverlayURL(NSURL *url) {
    return [[url path] hasSuffix:@"viewPreviewOverlay"];
}

// Featured: US/English content is served on-device (X7 bundled
// storefront.json / cache), not by the server, so relay-fetch the
// real response ourselves, buffered, no cache. Sync with the
// device/account storefront setting; never force a region.
// Exact query parameter lookup (substring match would also hit
// e.g. id=10199 for id=1019).
static NSString *ASFXQueryParameter(NSURL *url, NSString *name) {
    for (NSString *pair in [[url query] ?: @"" componentsSeparatedByString:@"&"]) {
        NSRange eq = [pair rangeOfString:@"="];
        if (eq.location != NSNotFound &&
            [[pair substringToIndex:eq.location] isEqualToString:name])
            return [pair substringFromIndex:eq.location + 1];
    }
    return nil;
}

static BOOL ASFXIsFeaturedStorefrontURL(NSURL *url) {
    NSString *host = [[url host] lowercaseString];
    // Audiobook Featured data comes from books.apple.com
    // (viewGrouping id=1019, dataOnly); books returns
    // byte-identical JSON to itunes/apps. Allow books only for
    // the MobileStore grouping branch below.
    BOOL booksHost = [host isEqualToString:@"books.apple.com"];
    if (!booksHost &&
        ![host isEqualToString:@"itunes.apple.com"] &&
        ![host isEqualToString:@"apps.apple.com"])
        return NO;
    NSString *path = [url path];
    if ([path hasSuffix:@"/wa/storeFront"] ||
        [path hasSuffix:@"/wa/pandaStoreFront"])
        return YES;
    // MobileStore grouping data fetches: audiobook Featured
    // (server stack is billboard-only), audiobook categories
    // (stack=[]), music-video Featured, and the 21xxx category
    // ids the segmented control re-requests via itunes.apple.com.
    // All get relay+normalize; audiobook section synthesis is
    // content-gated later on genreId, so a stray non-audiobook
    // page is only normalized. dataOnly=true keeps the HTML
    // shell request untouched. Movie/podcast grouping excluded.
    if ([[[NSBundle mainBundle] bundleIdentifier] isEqualToString:@"com.apple.MobileStore"] &&
        [path hasSuffix:@"/wa/viewGrouping"] &&
        [[url query] ?: @"" rangeOfString:@"dataOnly=true"].location != NSNotFound) {
        NSString *groupingId = ASFXQueryParameter(url, @"id");
        NSInteger groupingNumber = [groupingId integerValue];
        if (booksHost ||
            [groupingId isEqualToString:ASFXAudiobookGroupingId] ||
            [groupingId isEqualToString:ASFXMusicVideoGroupingId] ||
            (groupingNumber >= ASFXCategoryGroupingIdMin && groupingNumber <= ASFXCategoryGroupingIdMax))
            return YES;
    }
    if (booksHost)
        return NO;
    if ([[[NSBundle mainBundle] bundleIdentifier] isEqualToString:@"com.apple.AppStore"] &&
        ([path hasSuffix:@"/wa/viewGrouping"] ||
         [path hasSuffix:@"/wa/viewRoom"] ||
         [path hasSuffix:@"/wa/viewMultiRoom"] ||
         [path hasSuffix:@"/wa/viewGenre"] ||
         [path hasSuffix:@"/wa/viewFeature"] ||
         [path hasSuffix:@"/wa/viewTop"]))
        return YES;
    return NO;
}

// Movie detail / reviews / music-video data: raw modern JSON
// reaches the iOS 7 JS un-normalized and the detail renders
// blank, so relay+normalize these narrow MobileStore URLs.
// Unlike Featured, do not rewrite host or add cc: the path is
// storefront-based (/<cc>/movie/...) and headers already carry
// the device storefront.
static BOOL ASFXIsMovieDetailDataURL(NSURL *url) {
    if (![[[NSBundle mainBundle] bundleIdentifier] isEqualToString:@"com.apple.MobileStore"])
        return NO;
    NSString *host = [[url host] lowercaseString];
    if (![host isEqualToString:@"itunes.apple.com"] &&
        ![host isEqualToString:@"music.apple.com"])
        return NO;
    NSString *path = [url path];
    NSString *leaf = [path lastPathComponent];
    // leaf must be id<digits> (movie/reviews) or bare <digits>
    // (music-video: /<cc>/music-video/<slug>/<adamId>)
    NSString *digits = [leaf hasPrefix:@"id"] ? [leaf substringFromIndex:2] : leaf;
    if ([digits length] == 0)
        return NO;
    if ([[digits stringByTrimmingCharactersInSet:
            [NSCharacterSet decimalDigitCharacterSet]] length] != 0)
        return NO;
    NSString *query = [url query] ?: @"";
    if ([path rangeOfString:@"/movie/"].location != NSNotFound &&
        [query rangeOfString:@"dataOnly=true"].location != NSNotFound)
        return YES;
    if ([path rangeOfString:@"/customer-reviews/"].location != NSNotFound &&
        [query rangeOfString:@"displayable-kind=9"].location != NSNotFound)
        return YES;
    // Music-video product data: same relay/normalize as movies.
    if ([path rangeOfString:@"/music-video/"].location != NSNotFound &&
        [query rangeOfString:@"dataOnly=true"].location != NSNotFound)
        return YES;
    return NO;
}


// Product-page template (MobileStore only): inject the getBag
// polyfill + onerror beacon (below). Beacon goes to
// https://asfx.invalid/beacon, intercepted and logged locally;
// it never leaves the device.
static BOOL ASFXIsProductPageTemplateURL(NSURL *url) {
    if (![[[NSBundle mainBundle] bundleIdentifier] isEqualToString:@"com.apple.MobileStore"])
        return NO;
    return [[url path] hasSuffix:@"/wa/genericPageTemplate"] &&
           [[url query] ?: @"" rangeOfString:@"pageComponent=product_page"].location != NSNotFound;
}
static BOOL ASFXIsBeaconURL(NSURL *url) {
    return [[[url host] lowercaseString] isEqualToString:@"asfx.invalid"];
}
// Patch p7bootstrap itself: the native iTunes bridge object can
// be swapped in after the template script runs, losing the
// polyfill, and unguarded iTunes.getBag() then throws before
// the product data request is made. Also fix newElement string
// content to innerHTML (stock makes a text node; the reviews
// histogram then throws on childNodes[0].style). Buffered
// relay, MobileStore only; the template cache-busts the src
// because p7bootstrap is served with max-age=31536000.
static BOOL ASFXIsP7BootstrapURL(NSURL *url) {
    if (![[[NSBundle mainBundle] bundleIdentifier] isEqualToString:@"com.apple.MobileStore"])
        return NO;
    return [[[url path] lastPathComponent] isEqualToString:@"dv7-storefront-p7bootstrap.js"];
}
// ---------- JS patchers ----------
static NSData *ASFXPatchP7Bootstrap(NSData *data, NSUInteger *newElementCount, NSUInteger *getBagCount, NSUInteger *managedCount) {
    NSString *script = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
    if (script == nil) return data;
    NSString *patched = script;
    NSString *needle = @"if(t)if(typeof t==\"string\")if(r)e.innerHTML=t;";
    NSUInteger n1 = [[patched componentsSeparatedByString:needle] count] - 1;
    patched = [patched stringByReplacingOccurrencesOfString:needle
        withString:@"if(t)if(typeof t==\"string\")if(true)e.innerHTML=t;"];
    NSString *bagNeedle = @"iTunes.getBag()";
    NSUInteger n2 = [[patched componentsSeparatedByString:bagNeedle] count] - 1;
    patched = [patched stringByReplacingOccurrencesOfString:bagNeedle
        withString:@"(typeof iTunes.getBag==\"function\"?iTunes.getBag():{language:(navigator.language||\"en\").substring(0,2),isExplicitContentAgeVerificationRequired:false,ExplicitContentBadgeTreatment:\"\"})"];
    // iTunes.primaryAccount.isManagedAppleID() is undefined on
    // the iOS 7 bridge; guard it to false.
    NSString *managedNeedle = @"iTunes.primaryAccount.isManagedAppleID()";
    NSUInteger n3 = [[patched componentsSeparatedByString:managedNeedle] count] - 1;
    patched = [patched stringByReplacingOccurrencesOfString:managedNeedle
        withString:@"(iTunes.primaryAccount&&typeof iTunes.primaryAccount.isManagedAppleID==\"function\"?iTunes.primaryAccount.isManagedAppleID():false)"];
    if (newElementCount) *newElementCount = n1;
    if (getBagCount) *getBagCount = n2;
    if (managedCount) *managedCount = n3;
    return [patched dataUsingEncoding:NSUTF8StringEncoding] ?: data;
}
static NSData *ASFXProductPagePatched(NSData *data) {
    NSString *html = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
    if (html == nil) return data;
    // p7bootstrap calls iTunes.getBag() unguarded; the iOS 7
    // native bridge has no getBag, so badge render throws and
    // aborts the details render. Polyfill it from iTunes.bag
    // merged over defaults for the keys p7bootstrap reads.
    // Re-check briefly in case the bridge object is swapped in
    // after document parse. onerror beacons jserr to the local
    // log for future bug reports.
    NSString *script = @"<script>(function(){"
        "function bc(m){try{var i=new Image();i.src='https://asfx.invalid/beacon?m='+encodeURIComponent(String(m).substring(0,900));}catch(x){}}"
        "function asfxBag(){var b={};try{if(window.iTunes&&iTunes.bag&&typeof iTunes.bag==='object'){for(var k in iTunes.bag)try{b[k]=iTunes.bag[k];}catch(x){}}}catch(x){}"
        "if(!b.language){try{b.language=(window.its&&its.serverData&&its.serverData.properties&&its.serverData.properties.languageCode)||(navigator.language||'en').substring(0,2);}catch(x){b.language='en';}}"
        "if(b.isExplicitContentAgeVerificationRequired===undefined)b.isExplicitContentAgeVerificationRequired=false;"
        "if(b.ExplicitContentBadgeTreatment===undefined)b.ExplicitContentBadgeTreatment='';"
        "return b;}"
        "function asfxInstallGetBag(){try{if(!window.iTunes)return false;"
        "if(typeof iTunes.getBag==='function')return true;"
        "iTunes.getBag=function(){return asfxBag();};"
        "bc('getBag polyfill installed lang='+asfxBag().language);return true;}catch(x){bc('getBag polyfill err '+x);return false;}}"
        "asfxInstallGetBag();var asfxTries=0;var asfxTimer=setInterval(function(){asfxTries++;asfxInstallGetBag();if(asfxTries>20)clearInterval(asfxTimer);},500);"
        "var oldErr=window.onerror;"
        "window.onerror=function(msg,url,line){bc('jserr '+msg+' @'+url+':'+line);if(oldErr)return oldErr(msg,url,line);return false;};"
        "})();</script>";
    // Cache-bust p7bootstrap so the patched copy is fetched
    // through the bridge instead of the year-long HTTP cache.
    html = [html stringByReplacingOccurrencesOfString:
        @"dv7-storefront-p7bootstrap.js\""
        withString:@"dv7-storefront-p7bootstrap.js?asfxpatch=5\""];
    NSRange head = [html rangeOfString:@"</head>"];
    NSString *patched = head.location == NSNotFound
        ? [script stringByAppendingString:html]
        : [html stringByReplacingCharactersInRange:head
                                        withString:[script stringByAppendingString:@"</head>"]];
    return [patched dataUsingEncoding:NSUTF8StringEncoding] ?: data;
}

// JSON normalization: modern lockups carry minimumOSVersion
// 16-18, arm64 requiredCapabilities, and string adamId/adamIds;
// iOS 7 filters/looks up by number and renders blank rows.
// ---------- JSON normalization ----------
static void ASFXNormalizeLockupsMode(id obj, NSUInteger *count, BOOL movieDetail) {
    if ([obj isKindOfClass:[NSDictionary class]]) {
        NSMutableDictionary *d = (NSMutableDictionary *)obj;
        if ([d objectForKey:@"minimumOSVersion"] != nil) {
            [d setObject:@"7.0" forKey:@"minimumOSVersion"];
            if (count) (*count)++;
        }
        // adamId/adamIds arrive as numeric strings; iOS 7 JS
        // looks up by numeric id, so convert to NSNumber.
        id adam = [d objectForKey:@"adamId"];
        if ([adam isKindOfClass:[NSString class]] && [adam length] > 0 &&
            [[adam stringByTrimmingCharactersInSet:[NSCharacterSet decimalDigitCharacterSet]] length] == 0) {
            [d setObject:[NSNumber numberWithLongLong:[adam longLongValue]] forKey:@"adamId"];
            if (count) (*count)++;
        }
        id adamIds = [d objectForKey:@"adamIds"];
        if ([adamIds isKindOfClass:[NSArray class]]) {
            NSMutableArray *converted = [NSMutableArray arrayWithCapacity:[adamIds count]];
            BOOL changed = NO;
            for (id entry in (NSArray *)adamIds) {
                if ([entry isKindOfClass:[NSString class]] && [entry length] > 0 &&
                    [[entry stringByTrimmingCharactersInSet:[NSCharacterSet decimalDigitCharacterSet]] length] == 0) {
                    [converted addObject:[NSNumber numberWithLongLong:[entry longLongValue]]];
                    changed = YES;
                    if (count) (*count)++;
                } else {
                    [converted addObject:entry];
                }
            }
            if (changed) [d setObject:converted forKey:@"adamIds"];
        }
        id caps = [d objectForKey:@"requiredCapabilities"];
        if ([caps isKindOfClass:[NSString class]] &&
            [caps rangeOfString:@"arm64"].location != NSNotFound)
            [d setObject:@"" forKey:@"requiredCapabilities"];
        // Movie JSON: credit sections may omit the content key;
        // p7bootstrap reads this.data.content.length unguarded
        // and the throw aborts the details render. Drop empty
        // credit sections; ensure the rest have a content array.
        if (movieDetail) {
            id credits = [d objectForKey:@"movieCredits"];
            if ([credits isKindOfClass:[NSArray class]]) {
                NSMutableArray *kept = [NSMutableArray arrayWithCapacity:[credits count]];
                for (id entry in (NSArray *)credits) {
                    id content = [entry isKindOfClass:[NSDictionary class]]
                        ? [(NSDictionary *)entry objectForKey:@"content"] : nil;
                    if ([content isKindOfClass:[NSArray class]] && [content count] > 0) {
                        [kept addObject:entry];
                    } else {
                        if (count) (*count)++;
                    }
                }
                if ([kept count] != [credits count])
                    [d setObject:kept forKey:@"movieCredits"];
            }
            if ([[d objectForKey:@"componentName"] isEqualToString:@"movie_credit_section"] &&
                ![[d objectForKey:@"content"] isKindOfClass:[NSArray class]]) {
                [d setObject:[NSArray array] forKey:@"content"];
                if (count) (*count)++;
            }
        }
        for (id v in [d allValues]) ASFXNormalizeLockupsMode(v, count, movieDetail);
    } else if ([obj isKindOfClass:[NSArray class]]) {
        for (id v in (NSArray *)obj) ASFXNormalizeLockupsMode(v, count, movieDetail);
    }
}
static NSData *ASFXNormalizedJSON(NSData *data, NSUInteger *count, BOOL movieDetail) {
    id json = [NSJSONSerialization JSONObjectWithData:data
        options:NSJSONReadingMutableContainers error:NULL];
    if (!json) return data;
    ASFXNormalizeLockupsMode(json, count, movieDetail);
    NSData *out = [NSJSONSerialization dataWithJSONObject:json options:0 error:NULL];
    return out ?: data;
}
static NSData *ASFXPreviewOverlayStyled(NSData *data) {
    NSString *html = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
    if (html == nil)
        return data;
    // Fallback renderer for this overlay document only: polls
    // iTunes.previewOverlay.userInfo and fills name/artist/buy
    // (stock lockup renders invisible/clipped). Price tap buys
    // via the stock buy path (native sheet still confirms);
    // owned tracks show the purchased label and never buy.
    // Other taps navigate the main store stack, never the 44px
    // overlay webview itself.
    NSString *style = @"<style>"
        "body.preview-overlay{background:rgba(248,248,248,.98)!important}"
        ".preview-overlay .lockup.row .details{visibility:hidden!important}"
        "#asfx-preview-fallback{position:fixed;left:44px;right:0;top:0;height:44px;z-index:99999;background:rgba(248,248,248,.98);font-family:Helvetica,sans-serif}"
        "#asfx-preview-fallback .n{color:#000;font-size:12px;line-height:15px;white-space:nowrap;overflow:hidden;text-overflow:ellipsis;margin:4px 84px 0 8px}"
        "#asfx-preview-fallback .a{color:#666;font-size:12px;line-height:15px;white-space:nowrap;overflow:hidden;text-overflow:ellipsis;margin:0 84px 0 8px}"
        "#asfx-preview-fallback .b{position:absolute;right:6px;top:7px;color:#007aff;border:1px solid #007aff;border-radius:4px;padding:2px 8px;font-size:12px;background:#fff}"
        "</style>"
        "<script>(function(){var lastHtml='';"
        "function esc(s){return String(s==null?'':s).replace(/&/g,'&amp;').replace(/</g,'&lt;');}"
        "function tick(){try{var ui=window.iTunes&&iTunes.previewOverlay&&iTunes.previewOverlay.userInfo;"
        "var o=null;if(ui){o=(typeof ui==='string')?JSON.parse(ui):ui;}"
        "var l=o&&o.lockup;"
        "var name=l&&(l.name||l.title||l.indexName)||'';"
        "var artist=l&&(l.artistName||l.artist||l.creatorName)||'';"
        "var old=document.getElementById('asfx-preview-fallback');"
        "if(!name){if(old)old.parentNode.removeChild(old);lastHtml='';return;}"
        "var price='';if(l.offers&&l.offers[0])price=l.offers[0].button_text||l.offers[0].priceFormatted||l.offers[0].price||'';"
        "if(!price)price=l.priceFormatted||'';"
        // Owned detection: flags / purchased button text.
        "var o0=(l.offers&&l.offers[0])||{};"
        "var stockBuy='';try{var sb=document.querySelector('.lockup .buy');if(sb)stockBuy=sb.textContent||'';}catch(x){}"
        "var owned=!!(l.owned||l.isOwned||l.purchased||l.isPurchased||o0.owned||o0.isOwned||o0.purchased||/購入済み|Purchased|ダウンロード済み/.test(String(price))||/購入済み|Purchased/.test(String(o0.button_text||''))||/購入済み|Purchased|ダウンロード/.test(stockBuy));"
        "if(owned)price='購入済み';"
        "var url=l.url||(l.link&&l.link.url)||(l.parent&&l.parent.url)||l.tinyUrl||'';"
        "if(typeof url!=='string'||!(url.indexOf('http://')===0||url.indexOf('https://')===0||url.charAt(0)==='/'))url='';"
        "var buy=price?'<div class=\"b\">'+esc(price)+'</div>':'';"
        "var html='<div class=\"n\">'+esc(name)+'</div><div class=\"a\">'+esc(artist)+'</div>'+buy;"
        "var d=old||document.createElement('div');d.id='asfx-preview-fallback';"
        "if(html!==lastHtml){d.innerHTML=html;lastHtml=html;}"
        "var nav=url?function(){"
        "try{iTunes.gotoURL(url);return;}catch(x){}"
        "try{iTunes.openURL(url);return;}catch(x){}"
        "try{its.link.util.pushToURL(url,name,false);}catch(x){}}:null;"
        "d.onclick=nav?function(e){if(e&&e.preventDefault)e.preventDefault();nav();}:null;"
        // Price tap: stock buy path; failure falls back to nav.
        "var bb=d.querySelector?d.querySelector('.b'):null;"
        "if(bb)bb.onclick=function(e){if(e){if(e.preventDefault)e.preventDefault();if(e.stopPropagation)e.stopPropagation();}"
        "if(owned){if(nav)nav();return;}"
        "try{var offers=null;"
        "if(window.its&&its.buy&&its.buy.util&&its.buy.util.getBuyOffers)offers=its.buy.util.getBuyOffers(l);"
        "if(!offers||!offers.length)offers=l.offers||[];"
        "if(!offers.length)throw new Error('no offers');"
        "var dict=its.buy.util.buyDictFromJsonLockupAndOffer(l,offers[0]);"
        "iTSDVBuyUtil.buyActionWithBuyDict(null,dict);return;"
        "}catch(x){}"
        "if(nav)nav();};"
        "if(!old&&document.body)document.body.appendChild(d);"
        "}catch(e){}}"
        "setInterval(tick,500);tick();})();</script>";
    NSRange head = [html rangeOfString:@"</head>"];
    NSString *patched = head.location == NSNotFound
        ? [style stringByAppendingString:html]
        : [html stringByReplacingCharactersInRange:head
                                        withString:[style stringByAppendingString:@"</head>"]];
    return [patched dataUsingEncoding:NSUTF8StringEncoding] ?: data;
}

static NSData *ASFXPatchStorefrontScript(NSData *data) {
    NSString *script = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
    if (script == nil)
        return data;

    NSString *patched = [script stringByReplacingOccurrencesOfString:
        @"if(t)if(typeof t==\"string\")if(r)e.innerHTML=t;"
        withString:@"if(t)if(typeof t==\"string\")if(true)e.innerHTML=t;"];
    NSData *result = [patched dataUsingEncoding:NSUTF8StringEncoding];
    return result ?: data;
}

// Info notice injected into otherwise-dead (empty) pages.
static NSData *ASFXScriptWithEmptyPageNotice(NSData *script) {
    NSData *notice = [@";(function(){"
                       "var d=window.its&&its.serverData&&its.serverData.pageData;"
                       "if(!d)return;"
                       "var g=d.groupingData,c=d.chartData;"
                       "if(!(d.pageComponent==\"grouping_page\"&&g&&g.stack&&!g.stack.length||"
                         "d.pageComponent==\"charts_page\"&&c&&c.charts&&!c.charts.length))return;"
                       "function s(){"
                         "if(!document.body||document.getElementById(\"asfx-empty-page\"))return;"
                         "var e=document.createElement(\"div\");"
                         "e.id=\"asfx-empty-page\";"
                         "e.style.cssText=\"padding:140px 30px 0;text-align:center;"
                           "font:bold 17px Helvetica,sans-serif;color:#7f7f7f;text-shadow:0 1px 0 #fff\";"
                         "e.appendChild(document.createTextNode("
                           "\"Apple no longer provides this content for older iOS versions.\"));"
                         "document.body.appendChild(e)"
                       "}"
                       "document.addEventListener(\"DOMContentLoaded\",s,!1);"
                       "window.addEventListener(\"load\",s,!1);"
                       "setTimeout(s,1500);setTimeout(s,4000)"
                       "})();"
        dataUsingEncoding:NSUTF8StringEncoding];

    NSMutableData *result = [NSMutableData dataWithData:script];
    [result appendData:notice];
    return result;
}


static NSURLResponse *ASFXResponseWithBodyLength(NSURLResponse *response, NSUInteger length) {
    if (![response isKindOfClass:[NSHTTPURLResponse class]])
        return response;

    NSHTTPURLResponse *http = (NSHTTPURLResponse *)response;
    NSMutableDictionary *headers = [NSMutableDictionary dictionary];
    [[http allHeaderFields] enumerateKeysAndObjectsUsingBlock:^(id key, id value, BOOL *stop) {
        NSString *name = [key lowercaseString];
        if (![name isEqualToString:@"content-length"] && ![name isEqualToString:@"content-encoding"])
            [headers setObject:value forKey:key];
    }];
    [headers setObject:[NSString stringWithFormat:@"%lu", (unsigned long)length]
                forKey:@"Content-Length"];

    return [[NSHTTPURLResponse alloc] initWithURL:[http URL]
                                       statusCode:[http statusCode]
                                      HTTPVersion:@"HTTP/1.1"
                                     headerFields:headers];
}


static NSString *ASFXStorefrontLeafReplacement(NSURL *url) {
    NSString *host = [[url host] lowercaseString];
    BOOL isStoreHost = ASFXIsStorefrontHost(host);
    if (!isStoreHost || [host isEqualToString:@"search.itunes.apple.com"])
        return nil;

    NSString *leaf = [[url path] lastPathComponent];
    if ([leaf isEqualToString:@"dv6-storefront-p6bootstrap.js"]) {
        return @"dv7-storefront-p7bootstrap.js";
    }
    if ([leaf isEqualToString:@"dv6-storefront-k6bootstrap.js"]) {
        return @"dv7-storefront-k7bootstrap.js";
    }

    return nil; 
}

static NSURL *ASFXStorefrontURL(NSURL *url) {
    NSString *replacement = ASFXStorefrontLeafReplacement(url);
    if (!replacement)
        return nil;

    NSString *absolute = [url absoluteString];
    NSString *leaf = [[url path] lastPathComponent];
    NSRange range = [absolute rangeOfString:leaf options:NSBackwardsSearch];
    if (range.location == NSNotFound)
        return nil;

    NSString *rewritten = [absolute stringByReplacingCharactersInRange:range
                                                               withString:replacement];
    return [NSURL URLWithString:rewritten];
}

// ---------- relay connection + NSURLProtocol entry points ----------
@class ASFXStorefrontRelay;

@interface ASFXBootstrapBridge ()

@property(nonatomic, strong) ASFXStorefrontRelay *relay;

@end

@interface ASFXStorefrontRelay : NSObject <NSURLConnectionDataDelegate>

@property(nonatomic, weak) ASFXBootstrapBridge *owner;
@property(nonatomic, retain) NSURL *originalURL;
@property(nonatomic, retain) NSURLConnection *connection;
@property(nonatomic, assign) BOOL patchScript;
@property(nonatomic, assign) BOOL previewOverlay;
@property(nonatomic, assign) BOOL featuredStorefront;
@property(nonatomic, assign) BOOL movieDetail;
@property(nonatomic, assign) BOOL productPage;
@property(nonatomic, assign) BOOL p7Bootstrap;
@property(nonatomic, assign) BOOL audiobookFeatured;
@property(nonatomic, assign) BOOL loginRelay;
@property(nonatomic, retain) NSMutableArray *loginEndpoints;
@property(nonatomic, assign) NSUInteger loginIndex;
@property(nonatomic, retain) NSMutableArray *loginFailures;
@property(nonatomic, retain) NSMutableArray *loginDropped;
@property(nonatomic, retain) NSMutableArray *loginNotBefore;
@property(nonatomic, retain) NSURLResponse *loginLastResponse;
@property(nonatomic, retain) NSData *loginLastBody;
@property(nonatomic, retain) NSTimer *loginTimer;
@property(nonatomic, assign) CFAbsoluteTime loginDeadline;
@property(nonatomic, assign) BOOL loginCancelled;
@property(nonatomic, retain) NSURLConnection *chartsConnection;
@property(nonatomic, retain) NSMutableData *chartsScript;
@property(nonatomic, assign) BOOL chartsAttempted;
@property(nonatomic, retain) NSURLConnection *relatedConnection;
@property(nonatomic, retain) NSMutableData *relatedScript;
@property(nonatomic, assign) BOOL relatedAttempted;
@property(nonatomic, retain) NSURLResponse *response;
@property(nonatomic, retain) NSMutableData *script;
@property(nonatomic, assign) BOOL scriptFinished;

- (id)initWithOwner:(ASFXBootstrapBridge *)owner originalURL:(NSURL *)url patchScript:(BOOL)patchScript;
- (void)cancel;
- (void)deliverMovieDetail;
- (void)deliverFeatured;
- (void)startLoginRelayWithRequest:(NSURLRequest *)request;

@end

@implementation ASFXStorefrontRelay

- (id)initWithOwner:(ASFXBootstrapBridge *)owner originalURL:(NSURL *)url patchScript:(BOOL)patchScript {
    self = [super init];
    if (self) {
        _owner = owner;
        _originalURL = url;
        _patchScript = patchScript;
    }
    return self;
}

- (void)cancel {
    self.loginCancelled = YES;
    [self.loginTimer invalidate]; self.loginTimer = nil;
    [self.connection cancel];
    self.connection = nil;
    [self.relatedConnection cancel];
    self.relatedConnection = nil;
    [self.chartsConnection cancel];
    self.chartsConnection = nil;
}

- (void)deliverMovieDetail {
    NSData *script = self.script;
    if ([self.relatedScript length] > 0) {
        id json = [NSJSONSerialization JSONObjectWithData:script
            options:NSJSONReadingMutableContainers error:NULL];
        id artist = [NSJSONSerialization JSONObjectWithData:self.relatedScript
            options:NSJSONReadingMutableContainers error:NULL];
        NSUInteger injected = 0;
        if ([json isKindOfClass:[NSDictionary class]] &&
            [artist isKindOfClass:[NSDictionary class]]) {
            NSString *selfId = [[json objectForKey:@"id"] description];
            // kind=9 shape: {content:{componentName:lockup_grid,
            // content:[lockup_grid_cell movie...]}}
            id grid = [artist objectForKey:@"content"];
            if ([grid isKindOfClass:[NSDictionary class]] &&
                [[grid objectForKey:@"content"] isKindOfClass:[NSArray class]]) {
                NSMutableArray *movies = [NSMutableArray array];
                for (id item in [grid objectForKey:@"content"]) {
                    if ([item isKindOfClass:[NSMutableDictionary class]] &&
                        [[item objectForKey:@"kind"] isEqualToString:@"movie"] &&
                        ![[[item objectForKey:@"id"] description] isEqualToString:selfId]) {
                        NSMutableDictionary *cell = [NSMutableDictionary dictionaryWithDictionary:item];
                        [cell setObject:@"lockup" forKey:@"componentName"];
                        [movies addObject:cell];
                        if ([movies count] >= ASFXMaxSynthesizedItems) break;
                    }
                }
                if ([movies count] > 0) {
                    [json setObject:@{@"componentName": @"swoosh",
                                       @"title": @"\u6620\u753b",
                                       @"content": movies}
                             forKey:@"more-by"];
                    injected = [movies count];
                }
            }
            for (id comp in injected > 0 ? @[] : [artist objectForKey:@"stack"]) {
                if (![comp isKindOfClass:[NSDictionary class]]) continue;
                if (![[comp objectForKey:@"componentName"] isEqualToString:@"swoosh"]) continue;
                NSMutableArray *movies = [NSMutableArray array];
                for (id item in [comp objectForKey:@"content"]) {
                    if ([item isKindOfClass:[NSDictionary class]] &&
                        [[item objectForKey:@"kind"] isEqualToString:@"movie"] &&
                        ![[[item objectForKey:@"id"] description] isEqualToString:selfId])
                        [movies addObject:item];
                }
                if ([movies count] > 0) {
                    NSMutableDictionary *swoosh = [NSMutableDictionary dictionaryWithDictionary:comp];
                    [swoosh setObject:movies forKey:@"content"];
                    [json setObject:swoosh forKey:@"more-by"];
                    injected = [movies count];
                    break;
                }
            }
            if (injected > 0) {
                NSData *out = [NSJSONSerialization dataWithJSONObject:json options:0 error:NULL];
                if (out) script = out;
            }
        }
        ASFXFileLog(@"[iTunesStoreFix7] movie related injected=%lu artistBytes=%lu",
                    (unsigned long)injected, (unsigned long)[self.relatedScript length]);
        self.relatedScript = nil;
    }
    NSUInteger normalized = 0;
    NSData *body = ASFXNormalizedJSON(script, &normalized, YES);
    NSString *text = [[NSString alloc] initWithData:script encoding:NSUTF8StringEncoding];
    id rawJson = [NSJSONSerialization JSONObjectWithData:script options:0 error:NULL];
    if ([rawJson isKindOfClass:[NSDictionary class]])
        ASFXFileLog(@"[iTunesStoreFix7] movie/detail keys=%@ kind=%@",
            [[[(NSDictionary *)rawJson allKeys] sortedArrayUsingSelector:@selector(compare:)] componentsJoinedByString:@","],
            [(NSDictionary *)rawJson objectForKey:@"kind"] ?: @"(none)");
    ASFXFileLog(@"[iTunesStoreFix7] movie/detail relayed (%lu -> %lu bytes) normalized=%lu adamId=%d adamIds=%d minimumOSVersion=%d status=%ld url=%@",
                (unsigned long)[script length], (unsigned long)[body length],
                (unsigned long)normalized,
                [text rangeOfString:@"\"adamId\""].location != NSNotFound,
                [text rangeOfString:@"\"adamIds\""].location != NSNotFound,
                [text rangeOfString:@"minimumOSVersion"].location != NSNotFound,
                [self.response isKindOfClass:[NSHTTPURLResponse class]] ? (long)[(NSHTTPURLResponse *)self.response statusCode] : -1L,
                self.originalURL);
    id<NSURLProtocolClient> client = [self.owner client];
    [client URLProtocol:self.owner
     didReceiveResponse:ASFXResponseWithBodyLength(self.response, [body length])
     cacheStoragePolicy:NSURLCacheStorageNotAllowed];
    [client URLProtocol:self.owner didLoadData:body];
    [client URLProtocolDidFinishLoading:self.owner];
    self.response = nil; self.script = nil;
}

- (void)deliverFeatured {
    NSData *script = self.script;
    if ([self.chartsScript length] > 0) {
        id json = [NSJSONSerialization JSONObjectWithData:script
            options:NSJSONReadingMutableContainers error:NULL];
        id charts = [NSJSONSerialization JSONObjectWithData:self.chartsScript
            options:NSJSONReadingMutableContainers error:NULL];
        NSUInteger sections = 0, items = 0;
        if ([json isKindOfClass:[NSMutableDictionary class]] &&
            [charts isKindOfClass:[NSDictionary class]] &&
            [[json objectForKey:@"stack"] isKindOfClass:[NSMutableArray class]]) {
            NSMutableArray *stack = [json objectForKey:@"stack"];
            for (id chart in [charts objectForKey:@"charts"]) {
                if (![chart isKindOfClass:[NSDictionary class]]) continue;
                NSMutableArray *lockups = [NSMutableArray array];
                for (id item in [chart objectForKey:@"content"]) {
                    if ([item isKindOfClass:[NSMutableDictionary class]] &&
                        [[item objectForKey:@"kind"] isEqualToString:@"audiobook"]) {
                        NSMutableDictionary *cell = [NSMutableDictionary dictionaryWithDictionary:item];
                        [cell setObject:@"lockup" forKey:@"componentName"];
                        [lockups addObject:cell];
                        if ([lockups count] >= ASFXMaxSynthesizedItems) break;
                    }
                }
                if ([lockups count] == 0) continue;
                NSMutableDictionary *swoosh = [NSMutableDictionary dictionaryWithObjectsAndKeys:
                    @"swoosh", @"componentName", lockups, @"content", nil];
                if ([[chart objectForKey:@"title"] isKindOfClass:[NSString class]])
                    [swoosh setObject:[chart objectForKey:@"title"] forKey:@"title"];
                if ([[chart objectForKey:@"seeAllUrl"] isKindOfClass:[NSString class]])
                    [swoosh setObject:[chart objectForKey:@"seeAllUrl"] forKey:@"url"];
                [stack addObject:swoosh];
                sections++; items += [lockups count];
                if (sections >= ASFXMaxSynthesizedSections) break;
            }
            if (sections > 0) {
                NSData *out = [NSJSONSerialization dataWithJSONObject:json options:0 error:NULL];
                if (out) script = out;
            }
        }
        ASFXFileLog(@"[iTunesStoreFix7] audiobook grouping injected sections=%lu items=%lu genreId=%@ chartsBytes=%lu",
                    (unsigned long)sections, (unsigned long)items,
                    [json isKindOfClass:[NSDictionary class]] ? [json objectForKey:@"genreId"] : nil,
                    (unsigned long)[self.chartsScript length]);
        self.chartsScript = nil;
    }
    NSUInteger normalized = 0;
    NSData *body = ASFXNormalizedJSON(script, &normalized, NO);
    NSString *text = [[NSString alloc] initWithData:body encoding:NSUTF8StringEncoding];
    ASFXFileLog(@"[iTunesStoreFix7] featured/detail relayed (%lu bytes) ja-jp=%d en-us=%d PopularApps=%d normalized=%lu",
                (unsigned long)[body length],
                [text rangeOfString:@"ja-jp"].location != NSNotFound,
                [text rangeOfString:@"en-us"].location != NSNotFound,
                [text rangeOfString:@"Popular Apps"].location != NSNotFound, (unsigned long)normalized);
    id<NSURLProtocolClient> client = [self.owner client];
    [client URLProtocol:self.owner
     didReceiveResponse:ASFXResponseWithBodyLength(self.response, [body length])
     cacheStoragePolicy:NSURLCacheStorageNotAllowed];
    [client URLProtocol:self.owner didLoadData:body];
    [client URLProtocolDidFinishLoading:self.owner];
    self.response = nil; self.script = nil;
}

// Dispatch on the relay kind once the main body is fully buffered.
// Featured/movie may first start a secondary fetch (charts/related)
// and return; that fetch's completion calls deliver* directly.
- (void)deliverScriptIfComplete {
    if (!self.scriptFinished)
        return;

    // --- Featured / grouping (audiobook synthesis gate inside) ---
    if (self.featuredStorefront) {
        // Audiobook Featured/category: server stack has no
        // swoosh sections, so synthesize them from the viewTop
        // charts for this genreId (chart_row items already have
        // lockup shape). Content-gated on the audiobook genre
        // tree; MV Featured is excluded when the relay is set up.
        if (self.audiobookFeatured && !self.chartsAttempted) {
            self.chartsAttempted = YES;
            id json = [NSJSONSerialization JSONObjectWithData:self.script
                options:NSJSONReadingMutableContainers error:NULL];
            BOOL hasSwoosh = NO;
            NSString *genreId = nil;
            if ([json isKindOfClass:[NSDictionary class]]) {
                if ([[json objectForKey:@"genreId"] isKindOfClass:[NSString class]])
                    genreId = [json objectForKey:@"genreId"];
                for (id comp in [json objectForKey:@"stack"])
                    if ([comp isKindOfClass:[NSDictionary class]] &&
                        [[comp objectForKey:@"componentName"] isEqualToString:@"swoosh"])
                        hasSwoosh = YES;
            }
            if (!hasSwoosh && [genreId hasPrefix:ASFXAudiobookGenreIdPrefix]) {
                NSString *cc = nil;
                for (NSString *pair in [[self.originalURL query] ?: @"" componentsSeparatedByString:@"&"])
                    if ([pair hasPrefix:@"cc="]) cc = [pair substringFromIndex:3];
                NSString *abs = [NSString stringWithFormat:
                    @"https://apps.apple.com/WebObjects/MZStore.woa/wa/viewTop?%@genreId=%@&dataOnly=true",
                    cc ? [NSString stringWithFormat:@"cc=%@&", cc] : @"", genreId];
                NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:abs]];
                NSDictionary *headers = [self.owner.request allHTTPHeaderFields];
                for (NSString *key in headers)
                    [req setValue:[headers objectForKey:key] forHTTPHeaderField:key];
                [req setCachePolicy:NSURLRequestReloadIgnoringLocalCacheData];
                [NSURLProtocol setProperty:@YES forKey:ASFXRelayMarker inRequest:req];
                [NSURLProtocol setProperty:@YES forKey:@"StorefrontHandled" inRequest:req];
                self.chartsScript = [NSMutableData data];
                self.chartsConnection = [[NSURLConnection alloc] initWithRequest:req
                                                                          delegate:self
                                                                  startImmediately:YES];
                ASFXFileLog(@"[iTunesStoreFix7] audiobook charts fetch: %@", abs);
                return;
            }
        }
        [self deliverFeatured];
        return;
    }
    // --- Movie / music-video detail (related synthesis inside) ---
    if (self.movieDetail) {
        // Related tab: modern movie JSON has no related/more-by,
        // so fetch the director's artist page (kind=9 returns a
        // JSON lockup_grid of their movies; the plain dataOnly
        // URL can redirect to HTML) and inject it as "more-by".
        if (!self.relatedAttempted) {
            self.relatedAttempted = YES;
            id json = [NSJSONSerialization JSONObjectWithData:self.script
                options:NSJSONReadingMutableContainers error:NULL];
            NSString *artistUrl = nil;
            if ([json isKindOfClass:[NSDictionary class]] &&
                [[json objectForKey:@"kind"] isEqualToString:@"movie"] &&
                [json objectForKey:@"related"] == nil &&
                [json objectForKey:@"more-by"] == nil)
                artistUrl = [json objectForKey:@"artistUrl"];
            if ([artistUrl isKindOfClass:[NSString class]] && [artistUrl length] > 0) {
                NSString *abs = [artistUrl stringByAppendingFormat:@"%@kind=9&force7=true&dataOnly=true",
                    [artistUrl rangeOfString:@"?"].location == NSNotFound ? @"?" : @"&"];
                NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:abs]];
                NSDictionary *headers = [self.owner.request allHTTPHeaderFields];
                for (NSString *key in headers)
                    [req setValue:[headers objectForKey:key] forHTTPHeaderField:key];
                [req setCachePolicy:NSURLRequestReloadIgnoringLocalCacheData];
                [NSURLProtocol setProperty:@YES forKey:ASFXRelayMarker inRequest:req];
                [NSURLProtocol setProperty:@YES forKey:@"StorefrontHandled" inRequest:req];
                self.relatedScript = [NSMutableData data];
                self.relatedConnection = [[NSURLConnection alloc] initWithRequest:req
                                                                          delegate:self
                                                                  startImmediately:YES];
                ASFXFileLog(@"[iTunesStoreFix7] movie related fetch: %@", abs);
                return;
            }
        }
        [self deliverMovieDetail];
        return;
    }
    // --- p7bootstrap JS patch ---
    if (self.p7Bootstrap) {
        NSUInteger n1 = 0, n2 = 0, n3 = 0;
        NSData *body = ASFXPatchP7Bootstrap(self.script, &n1, &n2, &n3);
        ASFXFileLog(@"[iTunesStoreFix7] p7bootstrap patched (%lu -> %lu bytes) newElement=%lu getBag=%lu managed=%lu",
                    (unsigned long)[self.script length], (unsigned long)[body length],
                    (unsigned long)n1, (unsigned long)n2, (unsigned long)n3);
        id<NSURLProtocolClient> client = [self.owner client];
        [client URLProtocol:self.owner didReceiveResponse:ASFXResponseWithBodyLength(self.response, [body length]) cacheStoragePolicy:NSURLCacheStorageNotAllowed];
        [client URLProtocol:self.owner didLoadData:body];
        [client URLProtocolDidFinishLoading:self.owner];
        self.response = nil; self.script = nil;
        return;
    }
    // --- Product-page template patch (polyfill + cache-bust) ---
    if (self.productPage) {
        NSData *body = ASFXProductPagePatched(self.script);
        ASFXFileLog(@"[iTunesStoreFix7] product page patch injected (%lu -> %lu bytes)",
                    (unsigned long)[self.script length], (unsigned long)[body length]);
        id<NSURLProtocolClient> client = [self.owner client];
        [client URLProtocol:self.owner didReceiveResponse:ASFXResponseWithBodyLength(self.response, [body length]) cacheStoragePolicy:NSURLCacheStorageNotAllowed];
        [client URLProtocol:self.owner didLoadData:body];
        [client URLProtocolDidFinishLoading:self.owner];
        self.response = nil; self.script = nil;
        return;
    }
    // --- Preview overlay CSS/fallback ---
    if (self.previewOverlay) {
        NSData *body = ASFXPreviewOverlayStyled(self.script);
        ASFXFileLog(@"[iTunesStoreFix7] preview overlay style injected (%lu -> %lu bytes)",
                    (unsigned long)[self.script length], (unsigned long)[body length]);
        id<NSURLProtocolClient> client = [self.owner client];
        [client URLProtocol:self.owner
         didReceiveResponse:ASFXResponseWithBodyLength(self.response, [body length])
         cacheStoragePolicy:NSURLCacheStorageNotAllowed];
        [client URLProtocol:self.owner didLoadData:body];
        [client URLProtocolDidFinishLoading:self.owner];
        self.response = nil;
        self.script = nil;
        return;
    }

    // --- Storefront bootstrap script (dv6 -> dv7 leaf rewrite) ---
    NSData *body = ASFXScriptWithEmptyPageNotice(self.script);

    id<NSURLProtocolClient> client = [self.owner client];
    [client URLProtocol:self.owner
     didReceiveResponse:ASFXResponseWithBodyLength(self.response, [body length])
     cacheStoragePolicy:NSURLCacheStorageNotAllowed];
    [client URLProtocol:self.owner didLoadData:body];
    [client URLProtocolDidFinishLoading:self.owner];

    self.response = nil;
    self.script = nil;
}

- (NSURLRequest *)connection:(NSURLConnection *)connection
          willSendRequest:(NSURLRequest *)request
         redirectResponse:(NSURLResponse *)redirectResponse {
    NSURL *alternate = ASFXStorefrontURL(request.URL);
#ifdef ASFX_VERBOSE_URL_LOG
    ASFX_BVLOG(@"[iTunesStoreFix7] url-log relay redirect url=%@ alternate=%@ status=%ld",
               ASFXBridgeTrunc(request.URL),
               ASFXBridgeTrunc(alternate),
               [redirectResponse isKindOfClass:[NSHTTPURLResponse class]] ? (long)[(NSHTTPURLResponse *)redirectResponse statusCode] : -1L);
#endif
    NSMutableURLRequest *forwarded = [request mutableCopy];
    if (alternate)
        forwarded.URL = alternate;
    [NSURLProtocol setProperty:@YES forKey:ASFXRelayMarker inRequest:forwarded];
    // StorefrontHandled disables X7's bundled-storefront
    // interceptor for our relay fetches (see startLoading).
    [NSURLProtocol setProperty:@YES forKey:@"StorefrontHandled" inRequest:forwarded];
    return forwarded;
}

- (void)connection:(NSURLConnection *)connection
 didReceiveResponse:(NSURLResponse *)response {
#ifdef ASFX_VERBOSE_URL_LOG
    ASFX_BVLOG(@"[iTunesStoreFix7] url-log relay response status=%ld contentType=%@ expectedLen=%lld url=%@ original=%@",
               [response isKindOfClass:[NSHTTPURLResponse class]] ? (long)[(NSHTTPURLResponse *)response statusCode] : -1L,
               [response MIMEType], [response expectedContentLength],
               ASFXBridgeTrunc([response URL]), ASFXBridgeTrunc(self.originalURL));
#endif
    if (connection == self.relatedConnection) {
        if ([response isKindOfClass:[NSHTTPURLResponse class]] &&
            [(NSHTTPURLResponse *)response statusCode] != 200) {
            [self.relatedConnection cancel];
            self.relatedConnection = nil;
            self.relatedScript = nil;
            [self deliverMovieDetail];
        }
        return;
    }
    if (connection == self.chartsConnection) {
        if ([response isKindOfClass:[NSHTTPURLResponse class]] &&
            [(NSHTTPURLResponse *)response statusCode] != 200) {
            [self.chartsConnection cancel];
            self.chartsConnection = nil;
            self.chartsScript = nil;
            [self deliverFeatured];
        }
        return;
    }
    NSURLResponse *visibleResponse = response;
    if ([response isKindOfClass:[NSHTTPURLResponse class]]) {
        NSHTTPURLResponse *http = (NSHTTPURLResponse *)response;
        visibleResponse = [[NSHTTPURLResponse alloc]
            initWithURL:self.originalURL
            statusCode:[http statusCode]
            HTTPVersion:@"HTTP/1.1"
            headerFields:[http allHeaderFields]];
    }

    if (self.script) {
        [self.script setLength:0];
        self.response = visibleResponse;
        return;
    }

    [[self.owner client] URLProtocol:self.owner
                  didReceiveResponse:visibleResponse
                  cacheStoragePolicy:NSURLCacheStorageNotAllowed];
}

- (void)connection:(NSURLConnection *)connection didReceiveData:(NSData *)data {
    if (connection == self.relatedConnection) {
        [self.relatedScript appendData:data];
        return;
    }
    if (connection == self.chartsConnection) {
        [self.chartsScript appendData:data];
        return;
    }
    if (self.patchScript) {
        data = ASFXPatchStorefrontScript(data);
    }
    if (self.script) {
        [self.script appendData:data];
        return;
    }
    [[self.owner client] URLProtocol:self.owner didLoadData:data];
}

- (void)startLoginRelayWithRequest:(NSURLRequest *)request {
    NSMutableURLRequest *primary = [request mutableCopy];
    NSData *body = [request HTTPBody];
    if (body) [primary setHTTPBody:body];
    self.loginEndpoints = [NSMutableArray arrayWithObject:primary];
    NSMutableURLRequest *alt = ASFXAlternateLoginRequest(request);
    if (alt) {
        NSData *altBody = [alt HTTPBody] ?: body;
        if (altBody) [alt setHTTPBody:altBody];
        [self.loginEndpoints addObject:alt];
    }
    NSUInteger n = [self.loginEndpoints count];
    self.loginFailures = [NSMutableArray array];
    self.loginDropped = [NSMutableArray array];
    self.loginNotBefore = [NSMutableArray array];
    for (NSUInteger i = 0; i < n; i++) {
        [self.loginFailures addObject:@0];
        [self.loginDropped addObject:@NO];
        [self.loginNotBefore addObject:@0];
    }
    self.loginIndex = 0;
    self.loginDeadline = CFAbsoluteTimeGetCurrent() + 75.0;
    [self startLoginAttempt];
}

- (void)startLoginAttempt {
    self.loginTimer = nil;
    if (self.loginCancelled) return;
    NSMutableURLRequest *req =
        [[self.loginEndpoints objectAtIndex:self.loginIndex] mutableCopy];
    [req setCachePolicy:NSURLRequestReloadIgnoringLocalCacheData];
    [req setValue:@"identity" forHTTPHeaderField:@"Accept-Encoding"];
    [req setValue:@"close" forHTTPHeaderField:@"Connection"];
    NSTimeInterval left = self.loginDeadline - CFAbsoluteTimeGetCurrent();
    [req setTimeoutInterval:MIN(20.0, MAX(left, 1.0))];
    [NSURLProtocol setProperty:@YES forKey:ASFXRelayMarker inRequest:req];
    self.script = [NSMutableData data];
    self.response = nil;
    self.connection = [[NSURLConnection alloc] initWithRequest:req
                                                        delegate:self
                                                startImmediately:YES];
}

- (void)deliverLoginResponse:(NSURLResponse *)response body:(NSData *)body {
    id<NSURLProtocolClient> client = [self.owner client];
    [client URLProtocol:self.owner didReceiveResponse:response
        cacheStoragePolicy:NSURLCacheStorageNotAllowed];
    if ([body length]) [client URLProtocol:self.owner didLoadData:body];
    [client URLProtocolDidFinishLoading:self.owner];
}

- (void)loginAttemptFinishedWithError:(NSError *)error {
    NSInteger status = [self.response isKindOfClass:[NSHTTPURLResponse class]]
        ? [(NSHTTPURLResponse *)self.response statusCode] : 0;
    NSData *body = self.script ?: [NSData data];
    BOOL accepted = !error && status != 0 && ASFXIsStoreAnswer(status, body);
    ASFXFileLog(@"[iTunesStoreFix7] login relay endpoint=%lu status=%ld error=%ld bytes=%lu%@",
                (unsigned long)self.loginIndex, (long)status,
                (long)[error code], (unsigned long)[body length],
                accepted ? @" accepted" : @"");
    self.connection = nil;
    if (accepted) { [self deliverLoginResponse:self.response body:body]; return; }
    if (!error && status != 0) {
        self.loginLastResponse = self.response;
        self.loginLastBody = [body copy];
    }
    NSUInteger idx = self.loginIndex;
    NSUInteger failures =
        [[self.loginFailures objectAtIndex:idx] unsignedIntegerValue] + 1;
    [self.loginFailures replaceObjectAtIndex:idx
        withObject:[NSNumber numberWithUnsignedInteger:failures]];
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if (status == 404)
        [self.loginDropped replaceObjectAtIndex:idx withObject:@YES];
    if (status == 429) {
        NSString *ra = [(NSHTTPURLResponse *)self.response
            allHeaderFields][@"Retry-After"];
        [self.loginNotBefore replaceObjectAtIndex:idx
            withObject:[NSNumber numberWithDouble:now + [ra doubleValue] + 0.5]];
    }
    // Choose next: quick retries (3) on current, then untried
    // alternate, then alternate every 8s until deadline.
    NSUInteger next = idx; CFAbsoluteTime start = now;
    BOOL dropped = [[self.loginDropped objectAtIndex:idx] boolValue];
    double notBefore = [[self.loginNotBefore objectAtIndex:idx] doubleValue];
    if (!dropped && failures < 3) {
        start = MAX(now + 0.5 * failures, notBefore);
        if (start - now > 8.0) start = now; else goto schedule;
    }
    {
        BOOL found = NO;
        for (NSUInteger i = 0; i < [self.loginEndpoints count]; i++) {
            if ([[self.loginFailures objectAtIndex:i] unsignedIntegerValue] == 0) {
                next = i; start = now; found = YES; break;
            }
        }
        if (!found) {
            if (!self.loginLastResponse) goto giveup;
            CFAbsoluteTime best = 0;
            for (NSUInteger i = 0; i < [self.loginEndpoints count]; i++) {
                if ([[self.loginDropped objectAtIndex:i] boolValue]) continue;
                CFAbsoluteTime cand = MAX(now + 8.0,
                    [[self.loginNotBefore objectAtIndex:i] doubleValue]);
                if (!found || cand < best ||
                    (cand == best && next == idx)) {
                    next = i; best = cand; found = YES;
                }
            }
            if (!found) goto giveup;
            start = best;
        }
    }
schedule:
    if (start + 5.0 > self.loginDeadline) goto giveup;
    self.loginIndex = next;
    self.loginTimer = [NSTimer timerWithTimeInterval:MAX(start - now, 0.01)
        target:self selector:@selector(startLoginAttempt)
        userInfo:nil repeats:NO];
    [[NSRunLoop currentRunLoop] addTimer:self.loginTimer
                                 forMode:NSRunLoopCommonModes];
    return;
giveup:
    ASFXFileLog(@"[iTunesStoreFix7] login relay giving up");
    if (self.loginLastResponse) {
        [self deliverLoginResponse:self.loginLastResponse
                              body:self.loginLastBody];
    } else {
        [[self.owner client] URLProtocol:self.owner
            didFailWithError:error ?: [NSError errorWithDomain:NSURLErrorDomain
                code:NSURLErrorCannotConnectToHost userInfo:nil]];
    }
}

- (void)connectionDidFinishLoading:(NSURLConnection *)connection {
#ifdef ASFX_VERBOSE_URL_LOG
    ASFX_BVLOG(@"[iTunesStoreFix7] url-log relay finish scriptLen=%lu original=%@",
               (unsigned long)[self.script length], ASFXBridgeTrunc(self.originalURL));
#endif
    if (connection == self.relatedConnection) {
        self.relatedConnection = nil;
        [self deliverMovieDetail];
        return;
    }
    if (connection == self.chartsConnection) {
        self.chartsConnection = nil;
        [self deliverFeatured];
        return;
    }
    if (self.loginRelay) {
        [self loginAttemptFinishedWithError:nil];
        return;
    }
    if (self.script) {
        self.connection = nil;
        self.scriptFinished = YES;
        [self deliverScriptIfComplete];
        return;
    }

    [[self.owner client] URLProtocolDidFinishLoading:self.owner];
    self.connection = nil;
}

- (void)connection:(NSURLConnection *)connection didFailWithError:(NSError *)error {
#ifdef ASFX_VERBOSE_URL_LOG
    ASFX_BVLOG(@"[iTunesStoreFix7] url-log relay FAIL error=%@ original=%@",
               ASFXBridgeTrunc(error),
               ASFXBridgeTrunc(self.originalURL));
#endif
    if (connection == self.relatedConnection) {
        ASFXFileLog(@"[iTunesStoreFix7] movie related fetch failed: %@", error);
        self.relatedConnection = nil;
        self.relatedScript = nil;
        [self deliverMovieDetail];
        return;
    }
    if (connection == self.chartsConnection) {
        ASFXFileLog(@"[iTunesStoreFix7] audiobook charts fetch failed: %@", error);
        self.chartsConnection = nil;
        self.chartsScript = nil;
        [self deliverFeatured];
        return;
    }
    if (self.loginRelay) {
        [self loginAttemptFinishedWithError:error];
        return;
    }
    [[self.owner client] URLProtocol:self.owner didFailWithError:error];
    self.connection = nil;
}

@end
@implementation ASFXBootstrapBridge

+ (void)install {
    static BOOL installed = NO;
    if (installed)
        return;

    installed = YES;
    [NSURLProtocol registerClass:self];
}

+ (BOOL)canInitWithRequest:(NSURLRequest *)request {
    if ([NSURLProtocol propertyForKey:ASFXRelayMarker inRequest:request]) {
#ifdef ASFX_VERBOSE_URL_LOG
        ASFX_BVLOG(@"[iTunesStoreFix7] url-log bridge canInit=NO (relay marker) url=%@", ASFXBridgeTrunc(request.URL));
#endif
        return NO;
    }
    NSURL *alternate = ASFXStorefrontURL(request.URL);
    BOOL patch = ASFXNeedsStorefrontScriptPatch(request.URL);
    BOOL result = alternate != nil || patch || ASFXIsPreviewOverlayURL(request.URL) ||
                  ASFXIsFeaturedStorefrontURL(request.URL) || ASFXIsMovieDetailDataURL(request.URL) ||
                  ASFXIsProductPageTemplateURL(request.URL) || ASFXIsBeaconURL(request.URL) ||
                  ASFXIsP7BootstrapURL(request.URL) || ASFXIsLoginRelayURL(request.URL);
#ifdef ASFX_VERBOSE_URL_LOG
    ASFX_BVLOG(@"[iTunesStoreFix7] url-log bridge canInit=%d alternate=%@ patchScript=%d url=%@",
               result, ASFXBridgeTrunc(alternate), patch, ASFXBridgeTrunc(request.URL));
#endif
    return result;
}

+ (NSURLRequest *)canonicalRequestForRequest:(NSURLRequest *)request {
    return request;
}

- (void)startLoading {
    NSURL *sourceURL = self.request.URL;
#ifdef ASFX_VERBOSE_URL_LOG
    ASFX_BVLOG(@"[iTunesStoreFix7] url-log bridge startLoading method=%@ url=%@",
               [self.request HTTPMethod], ASFXBridgeTrunc(sourceURL));
#endif
    // --- Classify the request ---
    NSURL *alternateURL = ASFXStorefrontURL(sourceURL);
    BOOL patchScript = ASFXNeedsStorefrontScriptPatch(sourceURL);
    BOOL previewOverlay = ASFXIsPreviewOverlayURL(sourceURL);
    BOOL featured = ASFXIsFeaturedStorefrontURL(sourceURL);
    BOOL movieDetail = ASFXIsMovieDetailDataURL(sourceURL);
    BOOL productPage = ASFXIsProductPageTemplateURL(sourceURL);
    BOOL p7Bootstrap = ASFXIsP7BootstrapURL(sourceURL);
    BOOL loginRelay = ASFXIsLoginRelayURL(sourceURL);
    if (ASFXIsBeaconURL(sourceURL)) {
        NSString *q = [sourceURL query] ?: @"";
        NSString *m = [q hasPrefix:@"m="] ? [q substringFromIndex:2] : q;
        ASFXFileLog(@"[iTunesStoreFix7] movie diag beacon: %@",
            [m stringByReplacingPercentEscapesUsingEncoding:NSUTF8StringEncoding] ?: m);
        NSHTTPURLResponse *resp = [[NSHTTPURLResponse alloc] initWithURL:sourceURL
            statusCode:200 HTTPVersion:@"HTTP/1.1"
            headerFields:@{@"Content-Type": @"image/gif", @"Content-Length": @"0"}];
        [[self client] URLProtocol:self didReceiveResponse:resp
            cacheStoragePolicy:NSURLCacheStorageNotAllowed];
        [[self client] URLProtocolDidFinishLoading:self];
        return;
    }
    if (!alternateURL && !patchScript && !previewOverlay && !featured && !movieDetail && !productPage && !p7Bootstrap && !loginRelay) {
        NSError *error = [NSError errorWithDomain:@"AppStoreFix"
                                             code:1001
                                         userInfo:@{
                                             NSLocalizedDescriptionKey:
                                                 @"Could not construct storefront bootstrap URL"
                                         }];
        [[self client] URLProtocol:self didFailWithError:error];
        return;
    }

    ASFXFileLog(@"[iTunesStoreFix7] storefront resource relay: %@%@",
          sourceURL, alternateURL ? [NSString stringWithFormat:@" -> %@", alternateURL] : @" (script patch)");

    // --- Build the relay (re-fetch) request ---
    NSMutableURLRequest *forwarded = [self.request mutableCopy];
    if (alternateURL)
        forwarded.URL = alternateURL;
    if (featured) {
        // Sync with device/account storefront; never force a region.
        NSString *headerSource = nil, *ccSource = nil;
        NSString *header = ASFXResolvedStoreFrontHeader(self.request, &headerSource);
        NSString *cc = ASFXResolvedCountryCode(self.request, header, &ccSource);
        if (header != nil)
            [forwarded setValue:header forHTTPHeaderField:@"X-Apple-Store-Front"];
        if (cc != nil)
            forwarded.URL = ASFXURLWithCountryCode(forwarded.URL, cc);
        // Relay via apps.apple.com (byte-identical response) so
        // X7's interceptor, which only matches itunes.apple.com
        // storeFront, cannot serve its bundled US storefront.json
        // to our relay fetch. StorefrontHandled is X7's own key.
        [NSURLProtocol setProperty:@YES forKey:@"StorefrontHandled" inRequest:forwarded];
        // Cache-buster so an on-device interceptor/cache keyed on the
        // plain storeFront URL cannot serve stale foreign content for
        // our relay fetch. Server ignores unknown query params here.
        NSString *abs = [[forwarded URL] absoluteString];
        abs = [abs stringByAppendingFormat:@"%@asfxcb=%lld",
            [abs rangeOfString:@"?"].location == NSNotFound ? @"?" : @"&",
            (long long)[[NSDate date] timeIntervalSince1970]];
        forwarded.URL = [NSURL URLWithString:abs] ?: forwarded.URL;
        [forwarded setCachePolicy:NSURLRequestReloadIgnoringLocalCacheData];
        ASFXFileLog(@"[iTunesStoreFix7] featured/detail intercept: %@ -> %@ header=%@ (%@) cc=%@ (%@)",
                    sourceURL, forwarded.URL, header ?: @"(unchanged)", headerSource,
                    cc ?: @"(unchanged)", ccSource);
    }
    [NSURLProtocol setProperty:@YES forKey:ASFXRelayMarker inRequest:forwarded];

    // --- Configure the relay for this kind ---
    ASFXStorefrontRelay *relay = [[ASFXStorefrontRelay alloc] initWithOwner:self
                                                                 originalURL:sourceURL
                                                                 patchScript:patchScript];
    self.relay = relay;
    if (featured) {
        relay.featuredStorefront = YES;
        // Any MobileStore grouping fetch may be audiobook
        // Featured/category; the genreId gate decides. MV
        // Featured is excluded up front.
        relay.audiobookFeatured =
            [[sourceURL path] hasSuffix:@"/wa/viewGrouping"] &&
            ![ASFXQueryParameter(sourceURL, @"id") isEqualToString:ASFXMusicVideoGroupingId];
        relay.script = [NSMutableData data];
    }
    if (movieDetail) {
        // Same-URL buffered relay; keep original headers/path.
        NSData *body = [self.request HTTPBody];
        if (body != nil)
            [forwarded setHTTPBody:body];
        [NSURLProtocol setProperty:@YES forKey:@"StorefrontHandled" inRequest:forwarded];
        [forwarded setCachePolicy:NSURLRequestReloadIgnoringLocalCacheData];
        ASFXFileLog(@"[iTunesStoreFix7] movie/detail intercept: %@", sourceURL);
        relay.movieDetail = YES;
        relay.script = [NSMutableData data];
    }
    if (productPage) {
        [NSURLProtocol setProperty:@YES forKey:@"StorefrontHandled" inRequest:forwarded];
        [forwarded setCachePolicy:NSURLRequestReloadIgnoringLocalCacheData];
        relay.productPage = YES;
        relay.script = [NSMutableData data];
    }
    if (p7Bootstrap) {
        [NSURLProtocol setProperty:@YES forKey:@"StorefrontHandled" inRequest:forwarded];
        [forwarded setCachePolicy:NSURLRequestReloadIgnoringLocalCacheData];
        relay.p7Bootstrap = YES;
        relay.script = [NSMutableData data];
    }
    if (previewOverlay) {
        // Buffer the whole HTML document; deliver once with corrected
        // Content-Length and no Content-Encoding (NSURLConnection has
        // already decompressed the body).
        relay.previewOverlay = YES;
        relay.script = [NSMutableData data];
    }
    if (loginRelay) {
        // Hand the original login request to the relay, which
        // alternates endpoints and retries (see ASFXLoginRelay
        // notes above) before delivering a response.
        relay.loginRelay = YES;
        relay.script = [NSMutableData data];
        [relay startLoginRelayWithRequest:self.request];
        return;
    }
    relay.connection = [[NSURLConnection alloc] initWithRequest:forwarded
                                                        delegate:relay
                                                startImmediately:YES];
}

- (void)stopLoading {
    [self.relay cancel];
    self.relay = nil;
}
@end

