#!/bin/bash
# Builds Renn, replaces /Applications/Renn.app and opens it. Quits a running Nit, as Renn was called before, since both
# would claim the same shortcuts, but leaves it and ~/.nit where they are.
set -euo pipefail

cd "$(dirname "$0")/.."
TARGET="/Applications/Renn.app"
STAGE="$(dirname "$TARGET")/.Renn-install-$$"
trap 'rm -rf "$STAGE"' EXIT

./scripts/build-app.sh

# Anchored at the end so it matches the menubar app but not `--mcp` servers in use by agents.
is_running() { pgrep -f "$1\.app/Contents/MacOS/$1\$" >/dev/null; }

wait_for_exit() {
    for _ in {1..25}; do
        is_running "$1" || return 0
        sleep 0.2
    done
    return 1
}

for name in Nit Renn; do
    is_running "$name" || continue
    echo "==> Quitting $name"
    # A normal quit lets it save a live session and review edits first.
    osascript -e "tell application id \"com.videntic.$(tr '[:upper:]' '[:lower:]' <<< "$name")\" to quit" >/dev/null 2>&1 || true
    # Never force-kill: a session still being finalized would lose its pins.
    if ! wait_for_exit "$name"; then
        echo "$name is still running (possibly mid-recording). Quit it manually and re-run install-local.sh." >&2
        exit 1
    fi
done

echo "==> Installing to $TARGET"
# Copied next to the target first, so a failed copy leaves the installed app untouched.
mkdir -p "$STAGE"
ditto dist/Renn.app "$STAGE/Renn.app"
if [[ -e "$TARGET" ]]; then mv "$TARGET" "$STAGE/previous.app"; fi
if ! mv "$STAGE/Renn.app" "$TARGET"; then
    [[ -e "$STAGE/previous.app" ]] && mv "$STAGE/previous.app" "$TARGET"
    echo "Couldn't install $TARGET; the previous version was restored." >&2
    exit 1
fi
open "$TARGET"
echo "==> Renn is running in the menubar"
