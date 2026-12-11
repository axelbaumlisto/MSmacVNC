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

# Signing needs the Developer ID private key, and codesign reports a locked
# keychain as errSecInternalComponent - which reads like a broken identity
# rather than "unlock your login keychain". Fail with the actual instruction.
if ! security show-keychain-info "$HOME/Library/Keychains/login.keychain-db" >/dev/null 2>&1; then
    cat >&2 <<'MSG'
install_local: the login keychain is locked, so the Developer ID key cannot be used.
Signing it would fail with errSecInternalComponent. Unlock it first:

    security unlock-keychain ~/Library/Keychains/login.keychain-db

(or unlock it in Keychain Access), then run this again.
MSG
    exit 1
fi

cmake --build "$BUILD_DIR" -j"$(sysctl -n hw.ncpu)"
"$ROOT/packaging/bundle_and_sign.sh" "$BUILD_DIR/macVNC.app" "$STAGE/macVNC.app"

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
# Report the identity, and FAIL if it is not a Developer ID one: an ad-hoc
# signature here means the next rebuild changes the code identity and silently
# revokes the Screen Recording grant, which is the whole failure this script
# exists to prevent. Printed via a grep that is allowed to match nothing -
# under `set -o pipefail` an unmatched grep would abort a completed install.
codesign -dv --verbose=2 "$DEST" 2>&1 | grep -E 'Identifier|TeamIdentifier|Signature' || true
# `TeamIdentifier=not set` is what an ad-hoc signature reports, so the test is
# against that value - not merely against the key being present, which ad-hoc
# output also satisfies.
if codesign -dv --verbose=2 "$DEST" 2>&1 | grep -q 'TeamIdentifier=not set'; then
    echo "install_local: $DEST is ad-hoc signed (no TeamIdentifier)." >&2
    echo "Re-run packaging/bundle_and_sign.sh with a Developer ID identity." >&2
    exit 1
fi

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
