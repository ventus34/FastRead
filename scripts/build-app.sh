#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP_NAME="FastRead"
BUILD_DIR="${ROOT_DIR}/build"
APP_BUNDLE="${BUILD_DIR}/${APP_NAME}.app"
SCRATCH_DIR="/tmp/fastread-release-build"

# Use MacOSX26.5.sdk automatically when running under CommandLineTools without full Xcode
SDK_FLAGS=()
if [[ -d "/Library/Developer/CommandLineTools/SDKs/MacOSX26.5.sdk" ]] && ! xcodebuild -version >/dev/null 2>&1; then
  export SDKROOT="/Library/Developer/CommandLineTools/SDKs/MacOSX26.5.sdk"
  SDK_FLAGS=(-Xswiftc -sdk -Xswiftc "$SDKROOT")
fi

export TMPDIR="/tmp"
export CLANG_MODULE_CACHE_PATH="/tmp/clang-module-cache"
export SWIFTPM_MODULECACHE_OVERRIDE="/tmp/swiftpm-module-cache"

echo "Building ${APP_NAME} (release)..."
# Note: --build-system native is required on CommandLineTools-only hosts so SwiftPM locates
# release output at ${SCRATCH_DIR}/release/${APP_NAME} and resolves host macro plugins consistently.
# Bash 3.2 treats an empty array as unset under set -u.
swift build \
  -c release \
  --package-path "$ROOT_DIR" \
  --disable-sandbox \
  --build-system native \
  --scratch-path "$SCRATCH_DIR" \
  --cache-path /tmp/swiftpm-cache \
  --config-path /tmp/swiftpm-config \
  --security-path /tmp/swiftpm-security \
  ${SDK_FLAGS[@]+"${SDK_FLAGS[@]}"} \
  -Xswiftc -module-cache-path -Xswiftc /tmp/clang-module-cache

BIN_PATH="${SCRATCH_DIR}/release/${APP_NAME}"
if [[ ! -x "$BIN_PATH" ]]; then
  echo "Error: Release binary not found at ${BIN_PATH}" >&2
  exit 1
fi

echo "Assembling ${APP_BUNDLE}..."
rm -rf "$APP_BUNDLE"
mkdir -p "${APP_BUNDLE}/Contents/MacOS" "${APP_BUNDLE}/Contents/Resources"

cp "$BIN_PATH" "${APP_BUNDLE}/Contents/MacOS/${APP_NAME}"
cp "${ROOT_DIR}/Resources/Info.plist" "${APP_BUNDLE}/Contents/Info.plist"

echo "Generating AppIcon.icns..."
swift -module-cache-path /tmp/clang-module-cache "${ROOT_DIR}/scripts/generate-icon.swift" "${APP_BUNDLE}/Contents/Resources/AppIcon.icns"

echo "Ad-hoc signing ${APP_BUNDLE}..."
codesign --force --deep --sign - "$APP_BUNDLE"

echo "Built ${APP_BUNDLE}"
