#import "ASFXBootstrapBridge.h"
#import "ASFXFileLog.h"
#import "ASFXStoreCompatibility.h"

// v0.22.0 verbose URL logging (diagnostic)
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
static const double ASFXCoreFoundationVersionIOS7 = 847.20;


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

// v2.1.0-alpha1: preview overlay bar fix.
// The overlay lockup renders (player-control/stop button is visible) but
// title/artist/buy are invisible: p7bootstrap.css sets
// ".preview-overlay .content .lockup.row ul li{color:#fff}" and only the
// ".iphone.preview-overlay ..." rules (body class added by JS) turn the
// text black on the white bar; .buy also stacks below .info inside the
// 44px-high overlay and is clipped. Fix with CSS only, injected into the
// single viewPreviewOverlay HTML document, fully buffered with a
// corrected Content-Length. No JS injection (alpha3/alpha4 crashed:
// handler+console wrap+beacon flood into every storefront .js / HTML).
static BOOL ASFXIsPreviewOverlayURL(NSURL *url) {
    return [[url path] hasSuffix:@"viewPreviewOverlay"];
}

// v2.1.1-alpha2: App Store Featured shows US/English/USD while every
// logged request already carries JP storefront (143462-9,21) and
// cc=jp, and the real server returns ja-jp/JP content for
// storeFront -> viewGrouping?cc=jp&id=25209 (verified 2026-12-18).
// So US content is served on-device (X7 StoreFrontInterceptor bundled
// storefront.json and/or cache), not by the server. Intercept
// storeFront / featured viewGrouping ourselves and relay-fetch the
// real response, buffered, no cache.
// v2.1.1-alpha3: alpha2 forced JP; now sync with the device/account
// storefront setting (request header -> observed -> bag -> untouched;
// cc from storefront ID / bag / locale / request). No forced region.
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
    // v2.2.0-alpha7: on-device audiobook Featured data request is
    // books.apple.com/.../viewGrouping?cc=jp&id=1019&dataOnly=true
    // (log 2026-12-20 16:53, alpha6: canInit=0, injection never
    // fired; the alpha5 itunes.apple.com sighting was the odd one).
    // books returns byte-identical JSON (3407 bytes, verified).
    // Allow books only for the MobileStore grouping branch below.
    BOOL booksHost = [host isEqualToString:@"books.apple.com"];
    if (!booksHost &&
        ![host isEqualToString:@"itunes.apple.com"] &&
        ![host isEqualToString:@"apps.apple.com"])
        return NO;
    NSString *path = [url path];
    if ([path hasSuffix:@"/wa/storeFront"] ||
        [path hasSuffix:@"/wa/pandaStoreFront"])
        return YES;
    // v2.1.1-alpha7: Featured "See All" opens viewRoom (fcId=...),
    // and section/category links open viewGrouping (other ids) /
    // viewGenre / viewFeature / viewMultiRoom. Those detail pages
    // were blank for the same reason (string adamId/adamIds +
    // modern minimumOSVersion). Relay+normalize them too, App Store
    // process only so iTunes music grouping pages stay untouched.
    // v2.2.0-alpha5: audiobook (id=1019) / music-video (id=1028)
    // Featured grouping in MobileStore: same relay+normalize.
    // Server audiobook stack is billboard-only (verified
    // 2026-12-20, 3407 bytes), so this cannot invent sections,
    // but normalized lockups/billboard at least render.
    // dataOnly=true required so the HTML shell request
    // (selected-tab-index=0, also books.apple.com) stays untouched;
    // only the JSON data fetch is relayed/injected.
    // v2.2.0-alpha8: audiobook category pages are blank the same
    // way (device log 2026-12-20 16:57-16:59: category tap ->
    // books.apple.com/jp/genre/.../id50000052?dataOnly=true ->
    // books viewGrouping id=21803 dataOnly, canInit=0; segmented
    // control re-requests the same grouping via itunes.apple.com).
    // Server category grouping JSON is ~1.7KB with stack=[] and
    // genreId=500000xx (verified 2026-12-20: nonfiction 21803/
    // 50000052, mystery 21759/50000051, business 21561/50000043,
    // SF/fantasy 21891/50000055, fiction 21671/50000040), while
    // viewTop for that genreId returns one chart of audiobooks.
    // So relay every books-host grouping data fetch (in
    // MobileStore that host is the audiobook section) plus the
    // itunes/apps-host 21xxx grouping ids the segmented control
    // uses; synthesis itself is content-gated on genreId 500000xx
    // with no swoosh (see deliverScriptIfComplete), so a stray
    // non-audiobook page only gets relay+normalize. Movie
    // (id=29278) / podcast (id=1027) grouping stays untouched.
    if ([[[NSBundle mainBundle] bundleIdentifier] isEqualToString:@"com.apple.MobileStore"] &&
        [path hasSuffix:@"/wa/viewGrouping"] &&
        [[url query] ?: @"" rangeOfString:@"dataOnly=true"].location != NSNotFound) {
        NSString *groupingId = ASFXQueryParameter(url, @"id");
        NSInteger groupingNumber = [groupingId integerValue];
        if (booksHost ||
            [groupingId isEqualToString:@"1019"] ||
            [groupingId isEqualToString:@"1028"] ||
            (groupingNumber >= 21000 && groupingNumber <= 21999))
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

// v2.2.0-alpha1: movie detail blank (device log 2026-12-20,
// id950560363). The product-page data request
//   /<cc>/movie/<slug>/id<adamId>?force7=true&dataOnly=true
// and the reviews tab request
//   /<cc>/customer-reviews/id<adamId>?displayable-kind=9&...
// both had bridge canInit=0, i.e. raw modern server JSON reached
// the iOS 7 JS un-normalized, while the App Store Featured/detail
// pages only render after relay+normalize (string adamId/adamIds,
// modern minimumOSVersion). Top lockup/artwork rendered, detail
// lower half + reviews blank, related = none (no_related_movie.png
// loaded; bag p2-more-like-this also nil, separate suspect).
// Relay+normalize these two narrow MobileStore URLs the same way.
// Unlike Featured, do NOT rewrite host to apps.apple.com or add cc:
// movie data is storefront-path based (/<cc>/movie/...) and the
// original request already carries the device storefront headers.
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
    // v2.2.0-alpha5: music-video product data, same relay so the
    // preview URL/kind are logged and JSON normalized like movies.
    if ([path rangeOfString:@"/music-video/"].location != NSNotFound &&
        [query rangeOfString:@"dataOnly=true"].location != NSNotFound)
        return YES;
    return NO;
}


