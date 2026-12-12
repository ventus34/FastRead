#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TARGET_DIR="${1:-/usr/local/bin}"

mkdir -p "$TARGET_DIR"
chmod +x "${SCRIPT_DIR}/fastread"
ln -sf "${SCRIPT_DIR}/fastread" "${TARGET_DIR}/fastread"
echo "Installed fastread CLI symlink at ${TARGET_DIR}/fastread"
