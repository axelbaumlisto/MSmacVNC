#!/usr/bin/env bash
# Install the current build into /Applications the way that KEEPS macOS
# permissions.
#
# The thing this script exists to prevent: dittoing build-release-arm64's app
# straight into /Applications. That bundle is ad-hoc signed, its code identity
# changes with every rebuild, and TCC's Screen Recording grant is tied to that
# identity - so the app comes up unable to capture and macOS re-prompts, every
# build, forever. It also still links /opt/homebrew dylibs, so it is not the
# artifact anyone ships. Signing with the Developer ID identity first makes the
# identity stable, and the grant survives the next install.
#
# The FIRST install after an ad-hoc one still needs one approval (the identity
# genuinely changed, and a stale grant for the old one would otherwise shadow
# it); `tccutil reset ScreenCapture net.christianbeier.macVNC` clears that.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BUILD_DIR="${MACVNC_BUILD_DIR:-$ROOT/build-release-arm64}"
DEST="${MACVNC_INSTALL_DEST:-/Applications/macVNC.app}"
BACKUP_DIR="${MACVNC_BACKUP_DIR:-$HOME/.macvnc-backups}"
STAGE="$(mktemp -d /tmp/macvnc-install.XXXXXX)"
trap 'rm -rf "$STAGE"' EXIT

# The identity/keychain precondition lives in packaging/bundle_and_sign.sh:
# it is a property of signing, and every signer (this script, make_release.sh,
# the DMG step) must inherit it rather than restate it.

cmake --build "$BUILD_DIR" -j"$(sysctl -n hw.ncpu)"
"$ROOT/packaging/bundle_and_sign.sh" "$BUILD_DIR/macVNC.app" "$STAGE/macVNC.app"

# Validate the STAGED bundle, before anything destructive happens: an ad-hoc
# signature here would change the code identity and silently revoke the Screen
# Recording grant on the next rebuild, and the previous install is still intact
# at this point. `ditto` preserves the signature, so checking the stage is
# equivalent to checking the destination.
#
# The match is a case over a captured string rather than `... | grep -q`: under
# `set -o pipefail`, grep -q exiting early can SIGPIPE the producer, the 141
# becomes the pipeline status, and the guard reads FALSE - failing open on
# exactly the case it exists to catch.
STAGED_SIG="$(codesign -dv --verbose=2 "$STAGE/macVNC.app" 2>&1 || true)"
case "$STAGED_SIG" in
    *"TeamIdentifier=not set"*)
        echo "install_local: bundle_and_sign produced an ad-hoc signature; nothing was installed." >&2
        echo "Set MACVNC_SIGN_IDENTITY to a Developer ID Application identity, and check it exists:" >&2
        echo "    security find-identity -v -p codesigning" >&2
        exit 1 ;;
    *TeamIdentifier=*)
        : ;;
    *)
        echo "install_local: cannot read the staged bundle's signature; nothing was installed." >&2
        exit 1 ;;
esac

# Backups live in BACKUP_DIR, not $HOME: a macVNC.app under $HOME carries the
# same CFBundleIdentifier as the installed one, and Spotlight/LaunchServices
# index it as an application - the duplicate-registration problem this script
# otherwise spends a loop below undoing.
if [ -d "$DEST" ]; then
    mkdir -p "$BACKUP_DIR"
    BACKUP="$BACKUP_DIR/macVNC.app.bak-$(date +%Y%m%d-%H%M%S)"
    ditto "$DEST" "$BACKUP"
    echo "backup: $BACKUP"
fi

pkill -f "$DEST/Contents/MacOS/macVNC" 2>/dev/null || true
sleep 2
rm -rf "$DEST"
ditto "$STAGE/macVNC.app" "$DEST"
printf '%s\n' "$STAGED_SIG" | grep -E 'Identifier|TeamIdentifier' || true

# One identity, one bundle. Every macVNC.app in a build directory or a backup
# carries the same CFBundleIdentifier, and LaunchServices happily registers all
# of them: the permission panes then list the app several times and a grant can
# land on a copy that is never launched. Unregister everything except $DEST.
LSREGISTER=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister
for stale in "$ROOT"/build*/macVNC.app "$HOME"/macVNC.app.bak-*/ "$BACKUP_DIR"/macVNC.app*; do
    [ -e "$stale" ] && "$LSREGISTER" -u "$stale" >/dev/null 2>&1 || true
done

open -a "$DEST"
echo "installed and launched: $DEST"
