#!/bin/bash
# Builds Altranscribe and installs it in /Applications as the only copy on this Mac.
#
# macOS grants the microphone, system audio and Keychain items to a code signature, and it opens an
# app by its bundle identifier wherever a copy is registered. A build signed ad hoc has a new
# signature every time, and with two copies macOS can open the one the permissions were not given to.
# So this signs with an identity that stays the same from build to build when the Mac has one, and
# moves the app out of build/ instead of copying it.
#
#   ALTRANSCRIBE_SIGN_IDENTITY   The identity to sign with, by name or SHA-1; "-" for ad hoc.
#                                Default: the first Developer ID Application or Apple Development
#                                identity in the keychain, otherwise ad hoc. The signature names its
#                                identity, so share the ad-hoc build from build-app.sh, not this copy.
#   ALTRANSCRIBE_INSTALL_DIR     Where the app goes. Default: /Applications.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
DESTINATION="${ALTRANSCRIBE_INSTALL_DIR:-/Applications}"
TARGET="$DESTINATION/Altranscribe.app"
BUILT="$ROOT/build/macos/Altranscribe.app"
LSREGISTER=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister

if pgrep -x Altranscribe >/dev/null; then
    echo "Altranscribe is running. Quit it, then run this again." >&2
    exit 1
fi

IDENTITY="${ALTRANSCRIBE_SIGN_IDENTITY:-}"
if [ -z "$IDENTITY" ]; then
    IDENTITIES="$(security find-identity -v -p codesigning 2>/dev/null || true)"
    for KIND in "Developer ID Application" "Apple Development"; do
        IDENTITY="$(printf '%s\n' "$IDENTITIES" | awk -v kind="$KIND" 'index($0, "\"" kind ": ") { print $2; exit }')"
        [ -n "$IDENTITY" ] && break
    done
fi
if [ -z "$IDENTITY" ] || [ "$IDENTITY" = "-" ]; then
    IDENTITY="-"
    echo "No code-signing identity was found, so the app is signed ad hoc: macOS will ask for the" >&2
    echo "microphone, system audio and Keychain again after every install." >&2
fi

ALTRANSCRIBE_SIGN_IDENTITY="$IDENTITY" bash "$ROOT/apple/scripts/build-app.sh" release

# The new app takes the old one's place in one step; a copy that fails leaves the old one as it was.
STAGED="$DESTINATION/.Altranscribe.app.installing"
rm -rf "$STAGED"
ditto "$BUILT" "$STAGED"
rm -rf "$TARGET"
mv "$STAGED" "$TARGET"
rm -rf "$BUILT"
"$LSREGISTER" -u "$BUILT" >/dev/null 2>&1 || true
"$LSREGISTER" -f "$TARGET" >/dev/null 2>&1 || true
printf '\nInstalled %s\n' "$TARGET"

# Which copy macOS opens for the app's identifier, asked without launching anything.
OPENED="$(osascript -l JavaScript -e 'ObjC.import("AppKit"); var u = $.NSWorkspace.sharedWorkspace.URLForApplicationWithBundleIdentifier("app.altranscribe.mac"); u.isNil() ? "" : u.path.js' 2>/dev/null || true)"
if [ -n "$OPENED" ] && [ "$OPENED" != "$TARGET" ]; then
    printf '\nAnother copy is registered, and macOS may open it instead of the installed app:\n  %s\n' "$OPENED" >&2
    echo "Remove it: permissions granted to one copy do not reach the other." >&2
fi
