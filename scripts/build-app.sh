#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP_NAME="FastRead"
BUILD_DIR="${ROOT_DIR}/build"
APP_BUNDLE="${BUILD_DIR}/${APP_NAME}.app"
WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/fastread-build.XXXXXX")"
trap 'rm -rf "$WORK_DIR"' EXIT

SCRATCH_DIR="${WORK_DIR}/scratch"
CLANG_CACHE="${WORK_DIR}/clang-module-cache"
SWIFTPM_MODULE_CACHE="${WORK_DIR}/swiftpm-module-cache"
mkdir -p "$SCRATCH_DIR" "$CLANG_CACHE" "$SWIFTPM_MODULE_CACHE"

# Dynamically select a compatible CommandLineTools SDK when full Xcode is not installed.
SDK_FLAGS=()
if ! xcodebuild -version >/dev/null 2>&1; then
  CLT_SDKS_DIR="/Library/Developer/CommandLineTools/SDKs"
  if [[ -d "${CLT_SDKS_DIR}/MacOSX26.5.sdk" ]]; then
    export SDKROOT="${CLT_SDKS_DIR}/MacOSX26.5.sdk"
    SDK_FLAGS=(-Xswiftc -sdk -Xswiftc "$SDKROOT")
  elif LATEST_SDK="$(find "$CLT_SDKS_DIR" -maxdepth 1 -type d -name 'MacOSX*.sdk' | sort -V | tail -n 1)" && [[ -n "$LATEST_SDK" ]]; then
    export SDKROOT="$LATEST_SDK"
    SDK_FLAGS=(-Xswiftc -sdk -Xswiftc "$SDKROOT")
  fi
fi

export CLANG_MODULE_CACHE_PATH="$CLANG_CACHE"
export SWIFTPM_MODULECACHE_OVERRIDE="$SWIFTPM_MODULE_CACHE"

echo "Building ${APP_NAME} (release)..."
# Note: --build-system native is retained for CommandLineTools-only hosts where SwiftPM locates
# release output at ${SCRATCH_DIR}/release/${APP_NAME} and resolves host macro plugins consistently.
# Bash 3.2 treats an empty array as unset under set -u.
swift build \
  -c release \
  --package-path "$ROOT_DIR" \
  --disable-sandbox \
  --build-system native \
  --scratch-path "$SCRATCH_DIR" \
  --cache-path "${WORK_DIR}/swiftpm-cache" \
  --config-path "${WORK_DIR}/swiftpm-config" \
  --security-path "${WORK_DIR}/swiftpm-security" \
  ${SDK_FLAGS[@]+"${SDK_FLAGS[@]}"} \
  -Xswiftc -module-cache-path -Xswiftc "$CLANG_CACHE"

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
swift -module-cache-path "$CLANG_CACHE" "${ROOT_DIR}/scripts/generate-icon.swift" "${APP_BUNDLE}/Contents/Resources/AppIcon.icns"

echo "Ad-hoc signing ${APP_BUNDLE}..."
codesign --force --deep --sign - "$APP_BUNDLE"

echo "Built ${APP_BUNDLE}"
