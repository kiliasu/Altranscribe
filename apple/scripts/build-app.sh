#!/bin/bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
CONFIGURATION="${1:-release}"
# MLX, which runs Cohere Transcribe, has Metal shaders to compile. The compiler is a part of Xcode that is
# downloaded separately.
if ! xcrun metal --version >/dev/null 2>&1; then
    echo "Install Xcode's Metal toolchain first: xcodebuild -downloadComponent MetalToolchain" >&2
    exit 1
fi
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
CHECKOUTS="$ROOT/apple/.build/checkouts"
# SwiftPM compiles MLX's shaders with fast math and has no setting for it. MLX's own builds turn it off:
# with it, some of the word times that Cohere Transcribe gives move by up to a third of a second. So the
# app gets the same shaders, compiled the way MLX compiles them.
rm -rf "$APP/Contents/Resources/mlx-swift_Cmlx.bundle"
cp -R "$BIN/mlx-swift_Cmlx.bundle" "$APP/Contents/Resources/"
SHADERS="$(mktemp -d)"
find "$CHECKOUTS/mlx-swift/Source/Cmlx/mlx-generated/metal" -name '*.metal' -print0 |
    while IFS= read -r -d '' FILE; do
        xcrun -sdk macosx metal -x metal -fno-fast-math -Wno-c++17-extensions -Wno-c++20-extensions \
            -target air64-apple-macos14.0 -c "$FILE" -o "$SHADERS/$(basename "$FILE" .metal).air"
    done
xcrun -sdk macosx metal "$SHADERS"/*.air \
    -o "$APP/Contents/Resources/mlx-swift_Cmlx.bundle/Contents/Resources/default.metallib"
rm -rf "$SHADERS"
# The packages Cohere Transcribe brings in, each under its own name, and the code MLX itself includes.
for PACKAGE in mlx-audio-swift mlx-swift swift-transformers swift-huggingface swift-jinja swift-collections \
               swift-crypto swift-asn1 swift-numerics EventSource yyjson zstd; do
    for FILE in "$CHECKOUTS/$PACKAGE"/LICENSE* "$CHECKOUTS/$PACKAGE"/NOTICE*; do
        [ -f "$FILE" ] && install -m 644 "$FILE" "$APP/Contents/Resources/Licenses/$PACKAGE-$(basename "$FILE")"
    done
done
for PART in mlx/LICENSE mlx-c/LICENSE metal-cpp/LICENSE.txt fmt/LICENSE json/LICENSE.MIT; do
    install -m 644 "$CHECKOUTS/mlx-swift/Source/Cmlx/$PART" "$APP/Contents/Resources/Licenses/mlx-swift-${PART/\//-}"
done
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
