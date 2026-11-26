#!/bin/bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
CONFIGURATION="${1:-release}"
if [ ! -f "$ROOT/.build/native/libAltranscribeWhisper.a" ]; then
    bash "$ROOT/apple/scripts/bootstrap-whisper.sh"
fi
swift build --package-path "$ROOT/apple" -c "$CONFIGURATION"
BIN="$(swift build --package-path "$ROOT/apple" -c "$CONFIGURATION" --show-bin-path)"
APP="$ROOT/build/macos/Altranscribe.app"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN/Altranscribe" "$APP/Contents/MacOS/Altranscribe"
cp "$ROOT/apple/Resources/Info.plist" "$APP/Contents/Info.plist"
cp "$ROOT/.build/native/whisper-LICENSE" "$APP/Contents/Resources/whisper-LICENSE"
cp "$ROOT/LICENSE" "$APP/Contents/Resources/Altranscribe-LICENSE"
cp -R "$ROOT/apple/Resources/Licenses" "$APP/Contents/Resources/"
cp -R "$BIN/Altranscribe_AltranscribeCore.bundle" "$APP/Contents/Resources/"
cp -R "$BIN/FluidAudio_FluidAudio.bundle" "$APP/Contents/Resources/"
install -m 644 "$ROOT/apple/.build/checkouts/FluidAudio/LICENSE" "$APP/Contents/Resources/Licenses/FluidAudio-LICENSE"
mkdir -p "$APP/Contents/Resources/Licenses/FluidAudio"
cp -fR "$ROOT/apple/.build/checkouts/FluidAudio/ThirdPartyLicenses/." "$APP/Contents/Resources/Licenses/FluidAudio/"
for LANGUAGE in en zh-Hans; do
    cp -R "$ROOT/apple/Resources/$LANGUAGE.lproj" "$APP/Contents/Resources/"
done
# Models are installed separately. Remove weights left by older builds, too.
rm -rf "$APP/Contents/Resources/Models"
if [ -f "$ROOT/apple/Resources/AppIcon.icns" ]; then
    cp "$ROOT/apple/Resources/AppIcon.icns" "$APP/Contents/Resources/"
fi
# An ad-hoc signature is a new one with every build, and macOS grants the microphone, system audio and
# Keychain items to a signature: each build would be asked for them again. ALTRANSCRIBE_SIGN_IDENTITY
# names an identity that stays the same instead; install-app.sh picks one for the copy it installs.
# The default stays ad hoc, which carries no name and is what a build made to be shared should have.
codesign --force --sign "${ALTRANSCRIBE_SIGN_IDENTITY:--}" "$APP"
printf '\nBuilt %s\n' "$APP"
