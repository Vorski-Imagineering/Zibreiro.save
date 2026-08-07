#!/bin/zsh
set -euo pipefail

ROOT_DIR="${0:A:h}"
SDK_PATH="$(xcrun --sdk macosx --show-sdk-path)"
SDK_VERSION="$(xcrun --sdk macosx --show-sdk-version)"
DEPLOYMENT_TARGET="${MACOSX_DEPLOYMENT_TARGET:-15.0}"
ALGORITHM_VERSION="${ZIBREIRO_ALGORITHM_VERSION:-6}"
ARCH="$(uname -m)"
BUILD_DIR="$ROOT_DIR/build"
BUNDLE_DIR="$BUILD_DIR/Zibreiro.saver"
METAL_AIR="$BUILD_DIR/ZibreiroShaders.air"
METAL_LIBRARY="$BUILD_DIR/default.metallib"
RENDER_VALIDATOR="$BUILD_DIR/validate-renderer"
LIFECYCLE_TEST="$BUILD_DIR/lifecycle-test"
MODULE_CACHE_PATH="${ZIBREIRO_MODULE_CACHE_PATH:-/tmp/zibreiro-metal-module-cache}"

mkdir -p "$BUILD_DIR"
mkdir -p "$MODULE_CACHE_PATH"

case "$ALGORITHM_VERSION" in
  1|2|3|4|5|6|7) ;;
  *) echo "Unsupported ZIBREIRO_ALGORITHM_VERSION: $ALGORITHM_VERSION" >&2; exit 2 ;;
esac

# Command Line Tools do not include these compilers. This explicit check keeps
# a partial saver from being mistaken for a Metal build.
xcrun --sdk macosx metal -fmodules-cache-path="$MODULE_CACHE_PATH" -D "ZIBREIRO_ALGORITHM_VERSION=$ALGORITHM_VERSION" -c "$ROOT_DIR/Shaders/ZibreiroShaders.metal" -o "$METAL_AIR"
xcrun --sdk macosx metallib "$METAL_AIR" -o "$METAL_LIBRARY"

mkdir -p "$BUNDLE_DIR/Contents/MacOS" "$BUNDLE_DIR/Contents/Resources"
cp "$METAL_LIBRARY" "$BUNDLE_DIR/Contents/Resources/default.metallib"

swiftc \
  -sdk "$SDK_PATH" \
  -module-cache-path "$MODULE_CACHE_PATH" \
  -target "${ARCH}-apple-macosx${DEPLOYMENT_TARGET}" \
  -parse-as-library \
  "$ROOT_DIR/Sources/ZibreiroScreenSaverView.swift" \
  "$ROOT_DIR/Sources/MetalRenderer.swift" \
  "$ROOT_DIR/Sources/ZibreiroUniforms.swift" \
  -o "$BUNDLE_DIR/Contents/MacOS/Zibreiro" \
  -framework ScreenSaver \
  -framework Metal \
  -framework MetalKit \
  -Xlinker -bundle \
  -Xlinker -undefined \
  -Xlinker dynamic_lookup

cp "$ROOT_DIR/Supporting Files/Info.plist" "$BUNDLE_DIR/Contents/Info.plist"
plutil -replace ZibreiroAlgorithmVersion -integer "$ALGORITHM_VERSION" "$BUNDLE_DIR/Contents/Info.plist"
# Kept as a legacy visual reference; it is not loaded or linked by the saver.
cp "$ROOT_DIR/Resources/index.html" "$BUNDLE_DIR/Contents/Resources/index.html"
cp "$ROOT_DIR/Resources/blue-noise-128.raw" "$BUNDLE_DIR/Contents/Resources/blue-noise-128.raw"

plutil -lint "$BUNDLE_DIR/Contents/Info.plist" >/dev/null
codesign --force --deep --sign - "$BUNDLE_DIR" >/dev/null

# Compilation alone does not prove the shader produces visible pixels. Render
# the installed algorithm through a simulated 5K output and fail the build if
# GPU execution fails or the sampled frame is black.
swiftc \
  -sdk "$SDK_PATH" \
  -module-cache-path "$MODULE_CACHE_PATH" \
  -target "${ARCH}-apple-macosx${DEPLOYMENT_TARGET}" \
  "$ROOT_DIR/Tools/validate_renderer.swift" \
  -o "$RENDER_VALIDATOR" \
  -framework Foundation \
  -framework Metal
"$RENDER_VALIDATOR" "$BUNDLE_DIR"

# A saver that renders correctly can still reach the display as black if the
# host lifecycle refuses to start it. Drive a stop notification followed by a
# new session in one process, which is what macOS does when it reuses the
# legacy host, and fail the build if the second session attaches no renderer.
swiftc \
  -sdk "$SDK_PATH" \
  -module-cache-path "$MODULE_CACHE_PATH" \
  -target "${ARCH}-apple-macosx${DEPLOYMENT_TARGET}" \
  "$ROOT_DIR/Tools/lifecycle_test.swift" \
  -o "$LIFECYCLE_TEST" \
  -framework AppKit \
  -framework ScreenSaver
"$LIFECYCLE_TEST" "$BUNDLE_DIR"

echo "Built $BUNDLE_DIR"
echo "SDK: macOS $SDK_VERSION ($SDK_PATH)"
echo "Architecture: $ARCH"
echo "Algorithm: $ALGORITHM_VERSION"
