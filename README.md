# iTunesStoreX7Patcher

**English** | [日本語](README.ja.md)

![Made with Muse](https://img.shields.io/badge/Made%20with-Muse%20from%20Meta-blueviolet)
![AI Disclosure](https://img.shields.io/badge/AI-vibe--coded-orange)

**iOS 7 iTunes Store Fixer!**

<p align="center">
  <img src="screenshots/NEE.png" width="30%">
  <img src="screenshots/movie.png" width="30%">
  <img src="screenshots/appstore.png" width="30%">
</p>

## Overview

_iTunesStoreX7Patcher_ is a patch tweak that adds iTunes Store fixing functionality to _[iTunesStoreX7](https://github.com/Junior-Is-Great67/iTunesStoreX7)_ (developed by f3ar4future / Jyvee).

iTunesStoreX7 fixes the App Store on iOS 7, but the iTunes Store still fails to connect. This tweak patches the missing pieces so the iTunes Store works again.

This tweak does not work on its own; it relies on iTunesStoreX7 for modern TLS and GSAPort for login. You need to get iTunesStoreX7 from Jax's Repo and GSAPort from Pod's Repo.

### AI Disclosure & Base Tweak

This tweak was made through **vibe-coding by [Muse from Meta](https://muse.ai/), a generative AI.**

It is based on _[AppStoreFix](https://github.com/victorlobe/AppStoreFix-Tweak)_ by Victor Lobe (MIT License), ported and adapted for iOS 7.

## Environment

- Works only on iOS 7.x (jailbroken, with MobileSubstrate).
- Tested on iPhone 5S (iOS 7.0.4). Fat armv7+arm64 binary, so 32-bit devices such as iPhone 4 on iOS 7 should also work (untested).
- iTunesStoreX7 and GSAPort are required.

## Installation

1. Add Jax's Repo (`http://cydia.jyvee8games.org/`) and Pod's Repo (`http://repo.podpod123.com/`).
2. Add PotechiLike Cydia Repo (`https://potechilike.github.io/repo/`)
3. Search “GSAPort”, “iTunesStoreX7” and “iTunesStoreX7Patcher”, and add them to the queue.
4. Install them.
5. REBOOT your device (Respring is not enough).

Make sure iTunesStoreX7 and GSAPort are queued properly; it is also declared as a package dependency (`org.jyvee8games.itunesfix` and `com.podpod123.gsaport`), so Cydia/dpkg will ask for it if they are missing.

## Features

### iTunes Store

- Fixes "Cannot connect to iTunes Store"
- Browsing charts and pages
- Downloading songs
- Purchasing songs
- Search
- Previews (songs and music videos)
- Movie detail pages (trailers, reviews, and related movies)
- Audiobook "Featured" and category pages

### App Store (partial)

- Sign-in and acquiring new free apps (login relay with retries; GSAPort required)
- Fixes search
- Fixes the language and charts on the "Featured" tab

## Known Issues

### Won't fix

- **On first install, an "iOS Update Available" alert may appear. Choose "Later".**
- **Sign-in fails without GSAPort.** Install GSAPort (see Overview) — this is a hard dependency, also declared in the package's `Depends`.
  - Sign-in may take a while: the login relay retries across endpoints for up to about 75 seconds before giving up. If the sign-in prompt seems stuck, wait for it instead of cancelling right away.
- The App Store "Near Me" tab and wishlist does not work. It has already been discontinued.
- Owned iTunes songs initially show a price (as if not purchased), because the server returns no ownership data on the legacy path. Tapping shows the owned/download dialog, so **no double purchase occurs**. The preview bar's initial label behaves the same.
- Movie trailer thumbnails may appear squished (wrong aspect ratio). The thumbnail frame forces the image into its shape.
- The "Write a Review" button on movie pages does not work.

### Planned fixes

- iBooks / Apple Books Store (planned: v3.0.0)
- The App Store "Featured" tab may not load on some storefronts (e.g. Ukraine). Under investigation; logs from affected storefronts are welcome!!!

Found a _bug_? Please open an Issue with your device, iOS version, and tweak version!

## Building

Built with [Theos](https://theos.dev/). The included `build.sh` builds a fat armv7+arm64 dylib with an iOS 7.0 deployment target and packages it as a gzip-compressed `.deb` (iOS 7-era dpkg cannot unpack zstd debs).

One important note for anyone building iOS 7 tweaks with a newer SDK: `-fno-autolink` paired with `-Wl,-undefined,dynamic_lookup` is **required**. The iPhoneOS 9.3 SDK's autolink binds Foundation class symbols (e.g. `NSURLProtocol`) to CFNetwork, which iOS 7's CFNetwork does not export — dyld then silently fails to load the dylib, with no log and no crash. Both flags are already set in the `Makefile`.

## License

This project is licensed under the MIT License — see [LICENSE](LICENSE) for details.

- Based on AppStoreFix by Victor Lobe. His copyright notice is kept in the LICENSE file, as the MIT License requires; please keep it in any copies or substantial portions of this software.
- iTunesStoreX7 is a separate work by f3ar4future / Jyvee. It is **not** included in this repository or in the .deb, and remains under its own terms.
- GSAPort is likewise a separate work and is **not** included in this repository or in the .deb.
- This software is provided "as is", without warranty of any kind. Use it at your own risk.
- This project is not affiliated with, endorsed by, or sponsored by Apple Inc. iTunes Store, App Store, and iOS are trademarks of Apple Inc.
