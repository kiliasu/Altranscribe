#!/bin/bash
# Runs the package's tests the way this Mac can build them; see mlx-build.sh. Arguments go to swift test:
#   bash apple/scripts/test.sh --filter CohereTests
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
if [ ! -f "$ROOT/.build/native/libAltranscribeWhisper.a" ]; then
    bash "$ROOT/apple/scripts/bootstrap-whisper.sh"
fi
source "$ROOT/apple/scripts/mlx-build.sh"
if [ -n "$MLX_PREBUILT" ]; then
    "${BUILD[@]}" --build-tests
    BIN="$("${BUILD[@]}" --show-bin-path)"
    for BUNDLE in "$BIN"/*.xctest; do
        mkdir -p "$BUNDLE/Contents/Resources"
        install_mlx_library "$BUNDLE/Contents/Resources" "$BIN"
    done
    exec "${TEST[@]}" --skip-build "$@"
fi
exec "${TEST[@]}" "$@"
