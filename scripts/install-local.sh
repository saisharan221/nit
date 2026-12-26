#!/bin/bash
# Builds Pinpoint, replaces /Applications/Pinpoint.app and opens it.
set -euo pipefail

cd "$(dirname "$0")/.."
TARGET="/Applications/Pinpoint.app"
BUNDLE_ID="com.videntic.pinpoint"
# Anchored at the end so it matches the menubar app but not `Pinpoint --mcp` servers in use by agents.
RUNNING='Pinpoint\.app/Contents/MacOS/Pinpoint$'
STAGE="$(dirname "$TARGET")/.Pinpoint-install-$$"
trap 'rm -rf "$STAGE"' EXIT

./scripts/build-app.sh

wait_for_exit() {
    for _ in {1..25}; do
        pgrep -f "$RUNNING" >/dev/null || return 0
        sleep 0.2
    done
    return 1
}

if pgrep -f "$RUNNING" >/dev/null; then
    echo "==> Quitting the running app"
    # A normal quit lets Pinpoint save a live session and review edits first.
    osascript -e "tell application id \"$BUNDLE_ID\" to quit" >/dev/null 2>&1 || true
    # Never force-kill: a session still being finalized would lose its pins.
    if ! wait_for_exit; then
        echo "Pinpoint is still running (possibly mid-recording). Quit it manually and re-run install-local.sh." >&2
        exit 1
    fi
fi

echo "==> Installing to $TARGET"
# Copied next to the target first, so a failed copy leaves the installed app untouched.
mkdir -p "$STAGE"
ditto dist/Pinpoint.app "$STAGE/Pinpoint.app"
if [[ -e "$TARGET" ]]; then mv "$TARGET" "$STAGE/previous.app"; fi
if ! mv "$STAGE/Pinpoint.app" "$TARGET"; then
    [[ -e "$STAGE/previous.app" ]] && mv "$STAGE/previous.app" "$TARGET"
    echo "Couldn't install $TARGET; the previous version was restored." >&2
    exit 1
fi
open "$TARGET"
echo "==> Pinpoint is running in the menubar"