// v2.2.0-alpha2: alpha1 normalized=1 (only top-level id) and the
// movie detail stayed blank. Server JSON fetched 2026-12-20 is rich
// (notes/plotSummaryParagraphs/movieCredits/trailers/languages all
// present), so the failure is in rendering: either a JS exception
// in ProductDetailsPage.render, or light uber text (primaryTextColor
// bcb8ad) on a white background because the dark uber background is
// not applied to the lower half. Diagnose on-device: intercept the
// product_page template (MobileStore only), inject a small ES5
// script that beacons window.onerror + DOM/computed-color state to
// https://asfx.invalid/beacon (intercepted below, logged, never
// leaves the device), and only if it detects light text on a light
// background, forces dark text in the detail area.
static BOOL ASFXIsProductPageTemplateURL(NSURL *url) {
    if (![[[NSBundle mainBundle] bundleIdentifier] isEqualToString:@"com.apple.MobileStore"])
        return NO;
    return [[url path] hasSuffix:@"/wa/genericPageTemplate"] &&
           [[url query] ?: @"" rangeOfString:@"pageComponent=product_page"].location != NSNotFound;
}
static BOOL ASFXIsBeaconURL(NSURL *url) {
    return [[[url host] lowercaseString] isEqualToString:@"asfx.invalid"];
}
// v2.2.0-alpha4: alpha3 log (2026-12-20 16:20, blank movie) shows
// iTunes.getBag() jserr STILL firing after 'getBag polyfill
// installed': the native iTunes bridge object is swapped in after
// our template script runs (or another webview loads a cached
// template), so the polyfill is lost and AutoBadge throws before
// the product data request is even made (no dataOnly URL in log,
// textLen=2665 template only). Patch p7bootstrap itself instead:
// guard every iTunes.getBag() call, and fix newElement so string
// content is innerHTML (stock: text node unless 4th arg; the
// reviews histogram passes "<span></span>" with no 4th arg, so
// c.childNodes[0] is a text node and .style.width throws at
// p7bootstrap:3446, killing the reviews tab). Same newElement
// patch already proven on p2/k2-storefront-base.js. Buffered
// relay, MobileStore only; template src is cache-busted below
// because p7bootstrap is served with max-age=31536000.
static BOOL ASFXIsP7BootstrapURL(NSURL *url) {
    if (![[[NSBundle mainBundle] bundleIdentifier] isEqualToString:@"com.apple.MobileStore"])
        return NO;
    return [[[url path] lastPathComponent] isEqualToString:@"dv7-storefront-p7bootstrap.js"];
}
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
    // v2.2.0-alpha5: reviews tab jserr iTunes.primaryAccount.
    // isManagedAppleID() undefined on iOS 7 bridge (log
    // 2026-12-20 16:30, p7bootstrap:275). Guard it to false.
    NSString *managedNeedle = @"iTunes.primaryAccount.isManagedAppleID()";
    NSUInteger n3 = [[patched componentsSeparatedByString:managedNeedle] count] - 1;
    patched = [patched stringByReplacingOccurrencesOfString:managedNeedle
        withString:@"(iTunes.primaryAccount&&typeof iTunes.primaryAccount.isManagedAppleID==\"function\"?iTunes.primaryAccount.isManagedAppleID():false)"];
    if (newElementCount) *newElementCount = n1;
    if (getBagCount) *getBagCount = n2;
    if (managedCount) *managedCount = n3;
    return [patched dataUsingEncoding:NSUTF8StringEncoding] ?: data;
}
static NSData *ASFXProductPageDiagnosed(NSData *data) {
    NSString *html = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
    if (html == nil) return data;
    // v2.2.0-alpha3: device diag (2026-12-20) found the render
    // killers. (1) p7bootstrap AutoBadge._buildImage (line 4153)
    // calls iTunes.getBag() unguarded; the iOS 7 native bridge has
    // no getBag (added in a later iOS), so badge render throws and
    // aborts ProductDetailsPage.render. Polyfill it: return the
    // native iTunes.bag object when present, merged over defaults
    // for the keys p7bootstrap reads (language,
    // isExplicitContentAgeVerificationRequired,
    // ExplicitContentBadgeTreatment, metrics). Language comes from
    // its.serverData.properties.languageCode (template carries
    // "ja" for JP), else navigator.language. Install immediately
    // and re-check briefly in case the native bridge object is
    // swapped in after document parse. (2) MovieCreditSection
    // (line 3971) reads this.data.content.length; modern movie
    // JSON has credit sections with no content key at all
    // (e.g. co-director), guarded server-side in
    // ASFXNormalizeLockupsMode movieDetail mode below.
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
        "bc('diag installed bodyClass='+(document.body?document.body.className:'?'));"
        "function lum(c){var m=String(c).match(/[0-9.]+/g);if(!m||m.length<3)return -1;return (0.299*m[0]+0.587*m[1]+0.114*m[2])/255;}"
        "function dump(tag){try{"
        "var b=document.body,txt=b?b.innerText||b.textContent||'':'';"
        "var cs=b&&window.getComputedStyle?getComputedStyle(b):null;"
        "var det=document.querySelector('.product-details,.details,[class*=detail]');"
        "var ds=det&&window.getComputedStyle?getComputedStyle(det):null;"
        "bc(tag+' bodyClass='+(b?b.className:'?')+' textLen='+txt.length+' elems='+(b?b.getElementsByTagName('*').length:0)"
        "+' bodyColor='+(cs?cs.color:'?')+' bodyBg='+(cs?cs.backgroundColor:'?')"
        "+' det='+(det?det.className:'none')+' detColor='+(ds?ds.color:'?')+' detBg='+(ds?ds.backgroundColor:'?')"
        "+' detTextLen='+(det?(det.innerText||det.textContent||'').length:0)"
        "+' loc='+(window.location?location.pathname:'?')"
        "+' pdKeys='+((window.its&&its.serverData&&its.serverData.pageData)?Object.keys(its.serverData.pageData).join(','):'none')"
        "+' prod='+((window.its&&its.serverData&&its.serverData.pageData&&its.serverData.pageData.productData)?(its.serverData.pageData.productData.kind+'/'+its.serverData.pageData.productData.id):'none')"
        "+' getBag='+(window.iTunes?typeof iTunes.getBag:'noiTunes'));"
        "var bgL=cs?lum(cs.backgroundColor):-1,txL=ds?lum(ds.color):(cs?lum(cs.color):-1);"
        "if(bgL>0.7&&txL>0.55&&!document.getElementById('asfx-darktext')){"
        "var st=document.createElement('style');st.id='asfx-darktext';"
        "st.textContent='body.dark,body.dark *{color:#222!important}body.dark a{color:#007aff!important}';"
        "(document.head||b).appendChild(st);bc('darktext fix applied bgL='+bgL+' txL='+txL);}"
        "}catch(e){bc('dump err '+e);}}"
        "setTimeout(function(){dump('t2s');},2000);"
        "setTimeout(function(){dump('t6s');},6000);"
        "})();</script>";
    // v2.2.0-alpha4: cache-bust p7bootstrap so the patched copy
    // above is fetched through the bridge instead of the year-long
    // HTTP cache.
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

// v2.1.1-alpha5: Featured headings Japanese but sections blank.
// Server lockups are modern apps (minimumOSVersion 16-18, arm64
// requiredCapabilities); iOS 7 filters incompatible lockups out.
// Normalize compatibility fields in relayed JSON so lockups render.
static void ASFXNormalizeLockupsMode(id obj, NSUInteger *count, BOOL movieDetail) {
    if ([obj isKindOfClass:[NSDictionary class]]) {
        NSMutableDictionary *d = (NSMutableDictionary *)obj;
        if ([d objectForKey:@"minimumOSVersion"] != nil) {
            [d setObject:@"7.0" forKey:@"minimumOSVersion"];
            if (count) (*count)++;
        }
        // v2.1.1-alpha6: server JP fcStructure adamId values are
        // strings; X7 bundled storefront.json (which renders) uses
        // numbers. iOS 7 JS lookup by numeric id fails on strings,
        // leaving section headings with blank lockup rows.
        id adam = [d objectForKey:@"adamId"];
        if ([adam isKindOfClass:[NSString class]] && [adam length] > 0 &&
            [[adam stringByTrimmingCharactersInSet:[NSCharacterSet decimalDigitCharacterSet]] length] == 0) {
            [d setObject:[NSNumber numberWithLongLong:[adam longLongValue]] forKey:@"adamId"];
            if (count) (*count)++;
        }
        // v2.1.1-alpha7: viewRoom/viewFeature carry adamIds as an
        // array of numeric strings; iOS 7 JS looks results up by
        // numeric id, so convert each entry like adamId above.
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
        // v2.2.0-alpha2: alpha1 converted movie id/artistId strings
        // to numbers (normalized=1) with no display change; album
        // lockups keep string ids and render, so leave ids as-is.
        // v2.2.0-alpha3: modern movie JSON credit sections may omit
        // the content key entirely (verified 2026-12-20,
        // id950560363 co-director section); p7bootstrap
        // MovieCreditSection reads this.data.content.length
        // unguarded (line 3971) and the throw aborts the whole
        // details render. Drop credit sections with no/empty
        // content array (an empty role heading is useless anyway),
        // and give any other movie_credit_section a content array.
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
            // v2.2.0-alpha5: trailer artwork list starts with
            // square variants (83x83/166x166/210x210) before the
            // landscape ones (125x83/250x166/315x210), verified
            // 2026-12-20. Trailer target is 110x81, so
            // bestArtworkForSize picks the square and the thumb
            // renders squished/offset in the wide box (device
            // photos). Drop non-landscape trailer artwork and
            // numericize width/height (server sends strings).
            id trailers = [d objectForKey:@"trailers"];
            if ([trailers isKindOfClass:[NSArray class]]) {
                for (id trailer in (NSArray *)trailers) {
                    if (![trailer isKindOfClass:[NSMutableDictionary class]]) continue;
                    id art = [(NSDictionary *)trailer objectForKey:@"artwork"];
                    if (![art isKindOfClass:[NSArray class]]) continue;
                    NSMutableArray *landscape = [NSMutableArray array];
                    for (id entry in (NSArray *)art) {
                        if (![entry isKindOfClass:[NSMutableDictionary class]]) continue;
                        NSMutableDictionary *a = (NSMutableDictionary *)entry;
                        double w = [[a objectForKey:@"width"] doubleValue];
                        double h = [[a objectForKey:@"height"] doubleValue];
                        if (w > 0 && h > 0) {
                            [a setObject:[NSNumber numberWithDouble:w] forKey:@"width"];
                            [a setObject:[NSNumber numberWithDouble:h] forKey:@"height"];
                        }
                        if (w > h) [landscape addObject:a];
                    }
                    if ([landscape count] > 0 &&
                        [landscape count] != [(NSArray *)art count]) {
                        [(NSMutableDictionary *)trailer setObject:landscape forKey:@"artwork"];
                        if (count) (*count)++;
                    }
                }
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
static NSData *ASFXFeaturedNormalized(NSData *data, NSUInteger *count) {
    return ASFXNormalizedJSON(data, count, NO);
}

static NSData *ASFXPreviewOverlayStyled(NSData *data) {
    NSString *html = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
    if (html == nil)
        return data;
    // v2.1.0-alpha2: alpha1 CSS was injected (log confirmed) but bar stayed
    // empty, so lockup likely never renders (userinfochange/data flow).
    // Broaden CSS (no .content requirement) and add a tiny ES5 fallback
    // renderer injected ONLY into this overlay document (buffered,
    // Content-Length corrected; alpha1 proved this path does not crash).
    // It polls iTunes.previewOverlay.userInfo and fills name/artist/buy
    // only if the stock render left them empty. Buy tap opens lockup URL.
    // v2.1.1-alpha1: window.location navigated the 44px overlay webview
    // itself (album page glitched inside/over the bar). Navigate the
    // main store stack instead via its.link.util.pushToURL (stock
    // lockup path), falling back to iTunes.gotoURL/openURL.
    // v2.1.0: alpha2 fallback never appeared. Likely cause: it
    // bailed out when the stock .lockup .name element had text (stock
    // lockup renders but is invisible/clipped), and/or the fallback div
    // sat behind .content. Now: always render/update the fallback when
    // a lockup name exists, position:fixed + z-index above everything,
    // hide stock .details, handle userInfo as string OR object and
    // alternative lockup field names.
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
        // v2.1.1-alpha4: owned tracks still showed a price and buy
        // gave a connection error. Detect owned flags / purchased
        // button text; show purchased label and never call buyAction.
        "var o0=(l.offers&&l.offers[0])||{};"
        "var stockBuy='';try{var sb=document.querySelector('.lockup .buy');if(sb)stockBuy=sb.textContent||'';}catch(x){}"
        "var owned=!!(l.owned||l.isOwned||l.purchased||l.isPurchased||o0.owned||o0.isOwned||o0.purchased||/購入済み|Purchased|ダウンロード済み/.test(String(price))||/購入済み|Purchased/.test(String(o0.button_text||''))||/購入済み|Purchased|ダウンロード/.test(stockBuy));"
        "if(owned)price='購入済み';"
        "var url=l.url||(l.link&&l.link.url)||(l.parent&&l.parent.url)||l.tinyUrl||'';"
        "if(typeof url!=='string'||!(url.indexOf('http://')===0||url.indexOf('https://')===0||url.charAt(0)==='/'))url='';"
        "var aesc=function(x){return esc(x).replace(/\"/g,'&quot;');};"
        "var buy=price?'<div class=\"b\">'+esc(price)+'</div>':'';"
        "var html='<div class=\"n\">'+esc(name)+'</div><div class=\"a\">'+esc(artist)+'</div>'+buy;"
        "var d=old||document.createElement('div');d.id='asfx-preview-fallback';"
        "if(html!==lastHtml){d.innerHTML=html;lastHtml=html;}"
        "var bc=function(m){};"
        "var nav=url?function(){"
        "bc('tap-nav goto='+(!!(window.iTunes&&iTunes.gotoURL))+' open='+(!!(window.iTunes&&iTunes.openURL))+' push='+(!!(window.its&&its.link&&its.link.util&&its.link.util.pushToURL)));"
        "try{iTunes.gotoURL(url);bc('gotoURL ok');return;}catch(x){bc('gotoURL err '+x);}"
        "try{iTunes.openURL(url);bc('openURL ok');return;}catch(x){bc('openURL err '+x);}"
        "try{its.link.util.pushToURL(url,name,false);bc('pushToURL ok');}catch(x){bc('pushToURL err '+x);}}:null;"
        "d.onclick=nav?function(e){if(e&&e.preventDefault)e.preventDefault();nav();}:null;"
        // v2.1.1-alpha3: price-button tap = direct purchase via stock
        // buy path (buyDictFromJsonLockupAndOffer +
        // iTSDVBuyUtil.buyActionWithBuyDict, same as genericBuyCallback
        // in p7bootstrap, verified 2026-12-18). Native purchase/auth
        // sheet still confirms. Failure falls back to album nav.
        "var bb=d.querySelector?d.querySelector('.b'):null;"
        "if(bb)bb.onclick=function(e){if(e){if(e.preventDefault)e.preventDefault();if(e.stopPropagation)e.stopPropagation();}"
        "if(owned){if(nav)nav();return;}"
        "try{var offers=null;"
        "if(window.its&&its.buy&&its.buy.util&&its.buy.util.getBuyOffers)offers=its.buy.util.getBuyOffers(l);"
        "if(!offers||!offers.length)offers=l.offers||[];"
        "bc('tap-buy offers='+offers.length+' buyUtil='+(!!(window.its&&its.buy&&its.buy.util))+' dvBuy='+(typeof iTSDVBuyUtil!=='undefined'));"
        "if(!offers.length)throw new Error('no offers');"
        "var dict=its.buy.util.buyDictFromJsonLockupAndOffer(l,offers[0]);"
        "iTSDVBuyUtil.buyActionWithBuyDict(null,dict);bc('buyAction ok');return;"
        "}catch(x){bc('buyAction err '+x);}"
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

// iOS 7+
static BOOL ASFXUsesLegacyBuyButton(void) {
    return kCFCoreFoundationVersionNumber < ASFXCoreFoundationVersionIOS7;
}

static NSRange ASFXBuyButtonClassRange(NSData *script) {
    NSData *start = [@"iTSBuyButton=function(e,t,n){" dataUsingEncoding:NSUTF8StringEncoding];
    NSData *end = [@",DV6CanvasUtil=function(){}" dataUsingEncoding:NSUTF8StringEncoding];
    NSRange startRange = [script rangeOfData:start options:0 range:NSMakeRange(0, [script length])];
    if (startRange.location == NSNotFound)
        return startRange;

    NSRange tail = NSMakeRange(startRange.location, [script length] - startRange.location);
    NSRange endRange = [script rangeOfData:end options:0 range:tail];
    if (endRange.location == NSNotFound)
        return endRange;

    return NSMakeRange(startRange.location, endRange.location - startRange.location);
}


static NSData *ASFXScriptWithLegacyBuyButton(NSData *script, NSData *legacyScript) {
    NSRange classRange = ASFXBuyButtonClassRange(script);
    NSRange legacyClassRange = ASFXBuyButtonClassRange(legacyScript);
    if (classRange.location == NSNotFound || legacyClassRange.location == NSNotFound)
        return nil;

        //Fix GET button implementation
    NSData *prefix = [@",function(_asfxModernBuyButton){"
                       "typeof inner==\"undefined\"&&(window.inner=null);"
                       "function _asfxLog(m){try{its.client.log(\"[iTunesStoreFix7] \"+m)}catch(x){}}"
                       "function _asfxColor(c){return String(c&&c.getColor?c.getColor():c)}"
                       "function _asfxLegacyPalette(p){"
                         "if(!p||p.buttonGradientStart)return p;"
                         "if(!p.buttonBg)return null;"
                         "var t=_asfxColor(p.buttonBgTrack||p.buttonBg),"
                           "c=_asfxColor(p.buttonBgTrackTransparent||p.buttonBgTransparent||t),"
                           "l={buttonGradientStart:t,buttonGradientEnd:c,buttonStroke:_asfxColor(p.buttonBg),"
                             "buttonShadow:t,buttonText:_asfxColor(p.buttonText),"
                             "buttonTextDisabled:_asfxColor(p.buttonTextDisabled||p.buttonText),"
                             "buttonDisabledBg:_asfxColor(p.buttonBgTransparent||c)},k;"
                         "for(k in l)if(/undefined|null|object/.test(l[k]))return null;"
                         "return l"
                       "}"
        dataUsingEncoding:NSUTF8StringEncoding];


    NSData *suffix = [@";(function(_asfxLegacy){"
                         "var p=_asfxLegacy.prototype,k,s;"
                         "for(k in p)p.hasOwnProperty(k)&&typeof p[k]==\"function\"&&(p[k]=function(k,f){return function(){"
                           "if(this._asfxFailed)return;"
                           "try{return f.apply(this,arguments)}catch(x){"
                             "if(this._asfxBuilding)throw x;"
                             "_asfxLog(\"legacy buy button \"+k+\" failed: \"+x)"
                           "}"
                         "}}(k,p[k]));"
                         "iTSBuyButton=function(e,t,n){"
                           "this._asfxBuilding=!0;"
                           "try{_asfxLegacy.call(this,e,t,n),this._asfxBuilding=!1}catch(x){"
                             "this._asfxBuilding=!1,this._asfxFailed=!0;"
                             "_asfxLog(\"legacy buy button failed, using the modern one: \"+x);"
                             "this.canvas&&this.canvas.parentNode&&this.canvas.parentNode.removeChild(this.canvas);"
                             "return new _asfxModernBuyButton(e,t,n)"
                           "}"
                         "};"
                         "iTSBuyButton.prototype=p;"
                         "for(s in _asfxLegacy)_asfxLegacy.hasOwnProperty(s)&&(iTSBuyButton[s]=_asfxLegacy[s])"
                       "})(iTSBuyButton);"
                       "for(var _asfxKey in _asfxModernBuyButton)"
                       "_asfxKey in iTSBuyButton||(iTSBuyButton[_asfxKey]=_asfxModernBuyButton[_asfxKey])"
                       "}(iTSBuyButton)"
        dataUsingEncoding:NSUTF8StringEncoding];

    NSData *legacyClass = [legacyScript subdataWithRange:legacyClassRange];
    NSString *legacyClassSource = [[NSString alloc] initWithData:legacyClass encoding:NSUTF8StringEncoding];
    NSString *paletteAssignment = @"this.buttonPalette=this.componentContext.buyButtonUberPalette";
    if ([legacyClassSource rangeOfString:paletteAssignment].location != NSNotFound) {
        legacyClassSource = [legacyClassSource stringByReplacingOccurrencesOfString:paletteAssignment
            withString:@"this.buttonPalette=_asfxLegacyPalette(this.componentContext.buyButtonUberPalette)"];
        legacyClass = [legacyClassSource dataUsingEncoding:NSUTF8StringEncoding] ?: legacyClass;
    }
    

    NSUInteger insertion = NSMaxRange(classRange);
    NSMutableData *merged = [NSMutableData dataWithCapacity:
        [script length] + [prefix length] + [legacyClass length] + [suffix length]];
    [merged appendData:[script subdataWithRange:NSMakeRange(0, insertion)]];
    [merged appendData:prefix];
    [merged appendData:legacyClass];
    [merged appendData:suffix];
    [merged appendData:[script subdataWithRange:NSMakeRange(insertion, [script length] - insertion)]];
    return merged;
}



//Info string for dead pages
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

#ifndef ASFX_HELPERS_ONLY
// Bisect v0.19.0 (-DASFX_HELPERS_ONLY): everything from here to the
// end of the ASFXBootstrapBridge implementation is excluded, leaving
// ONLY the static helper functions/constants above (ASFXRelayMarker,
// ASFXResponseWithBodyLength, script patchers, ...) and no ObjC
// classes from this file. Normal builds are unaffected.
@class ASFXStorefrontRelay;

#ifndef ASFX_NO_RELAY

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
@property(nonatomic, assign) BOOL buyButtonMeta;
@property(nonatomic, assign) BOOL productPage;
@property(nonatomic, assign) BOOL p7Bootstrap;
@property(nonatomic, assign) BOOL audiobookFeatured;
@property(nonatomic, retain) NSURLConnection *chartsConnection;
@property(nonatomic, retain) NSMutableData *chartsScript;
@property(nonatomic, assign) BOOL chartsAttempted;
@property(nonatomic, retain) NSURLConnection *relatedConnection;
@property(nonatomic, retain) NSMutableData *relatedScript;
@property(nonatomic, assign) BOOL relatedAttempted;
@property(nonatomic, retain) NSURLConnection *legacyConnection;
@property(nonatomic, retain) NSURLResponse *response;
@property(nonatomic, retain) NSMutableData *script;
@property(nonatomic, retain) NSMutableData *legacyScript;
@property(nonatomic, assign) BOOL scriptFinished;
@property(nonatomic, assign) BOOL legacyScriptFinished;

- (id)initWithOwner:(ASFXBootstrapBridge *)owner originalURL:(NSURL *)url patchScript:(BOOL)patchScript;
- (void)loadLegacyBuyButtonWithRequest:(NSURLRequest *)request;
- (void)cancel;
- (void)deliverMovieDetail;
- (void)deliverFeatured;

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

- (void)loadLegacyBuyButtonWithRequest:(NSURLRequest *)request {
    self.script = [NSMutableData data];
    self.legacyScript = [NSMutableData data];
    self.legacyConnection = [[NSURLConnection alloc] initWithRequest:request
                                                             delegate:self
                                                     startImmediately:NO];
    [self.legacyConnection start];
}

- (void)cancel {
    [self.connection cancel];
    self.connection = nil;
    [self.legacyConnection cancel];
    self.legacyConnection = nil;
    [self.relatedConnection cancel];
    self.relatedConnection = nil;
    [self.chartsConnection cancel];
    self.chartsConnection = nil;
}

- (void)legacyScriptDidFail {
    [self.legacyConnection cancel];
    self.legacyConnection = nil;
    self.legacyScript = nil;
    self.legacyScriptFinished = YES;
    [self deliverScriptIfComplete];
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
                        if ([movies count] >= 15) break;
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
    self.response = nil; self.script = nil; self.legacyScript = nil;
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
                        if ([lockups count] >= 15) break;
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
                if (sections >= 3) break;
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
    NSData *body = ASFXFeaturedNormalized(script, &normalized);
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
    self.response = nil; self.script = nil; self.legacyScript = nil;
}

- (void)deliverScriptIfComplete {
    if (!self.scriptFinished || !self.legacyScriptFinished)
        return;

    if (self.featuredStorefront) {
        // v2.2.0-alpha6: audiobook Featured (viewGrouping id=1019)
        // server stack is billboard-only (3407 bytes verified
        // 2026-12-20), so the page is nearly empty. Synthesize
        // sections from the audiobook rankings: viewTop
        // genreId=50000024 returns charts[] (top/nonfiction/
        // fiction, 24 chart_row audiobooks each, verified
        // 2026-12-20). A healthy grouping swoosh is
        // {componentName:swoosh,title,content:[lockup...],url}
        // (MV id=1028 verified) and chart_row items already have
        // lockup shape, so convert componentName and append.
        // v2.2.0-alpha8: category grouping pages have stack=[]
        // and genreId=500000xx; viewTop for that genreId returns
        // a single chart (verified 2026-12-20, 50000052: 24
        // audiobooks). Content-gate on the 500000xx audiobook
        // genre tree so only audiobook pages are synthesized.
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
            if (!hasSwoosh && [genreId hasPrefix:@"500000"]) {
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
    if (self.movieDetail) {
        // v2.2.0-alpha4: related tab is dead because modern movie
        // JSON carries no related/customers-also-bought/more-by
        // (ProductRelatedPage renders those from product data; no
        // separate request, bag p2-more-like-this is nil). The
        // director artist page dataOnly JSON has a movie swoosh
        // (verified 2026-12-20, artist 293765132: 15 movies), so
        // fetch it and inject as "more-by" for the stock renderer.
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
                // v2.2.0-alpha5: some directors (e.g. Destin
                // Daniel Cretton, Spider-Man) redirect the plain
                // artist dataOnly URL to an HTML ?kind=9 page
                // (injected=0, artistBytes=54949 HTML, log
                // 2026-12-20). kind=9 in the query returns JSON
                // lockup_grid of their movies instead (verified:
                // Cretton 3, Tarantino 21, Watkins grid too).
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
        self.response = nil; self.script = nil; self.legacyScript = nil;
        return;
    }
    if (self.productPage) {
        NSData *body = ASFXProductPageDiagnosed(self.script);
        ASFXFileLog(@"[iTunesStoreFix7] product page diag injected (%lu -> %lu bytes)",
                    (unsigned long)[self.script length], (unsigned long)[body length]);
        id<NSURLProtocolClient> client = [self.owner client];
        [client URLProtocol:self.owner didReceiveResponse:ASFXResponseWithBodyLength(self.response, [body length]) cacheStoragePolicy:NSURLCacheStorageNotAllowed];
        [client URLProtocol:self.owner didLoadData:body];
        [client URLProtocolDidFinishLoading:self.owner];
        self.response = nil; self.script = nil; self.legacyScript = nil;
        return;
    }
    if (self.buyButtonMeta) {
        NSData *body = self.script;
        id json = [NSJSONSerialization JSONObjectWithData:body options:0 error:NULL];
        NSUInteger keys = [json isKindOfClass:[NSDictionary class]] ? [json count] : 0;
        ASFXFileLog(@"[iTunesStoreFix7] buyButtonMetaData relayed (%lu bytes) keys=%lu status=%ld",
            (unsigned long)[body length], (unsigned long)keys,
            [self.response isKindOfClass:[NSHTTPURLResponse class]] ? (long)[(NSHTTPURLResponse *)self.response statusCode] : -1L);
        id<NSURLProtocolClient> client = [self.owner client];
        [client URLProtocol:self.owner didReceiveResponse:ASFXResponseWithBodyLength(self.response, [body length]) cacheStoragePolicy:NSURLCacheStorageNotAllowed];
        [client URLProtocol:self.owner didLoadData:body];
        [client URLProtocolDidFinishLoading:self.owner];
        self.response = nil; self.script = nil; self.legacyScript = nil;
        return;
    }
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
        self.legacyScript = nil;
        return;
    }

    NSData *body = self.script;
    NSData *merged = self.legacyScript ? ASFXScriptWithLegacyBuyButton(self.script, self.legacyScript) : nil;
    if (merged) {
        body = merged;
        ASFXFileLog(@"[iTunesStoreFix7] iOS 6 buy button restored for %@", self.originalURL);
    } else {
        ASFXFileLog(@"[iTunesStoreFix7] iOS 6 buy button unavailable for %@", self.originalURL);
    }
    body = ASFXScriptWithEmptyPageNotice(body);

    id<NSURLProtocolClient> client = [self.owner client];
    [client URLProtocol:self.owner
     didReceiveResponse:ASFXResponseWithBodyLength(self.response, [body length])
     cacheStoragePolicy:NSURLCacheStorageNotAllowed];
    [client URLProtocol:self.owner didLoadData:body];
    [client URLProtocolDidFinishLoading:self.owner];

    self.response = nil;
    self.script = nil;
    self.legacyScript = nil;
}

- (NSURLRequest *)connection:(NSURLConnection *)connection
          willSendRequest:(NSURLRequest *)request
         redirectResponse:(NSURLResponse *)redirectResponse {
    NSURL *alternate = connection == self.legacyConnection ? nil : ASFXStorefrontURL(request.URL);
#ifdef ASFX_VERBOSE_URL_LOG
    ASFX_BVLOG(@"[iTunesStoreFix7] url-log relay redirect legacy=%d url=%@ alternate=%@ status=%ld",
               connection == self.legacyConnection, ASFXBridgeTrunc(request.URL),
               ASFXBridgeTrunc(alternate),
               [redirectResponse isKindOfClass:[NSHTTPURLResponse class]] ? (long)[(NSHTTPURLResponse *)redirectResponse statusCode] : -1L);
#endif
    NSMutableURLRequest *forwarded = [request mutableCopy];
    if (alternate)
        forwarded.URL = alternate;
    [NSURLProtocol setProperty:@YES forKey:ASFXRelayMarker inRequest:forwarded];
    // v2.1.1-alpha4: X7 StoreFrontInterceptor matches exactly
    // itunes.apple.com + /WebObjects/MZStore.woa/wa/storeFront and
    // serves its bundled US storefront.json (229398 bytes, confirmed
    // in urllog17 relay). Its own handled key disables it.
    [NSURLProtocol setProperty:@YES forKey:@"StorefrontHandled" inRequest:forwarded];
    return forwarded;
}

- (void)connection:(NSURLConnection *)connection
 didReceiveResponse:(NSURLResponse *)response {
#ifdef ASFX_VERBOSE_URL_LOG
    ASFX_BVLOG(@"[iTunesStoreFix7] url-log relay response legacy=%d status=%ld contentType=%@ expectedLen=%lld url=%@ original=%@",
               connection == self.legacyConnection,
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
    if (connection == self.legacyConnection) {
        if ([response isKindOfClass:[NSHTTPURLResponse class]] &&
            [(NSHTTPURLResponse *)response statusCode] != 200) {
            [self legacyScriptDidFail];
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
    if (connection == self.legacyConnection) {
        [self.legacyScript appendData:data];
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

- (void)connectionDidFinishLoading:(NSURLConnection *)connection {
#ifdef ASFX_VERBOSE_URL_LOG
    ASFX_BVLOG(@"[iTunesStoreFix7] url-log relay finish legacy=%d scriptLen=%lu original=%@",
               connection == self.legacyConnection,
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
    if (connection == self.legacyConnection) {
        self.legacyConnection = nil;
        self.legacyScriptFinished = YES;
        [self deliverScriptIfComplete];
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
    ASFX_BVLOG(@"[iTunesStoreFix7] url-log relay FAIL legacy=%d error=%@ original=%@",
               connection == self.legacyConnection, ASFXBridgeTrunc(error),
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
    if (connection == self.legacyConnection) {
        ASFXFileLog(@"[iTunesStoreFix7] iOS 6 storefront script failed: %@", error);
        [self legacyScriptDidFail];
        return;
    }

    [self.legacyConnection cancel];
    self.legacyConnection = nil;
    [[self.owner client] URLProtocol:self.owner didFailWithError:error];
    self.connection = nil;
}

@end
#endif // ASFX_NO_RELAY (relay interface+impl)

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
                  [[request.URL path] hasSuffix:@"buyButtonMetaData"] ||
                  ASFXIsProductPageTemplateURL(request.URL) || ASFXIsBeaconURL(request.URL) ||
                  ASFXIsP7BootstrapURL(request.URL);
#ifdef ASFX_VERBOSE_URL_LOG
    ASFX_BVLOG(@"[iTunesStoreFix7] url-log bridge canInit=%d alternate=%@ patchScript=%d url=%@",
               result, ASFXBridgeTrunc(alternate), patch, ASFXBridgeTrunc(request.URL));
#endif
    return result;
}

+ (NSURLRequest *)canonicalRequestForRequest:(NSURLRequest *)request {
    return request;
}

#ifdef ASFX_NO_RELAY
- (void)startLoading {
    NSError *error = [NSError errorWithDomain:@"AppStoreFix" code:1002 userInfo:@{NSLocalizedDescriptionKey: @"Relay removed (bisect v0.16.0)"}];
    [[self client] URLProtocol:self didFailWithError:error];
}
- (void)stopLoading {}
#else
- (void)startLoading {
    NSURL *sourceURL = self.request.URL;
#ifdef ASFX_VERBOSE_URL_LOG
    ASFX_BVLOG(@"[iTunesStoreFix7] url-log bridge startLoading method=%@ url=%@",
               [self.request HTTPMethod], ASFXBridgeTrunc(sourceURL));
#endif
    NSURL *alternateURL = ASFXStorefrontURL(sourceURL);
    BOOL patchScript = ASFXNeedsStorefrontScriptPatch(sourceURL);
    BOOL previewOverlay = ASFXIsPreviewOverlayURL(sourceURL);
    BOOL featured = ASFXIsFeaturedStorefrontURL(sourceURL);
    BOOL movieDetail = ASFXIsMovieDetailDataURL(sourceURL);
    BOOL buyMeta = [[sourceURL path] hasSuffix:@"buyButtonMetaData"];
    BOOL productPage = ASFXIsProductPageTemplateURL(sourceURL);
    BOOL p7Bootstrap = ASFXIsP7BootstrapURL(sourceURL);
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
    if (!alternateURL && !patchScript && !previewOverlay && !featured && !movieDetail && !buyMeta && !productPage && !p7Bootstrap) {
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
        // v2.1.1-alpha4: relay via apps.apple.com (byte-identical
        // server response, verified) so X7's interceptor, which only
        // matches itunes.apple.com storeFront, cannot serve its
        // bundled US storefront.json to our relay fetch. Also set
        // X7's own handled key as belt-and-suspenders.
        if ([[[forwarded.URL host] lowercaseString] isEqualToString:@"itunes.apple.com"]) {
            NSString *abs2 = [[forwarded.URL absoluteString]
                stringByReplacingOccurrencesOfString:@"://itunes.apple.com/"
                                          withString:@"://apps.apple.com/"];
            forwarded.URL = [NSURL URLWithString:abs2] ?: forwarded.URL;
        }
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

    ASFXStorefrontRelay *relay = [[ASFXStorefrontRelay alloc] initWithOwner:self
                                                                 originalURL:sourceURL
                                                                 patchScript:patchScript];
    self.relay = relay;
    if (featured) {
        relay.featuredStorefront = YES;
        // v2.2.0-alpha8: any MobileStore grouping data fetch may
        // be an audiobook Featured/category page; the genreId
        // content gate in deliverScriptIfComplete decides.
        // MV Featured (id=1028, genreId=31) is excluded up front.
        relay.audiobookFeatured =
            [[sourceURL path] hasSuffix:@"/wa/viewGrouping"] &&
            ![ASFXQueryParameter(sourceURL, @"id") isEqualToString:@"1028"];
        relay.script = [NSMutableData data];
        relay.legacyScriptFinished = YES;
    }
    if (movieDetail) {
        // v2.2.0-alpha1: same-URL buffered relay; keep the original
        // storefront headers/path, only normalize the JSON body.
        NSData *body = [self.request HTTPBody];
        if (body != nil)
            [forwarded setHTTPBody:body];
        [NSURLProtocol setProperty:@YES forKey:@"StorefrontHandled" inRequest:forwarded];
        [forwarded setCachePolicy:NSURLRequestReloadIgnoringLocalCacheData];
        ASFXFileLog(@"[iTunesStoreFix7] movie/detail intercept: %@", sourceURL);
        relay.movieDetail = YES;
        relay.script = [NSMutableData data];
        relay.legacyScriptFinished = YES;
    }
    if (buyMeta) {
        // v2.1.1-alpha6: keys=0 ({}) in alpha5. Preserve POST body
        // explicitly (NSURLProtocol relay can drop body streams) and
        // log body length + header names (never values) to tell
        // empty-body vs missing-auth apart.
        NSData *body = [self.request HTTPBody];
        if (body != nil)
            [forwarded setHTTPBody:body];
        ASFXFileLog(@"[iTunesStoreFix7] buyButtonMetaData request bodyLen=%lu bodyStream=%d headers=%@",
            (unsigned long)[body length], [self.request HTTPBodyStream] != nil,
            [[[self.request allHTTPHeaderFields] allKeys] componentsJoinedByString:@","]);
        relay.buyButtonMeta = YES;
        relay.script = [NSMutableData data];
        relay.legacyScriptFinished = YES;
    }
    if (productPage) {
        [NSURLProtocol setProperty:@YES forKey:@"StorefrontHandled" inRequest:forwarded];
        [forwarded setCachePolicy:NSURLRequestReloadIgnoringLocalCacheData];
        relay.productPage = YES;
        relay.script = [NSMutableData data];
        relay.legacyScriptFinished = YES;
    }
    if (p7Bootstrap) {
        [NSURLProtocol setProperty:@YES forKey:@"StorefrontHandled" inRequest:forwarded];
        [forwarded setCachePolicy:NSURLRequestReloadIgnoringLocalCacheData];
        relay.p7Bootstrap = YES;
        relay.script = [NSMutableData data];
        relay.legacyScriptFinished = YES;
    }
    if (previewOverlay) {
        // Buffer the whole HTML document; deliver once with corrected
        // Content-Length and no Content-Encoding (NSURLConnection has
        // already decompressed the body).
        relay.previewOverlay = YES;
        relay.script = [NSMutableData data];
        relay.legacyScriptFinished = YES;
    }
    if (alternateURL && ASFXUsesLegacyBuyButton()) {
        NSMutableURLRequest *legacy = [self.request mutableCopy];
        [NSURLProtocol setProperty:@YES forKey:ASFXRelayMarker inRequest:legacy];
        [relay loadLegacyBuyButtonWithRequest:legacy];
    }
    relay.connection = [[NSURLConnection alloc] initWithRequest:forwarded
                                                        delegate:relay
                                                startImmediately:YES];
}

- (void)stopLoading {
    [self.relay cancel];
    self.relay = nil;
}
#endif // ASFX_NO_RELAY (start/stopLoading)

@end
#endif // ASFX_HELPERS_ONLY (all ObjC classes in this file)

#if defined(ASFX_NO_RELAY) || defined(ASFX_HELPERS_ONLY)
// Bisect v0.16.0/v0.19.0: keep static helper functions linked so
// removing the classes is the only material difference from v0.13.0.
__attribute__((used)) static volatile void *ASFXNoRelayRefs[] = {
    (void *)&ASFXRelayMarker, (void *)&ASFXCoreFoundationVersionIOS7,
    (void *)&ASFXIsStorefrontHost, (void *)&ASFXNeedsStorefrontScriptPatch,
    (void *)&ASFXPatchStorefrontScript, (void *)&ASFXUsesLegacyBuyButton,
    (void *)&ASFXBuyButtonClassRange, (void *)&ASFXScriptWithLegacyBuyButton,
    (void *)&ASFXScriptWithEmptyPageNotice, (void *)&ASFXResponseWithBodyLength,
    (void *)&ASFXStorefrontLeafReplacement, (void *)&ASFXStorefrontURL,
};
#endif
