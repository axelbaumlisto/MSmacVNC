#!/usr/bin/env bash
# Build a signed, notarized, stapled standalone macVNC DMG.
#
# Critical correctness notes (learned the hard way):
#  1) Bundle the REAL dylib targets (os.path.realpath), never the version
#     symlinks — copying a symlink target incorrectly can pull in a stale/
#     mismatched OpenSSL that breaks libvncserver's DES password check.
#  2) Sign the app with hardened runtime AND the entitlement
#     com.apple.security.cs.disable-library-validation, otherwise the bundled
#     Homebrew-signed dylibs (libvncserver/OpenSSL) fail library validation and
#     the VNC password check fails ("password check failed") for every client.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
. "$ROOT/packaging/signing_identity.sh"
# No default: notarization needs a notarytool keychain profile that belongs to
# THIS project. The old default named one from an unrelated project, so the
# first submit failed with a profile-not-found error that read like an Apple
# outage. Fail early with the command that creates it instead.
NOTARY_PROFILE="${MACVNC_NOTARY_PROFILE:-}"
BUILD_DIR="${MACVNC_BUILD_DIR:-$ROOT/build-release-arm64}"

# The notary guard comes FIRST: it does not depend on a build existing, and a
# release run with no profile should say so rather than die inside PlistBuddy
# on a clean tree.
if [ -z "$NOTARY_PROFILE" ]; then
    cat >&2 <<'MSG'
make_release: MACVNC_NOTARY_PROFILE is not set.

Notarization needs an app-specific password stored under a profile name:

    xcrun notarytool store-credentials <profile-name> \
        --apple-id <your-apple-id> --team-id GZL949D756

then: MACVNC_NOTARY_PROFILE=<profile-name> make_release.sh
MSG
    exit 1
fi

if ! xcrun notarytool history --keychain-profile "$NOTARY_PROFILE" >/dev/null 2>&1; then
    echo "make_release: no usable notarization profile named '$NOTARY_PROFILE'." >&2
    echo "Create it with: xcrun notarytool store-credentials $NOTARY_PROFILE --apple-id <id> --team-id GZL949D756" >&2
    exit 1
fi

VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$BUILD_DIR/macVNC.app/Contents/Info.plist")"
DIST_DIR="$ROOT/dist/release-$VERSION"
STAGE="$(mktemp -d /tmp/macvnc-stage.XXXXXX)"
DMGROOT="$(mktemp -d /tmp/macvnc-dmgroot.XXXXXX)"
trap 'rm -rf "$STAGE" "$DMGROOT"' EXIT
APP="$STAGE/macVNC.app"
DMG="$DIST_DIR/macVNC-$VERSION-arm64.dmg"

rm -rf "$DIST_DIR"; mkdir -p "$DIST_DIR"

# Bundle the Homebrew dylibs and sign - shared with packaging/install_local.sh,
# so a local install and a release DMG cannot be signed differently.
"$ROOT/packaging/bundle_and_sign.sh" "$BUILD_DIR/macVNC.app" "$APP"

# --- DMG, notarize, staple ---
cp -R "$APP" "$DMGROOT/macVNC.app"
ln -s /Applications "$DMGROOT/Applications"
cp "$ROOT/RELEASE_NOTES.md" "$DMGROOT/RELEASE_NOTES.md" 2>/dev/null || true
hdiutil create -volname "macVNC $VERSION" -srcfolder "$DMGROOT" -ov -format UDZO "$DMG" >/dev/null
codesign --force --timestamp --sign "$IDENTITY" "$DMG"
xcrun notarytool submit "$DMG" --keychain-profile "$NOTARY_PROFILE" --wait
xcrun stapler staple "$DMG"
xcrun stapler validate "$DMG"
spctl -a -vvv -t install "$DMG" 2>&1 || true
( cd "$DIST_DIR" && shasum -a 256 "$(basename "$DMG")" > SHA256SUMS.txt )
echo "OK $DMG"
shasum -a 256 "$DMG"
