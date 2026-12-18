# iTunesStoreX7Patcher

**English** | [日本語](README.ja.md)

![Made with Muse](https://img.shields.io/badge/Made%20with-Muse%20from%20Meta-blueviolet)
![AI Disclosure](https://img.shields.io/badge/AI-vibe--coded-orange)

**iOS 7 iTunes Store Fixer!**

## Overview

iTunesStoreX7Patcher is a patch tweak that adds iTunes Store fixing functionality to [iTunesStoreX7](https://github.com/Junior-Is-Great67/iTunesStoreX7) (developed by f3ar4future / Jyvee).

iTunesStoreX7 fixes the App Store on iOS 7, but the iTunes Store still fails to connect. This tweak patches the missing pieces — mainly URL bag values (storefront and search keys) that iOS 7 returns as `nil` — so the iTunes Store opens, searches, and downloads again.

**v2.0.0** also fixes App Store search: pressing Enter returned no results because `clientApplication=Software` was missing from the search request; this tweak appends it automatically.

**iTunesStoreX7 is required.** This tweak does not work on its own; it relies on iTunesStoreX7 for modern TLS. You can get iTunesStoreX7 from Jax's Repo:

- Repo URL: `http://cydia.jyvee8games.org/`

**This tweak is vibe-coded.** It may contain serious bugs, so please **install it at your OWN RISK!**

**v2.1.0** (changes from v2.0.0):
- Fixes the iTunes Store preview bar: title, artist, and price are shown again. Tapping the price opens the native purchase confirmation sheet; tapping the bar navigates to the album page.
- Fixes App Store Featured: it now follows your device/account storefront (language and currency), and section contents and "See All" pages are shown again instead of blank rows.

## Known Issues

- **Near Me** (App Store) does not work: the server-side endpoint appears to be discontinued (403).
- Owned iTunes tracks initially show a price instead of "Purchased" (the server returns no ownership data on the legacy path); tapping shows the owned/download dialog, so no double purchase occurs. The preview bar initial label behaves the same.
- **Wishlist**: App Store wishlist was discontinued by Apple in iOS 11 (2017); iTunes music wishlist works (add/delete confirmed).
- Movie detail pages, music-video previews, and the audiobook Featured page may be blank/unplayable (planned for v2.2.0).

## Roadmap

- **v2.2.0** (planned): movie detail pages, music-video previews, audiobook Featured.
- **v3.0.0** (planned): Apple Books Store fix (iBooks).

## Environment

- Works only on iOS 7.x (jailbroken, with MobileSubstrate).
- Tested on iPhone 5S (iOS 7.0.4). Fat armv7+arm64 binary, so 32-bit devices such as iPhone 4 on iOS 7 should also work (untested).
- iTunesStoreX7 is required.

## Installation

1. Install iTunesStoreX7 from Jax's Repo.
2. Download the `.deb` file from [Releases](../../releases) and install it on your device with iFile (or any other .deb installer).
3. REBOOT your device (a respring is not enough — `itunesstored` needs to reboot).
4. Fun!

Make sure iTunesStoreX7 is installed first; it is also declared as a package dependency (`org.jyvee8games.itunesfix`), so Cydia/dpkg will ask for it if it is missing.

## AI Disclosure & Base Tweak

This tweak was made through **vibe-coding by [Muse from Meta](https://muse.ai/), a generative AI.**

It is based on [AppStoreFix](https://github.com/victorlobe/AppStoreFix-Tweak) by Victor Lobe (MIT License), ported and adapted for iOS 7.

## Building

Built with [Theos](https://theos.dev/). The included `build.sh` builds a fat armv7+arm64 dylib with an iOS 7.0 deployment target and packages it as a gzip-compressed `.deb` (iOS 7-era dpkg cannot unpack zstd debs).

One important note for anyone building iOS 7 tweaks with a newer SDK: `-fno-autolink` paired with `-Wl,-undefined,dynamic_lookup` is **required**. The iPhoneOS 9.3 SDK's autolink binds Foundation class symbols (e.g. `NSURLProtocol`) to CFNetwork, which iOS 7's CFNetwork does not export — dyld then silently fails to load the dylib, with no log and no crash. Both flags are already set in the `Makefile`.

## License

This project is licensed under the MIT License — see [LICENSE](LICENSE) for details.

- Based on AppStoreFix by Victor Lobe. His copyright notice is kept in the LICENSE file, as the MIT License requires; please keep it in any copies or substantial portions of this software.
- iTunesStoreX7 is a separate work by f3ar4future / Jyvee. It is **not** included in this repository or in the .deb, and remains under its own terms.
- This software is provided "as is", without warranty of any kind. Use it at your own risk.
- This project is not affiliated with, endorsed by, or sponsored by Apple Inc. iTunes Store, App Store, and iOS are trademarks of Apple Inc.
