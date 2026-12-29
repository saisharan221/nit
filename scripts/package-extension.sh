#!/bin/bash
# Builds dist/Renn-Chrome-Extension.zip, ready for the Chrome Web Store.
set -euo pipefail

cd "$(dirname "$0")/.."
ZIP="$PWD/dist/Renn-Chrome-Extension.zip"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

cp -R web/extension/. "$WORK"
cp web/renn-bridge.js "$WORK"
mkdir -p dist
rm -f "$ZIP"
# The store wants manifest.json at the top of the archive.
(cd "$WORK" && zip -qrX "$ZIP" . -x '.*' '*/.*')
echo "==> Built dist/Renn-Chrome-Extension.zip ($(du -h "$ZIP" | cut -f1 | xargs))"
