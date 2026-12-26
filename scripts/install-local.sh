#!/bin/bash
# Builds Pinpoint, replaces /Applications/Pinpoint.app and opens it.
set -euo pipefail

cd "$(dirname "$0")/.."
TARGET="/Applications/Pinpoint.app"
# Anchored at the end so it matches the menubar app but not `Pinpoint --mcp` servers in use by agents.
RUNNING='Pinpoint\.app/Contents/MacOS/Pinpoint$'

./scripts/build-app.sh

if pgrep -f "$RUNNING" >/dev/null; then
    echo "==> Stopping the running app"
    pkill -f "$RUNNING" || true
    for _ in {1..25}; do
        pgrep -f "$RUNNING" >/dev/null || break
        sleep 0.2
    done
    if pgrep -f "$RUNNING" >/dev/null; then
        echo "Pinpoint is still running. Quit it and try again." >&2
        exit 1
    fi
fi

echo "==> Installing to $TARGET"
rm -rf "$TARGET"
ditto dist/Pinpoint.app "$TARGET"
open "$TARGET"
echo "==> Pinpoint is running in the menubar"
