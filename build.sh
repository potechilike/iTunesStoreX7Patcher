#!/bin/bash
# Build iTunesStoreX7Patcher v2.3.0-beta3 (fat armv7+arm64, iOS 7.0 deployment)
# on Linux. Reuses the Theos toolchain from ../spotify-ipad-spoof
# (symlinked as ./theos). ldid in-place signing fails on this workspace
# filesystem, so sign via /tmp.
set -euo pipefail
cd "$(dirname "$0")"

export THEOS="$PWD/theos"
VERSION="2.3.0-beta3"

make clean all FINALPACKAGE=1 TARGET_CODESIGN=/bin/true

DYLIB=".theos/obj/iTunesStoreX7Patcher.dylib"
TMPDYLIB="/tmp/iTunesStoreX7Patcher-$VERSION.dylib"
cp "$DYLIB" "$TMPDYLIB"
./tools/ldid -S "$TMPDYLIB"

STAGE="/tmp/itunesstorex7patcher-stage-$VERSION"
rm -rf "$STAGE"
DEST="$STAGE/Library/MobileSubstrate/DynamicLibraries"
mkdir -p "$DEST" "$STAGE/DEBIAN"
cp "$TMPDYLIB" "$DEST/iTunesStoreX7Patcher.dylib"
cp iTunesStoreX7Patcher.plist "$DEST/iTunesStoreX7Patcher.plist"
cp control "$STAGE/DEBIAN/control"
cp postinst "$STAGE/DEBIAN/postinst"
chmod 755 "$STAGE/DEBIAN/postinst"
chmod 755 "$DEST/iTunesStoreX7Patcher.dylib"
chmod 644 "$DEST/iTunesStoreX7Patcher.plist" "$STAGE/DEBIAN/control"
find "$STAGE" -type d -exec chmod 755 {} +

# gzip compression: iOS 7-era dpkg cannot unpack zstd debs.
DEB="${VERSION}_com.muse.iSX7Patcher_iphoneos-arm.deb"
dpkg-deb -Zgzip --root-owner-group --build "$STAGE" "$DEB"

echo "Built: $DEB"
ls -l "$DEB"
sha256sum "$DEB"
