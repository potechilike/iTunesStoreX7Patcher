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
static BOOL ASFXIsFeaturedStorefrontURL(NSURL *url) {
    NSString *host = [[url host] lowercaseString];
    if (![host isEqualToString:@"itunes.apple.com"] &&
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

// v2.1.1-alpha5: Featured headings Japanese but sections blank.
// Server lockups are modern apps (minimumOSVersion 16-18, arm64
// requiredCapabilities); iOS 7 filters incompatible lockups out.
// Normalize compatibility fields in relayed JSON so lockups render.
static void ASFXNormalizeLockups(id obj, NSUInteger *count) {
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
        for (id v in [d allValues]) ASFXNormalizeLockups(v, count);
    } else if ([obj isKindOfClass:[NSArray class]]) {
        for (id v in (NSArray *)obj) ASFXNormalizeLockups(v, count);
    }
}
static NSData *ASFXFeaturedNormalized(NSData *data, NSUInteger *count) {
    id json = [NSJSONSerialization JSONObjectWithData:data
        options:NSJSONReadingMutableContainers error:NULL];
    if (!json) return data;
    ASFXNormalizeLockups(json, count);
    NSData *out = [NSJSONSerialization dataWithJSONObject:json options:0 error:NULL];
    return out ?: data;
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
@property(nonatomic, assign) BOOL buyButtonMeta;
@property(nonatomic, retain) NSURLConnection *legacyConnection;
@property(nonatomic, retain) NSURLResponse *response;
@property(nonatomic, retain) NSMutableData *script;
@property(nonatomic, retain) NSMutableData *legacyScript;
@property(nonatomic, assign) BOOL scriptFinished;
@property(nonatomic, assign) BOOL legacyScriptFinished;

- (id)initWithOwner:(ASFXBootstrapBridge *)owner originalURL:(NSURL *)url patchScript:(BOOL)patchScript;
- (void)loadLegacyBuyButtonWithRequest:(NSURLRequest *)request;
- (void)cancel;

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
}

- (void)legacyScriptDidFail {
    [self.legacyConnection cancel];
    self.legacyConnection = nil;
    self.legacyScript = nil;
    self.legacyScriptFinished = YES;
    [self deliverScriptIfComplete];
}

- (void)deliverScriptIfComplete {
    if (!self.scriptFinished || !self.legacyScriptFinished)
        return;

    if (self.featuredStorefront) {
        NSUInteger normalized = 0;
        NSData *body = ASFXFeaturedNormalized(self.script, &normalized);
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
                  ASFXIsFeaturedStorefrontURL(request.URL) || [[request.URL path] hasSuffix:@"buyButtonMetaData"];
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
    BOOL buyMeta = [[sourceURL path] hasSuffix:@"buyButtonMetaData"];
    if (!alternateURL && !patchScript && !previewOverlay && !featured && !buyMeta) {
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
