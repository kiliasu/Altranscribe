# Sourced by build-app.sh and test.sh with ROOT set. Decides how this Mac builds MLX, the runtime of
# Cohere Transcribe, whose Metal shaders are compiled with the package.
#
# With Xcode's Metal toolchain installed (xcodebuild -downloadComponent MetalToolchain) the default build
# does it all. Without it that build fails, so SwiftPM's native build system, which leaves the shaders
# alone, is used together with the shader library that the MLX project publishes for the same version.
# SwiftPM has deprecated that build system: once it is gone, the Metal toolchain is required.
MLX_VERSION=0.32.5 # The MLX inside mlx-swift 0.33.1, which Package.swift pins. Change them together.
MLX_WHEEL=https://files.pythonhosted.org/packages/82/9f/de0f97f5f59cef6335c5a22ce9f262da0f1743f70e7ab080286f5fb3bdee/mlx_metal-0.32.5-py3-none-macosx_14_0_arm64.whl
MLX_WHEEL_SHA256=c662c3543b9c5da2cbe121269cdf099d14447a48dac2d4d3e96965df3629c787
MLX_LIBRARY="$ROOT/.build/native/mlx-$MLX_VERSION.metallib"

BUILD=(swift build --package-path "$ROOT/apple")
TEST=(swift test --package-path "$ROOT/apple")
MLX_PREBUILT=
if ! xcrun metal --version >/dev/null 2>&1; then
    MLX_PREBUILT=1
    BUILD+=(--build-system native)
    TEST+=(--build-system native)
    if [ ! -f "$MLX_LIBRARY" ]; then
        echo "Xcode's Metal toolchain is not installed: fetching MLX's own shader library instead."
        mkdir -p "$ROOT/.build/native"
        WHEEL="$(mktemp -d)/mlx.whl"
        curl -fSL --retry 3 -o "$WHEEL" "$MLX_WHEEL"
        echo "$MLX_WHEEL_SHA256  $WHEEL" | shasum -a 256 -c - >/dev/null
        unzip -p "$WHEEL" mlx/lib/mlx.metallib > "$MLX_LIBRARY.part"
        mv "$MLX_LIBRARY.part" "$MLX_LIBRARY"
        rm -rf "$(dirname "$WHEEL")"
    fi
fi

# Puts the shader library where MLX looks for it: in the bundle the default build would have made,
# inside the Resources folder next to the program's MacOS folder.
install_mlx_library() {
    local resources="$1" bin="$2"
    local target="$resources/mlx-swift_Cmlx.bundle"
    rm -rf "$target"
    if [ -n "$MLX_PREBUILT" ]; then
        mkdir -p "$target/Contents/Resources"
        cp "$MLX_LIBRARY" "$target/Contents/Resources/default.metallib"
        cat > "$target/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>mlx-swift.Cmlx.resources</string>
<key>CFBundlePackageType</key><string>BNDL</string>
</dict></plist>
PLIST
    else
        cp -R "$bin/mlx-swift_Cmlx.bundle" "$target"
    fi
}
