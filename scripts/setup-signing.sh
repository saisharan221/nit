#!/bin/bash
# Asks for the Apple signing certificate and notarization key, checks them on this Mac, and saves them as the five
# APPLE_* secrets that release.yml needs. docs/RELEASING.md explains how to get the two files.
#
#   ./scripts/setup-signing.sh             # check and upload
#   ./scripts/setup-signing.sh --dry-run   # check only; also accepts a self-signed test certificate
#
# Optional: REPO (default saisharan221/renn). Works with the bash 3.2 that macOS ships.
set -euo pipefail
umask 077

REPO="${REPO:-saisharan221/renn}"
DRY_RUN=false
export GH_PROMPT_DISABLED=1

say() { printf '%s\n' "$*"; }
problem() { printf '\n✗ %s\n' "$*" >&2; }
fail() {
    problem "$@"
    exit 1
}

case "${1:-}" in
    "") ;;
    --dry-run) DRY_RUN=true ;;
    *) fail "Unknown option: $1. Use --dry-run, or nothing." ;;
esac
if [[ $# -gt 1 ]]; then fail "Use --dry-run, or nothing."; fi
if [[ "$(uname)" != "Darwin" ]]; then fail "Run this on a Mac: it checks the certificate with macOS's own tools."; fi

WORK="$(mktemp -d)"
KEYCHAIN="$WORK/check.keychain-db"
cleanup() {
    # Ctrl-C at the password would otherwise leave the Terminal not showing what is typed.
    if [[ -t 0 ]]; then stty echo || true; fi
    if [[ -e "$KEYCHAIN" ]]; then security delete-keychain "$KEYCHAIN" 2>/dev/null || true; fi
    rm -rf "$WORK"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM HUP

# MARK: Asking

# Sets ANSWER.
ask() {
    ANSWER=""
    read -rp "$1" ANSWER || [[ -n "$ANSWER" ]] || fail "Stopped. Nothing was uploaded."
}

# Turns what dragging a file into Terminal types, or a quoted or ~ path, into the plain path.
clean_path() {
    local path="$1"
    path="${path#"${path%%[![:space:]]*}"}"
    path="${path%"${path##*[![:space:]]}"}"
    if [[ ${#path} -ge 2 && ( "$path" == \"*\" || "$path" == \'*\' ) ]]; then
        path="${path:1:${#path}-2}"
    elif [[ ! -e "$path" ]]; then
        path="$(printf '%s\n' "$path" | sed -E 's/\\(.)/\1/g')"
    fi
    # shellcheck disable=SC2088 # Typed by a person, so the shell never expanded it.
    if [[ "$path" == "~/"* ]]; then path="$HOME/${path#*/}"; fi
    printf '%s\n' "$path"
}

# Asks until there is a readable file. Sets ANSWER.
ask_file() {
    while true; do
        ask "$1"
        ANSWER="$(clean_path "$ANSWER")"
        if [[ -z "$ANSWER" ]]; then
            problem "Drag the file from Finder into this window, then press Return."
        elif [[ ! -f "$ANSWER" ]]; then
            problem "There is no file at: $ANSWER"
        elif [[ ! -r "$ANSWER" ]]; then
            problem "macOS doesn't let Terminal read that file. Move it to your home folder and try again."
        elif [[ ! -s "$ANSWER" ]]; then
            problem "That file is empty. Export or download it again."
        else
            return 0
        fi
    done
}

# MARK: GitHub access

if [[ "$DRY_RUN" == true ]]; then say "Dry run: nothing will be uploaded."; fi
say "==> Checking your access to $REPO"
if ! command -v gh >/dev/null; then
    fail "The GitHub CLI isn't installed. Get it from https://cli.github.com (or run: brew install gh), then run: gh auth login"
fi
if ! gh auth status --hostname github.com >/dev/null 2>&1; then
    fail "You aren't logged in to GitHub, or your login has expired. Run: gh auth login"
fi
if ! CAN_PUSH="$(gh api "repos/$REPO" --jq '.permissions.push' 2>"$WORK/gh-error")"; then
    if grep -q "HTTP 404" "$WORK/gh-error"; then
        fail "Your GitHub account can't see $REPO. Accept the invitation at https://github.com/$REPO/invitations, or ask Sai to invite you. If you have several accounts, run: gh auth switch"
    fi
    fail "GitHub didn't answer as expected: $(cat "$WORK/gh-error")"
fi
if [[ "$CAN_PUSH" != "true" ]]; then
    fail "Your GitHub account can see $REPO but not change it. Ask Sai to give you Write access."
fi
# What saving a secret starts with.
if ! gh api "repos/$REPO/actions/secrets/public-key" >/dev/null 2>&1; then
    fail "Your GitHub login isn't allowed to save secrets in $REPO. Run: gh auth refresh --hostname github.com --scopes repo,workflow"
fi

# MARK: Certificate

# Imports CERT into a keychain only this script knows, which is deleted on exit. Never touches the user's own.
import_certificate() {
    local keychain_password escaped
    if [[ -e "$KEYCHAIN" ]]; then security delete-keychain "$KEYCHAIN"; fi
    keychain_password="$(uuidgen)"
    security create-keychain -p "$keychain_password" "$KEYCHAIN"
    security set-keychain-settings "$KEYCHAIN"
    security unlock-keychain -p "$keychain_password" "$KEYCHAIN"
    # A copy, so the command holds no path that needs escaping. The password goes through stdin, since any program on this
    # Mac can read the arguments of another.
    cat "$CERT" > "$WORK/cert.p12"
    escaped="$(printf '%s\n' "$CERT_PASSWORD" | sed 's/[\\"]/\\&/g')"
    printf 'import "%s" -k "%s" -f pkcs12 -P "%s"\n' "$WORK/cert.p12" "$KEYCHAIN" "$escaped" |
        security -i >"$WORK/import.log" 2>&1
}

say
ask_file "1/5  Drag your exported Developer ID certificate (.p12) here and press Return: "
CERT="$ANSWER"
while true; do
    CERT_PASSWORD=""
    IFS= read -rsp "2/5  Password you chose when exporting it (stays hidden): " CERT_PASSWORD ||
        [[ -n "$CERT_PASSWORD" ]] || fail "Stopped. Nothing was uploaded."
    say
    if [[ -z "$CERT_PASSWORD" ]]; then
        problem "The export needs a password. If you left it empty, export the certificate again with one."
        continue
    fi
    if import_certificate; then break; fi
    if grep -qiE "passphrase|password|MAC verification" "$WORK/import.log"; then
        problem "That password doesn't open the certificate. Try again."
        continue
    fi
    fail "macOS can't read that file as a .p12 certificate. In Keychain Access → My Certificates, right-click 'Developer ID Application: …' → Export, and choose the .p12 format."
done

# The same check as release.yml.
developer_ids() { awk '/"Developer ID Application: / { print $2 }' | sort -u; }
IDENTITIES="$(security find-identity -v -p codesigning "$KEYCHAIN" | developer_ids)"
FOUND="$(security find-identity -p codesigning "$KEYCHAIN")"
if [[ -z "$IDENTITIES" && "$DRY_RUN" == true ]]; then
    IDENTITIES="$(grep 'CSSMERR_TP_NOT_TRUSTED' <<< "$FOUND" | developer_ids)" || true
    if [[ -n "$IDENTITIES" ]]; then say "Note: Apple didn't issue this certificate. That's fine for a dry run, but a real run refuses it."; fi
fi
if [[ -z "$IDENTITIES" ]]; then
    if grep -q "CSSMERR_TP_CERT_EXPIRED" <<< "$FOUND"; then
        fail "That certificate has expired. Create a new Developer ID Application certificate in Xcode → Settings → Accounts → Manage Certificates."
    fi
    say "$FOUND" >&2
    fail "That file has no valid 'Developer ID Application' certificate with its private key. In Keychain Access → My Certificates, export the one with a key under it."
fi
if [[ "$IDENTITIES" == *$'\n'* ]]; then
    say "$FOUND" >&2
    fail "That file has several Developer ID Application certificates. Export only the one to sign with."
fi
say "✓ $(grep -F "$IDENTITIES" <<< "$FOUND" | sed -E 's/^[^"]*"(.*)".*$/\1/' | head -1)"

# MARK: Notarization key

say
while true; do
    ask_file "3/5  Drag your App Store Connect API key (AuthKey_….p8) here and press Return: "
    API_KEY="$ANSWER"
    if grep -q -- "-----BEGIN PRIVATE KEY-----" "$API_KEY" && grep -q -- "-----END PRIVATE KEY-----" "$API_KEY"; then break; fi
    problem "That isn't an App Store Connect key. It should be the .p8 file you downloaded, usually called AuthKey_XXXXXXXXXX.p8."
done

SUGGESTED_ID=""
if [[ "$(basename "$API_KEY")" =~ ^AuthKey_([A-Z0-9]{10})([^A-Za-z0-9].*)?\.p8$ ]]; then SUGGESTED_ID="${BASH_REMATCH[1]}"; fi
while true; do
    if [[ -n "$SUGGESTED_ID" ]]; then
        ask "4/5  Key ID [press Return for $SUGGESTED_ID]: "
    else
        ask "4/5  Key ID, next to the key in App Store Connect: "
    fi
    KEY_ID="$(tr -d '[:space:]' <<< "${ANSWER:-$SUGGESTED_ID}" | tr '[:lower:]' '[:upper:]')"
    if [[ "$KEY_ID" =~ ^[A-Z0-9]{10}$ ]]; then break; fi
    problem "A Key ID has exactly 10 letters and digits, like 2X9R4HXF34."
done

while true; do
    ask "5/5  Issuer ID, above the list of Team Keys in App Store Connect: "
    ISSUER_ID="$(tr -d '[:space:]' <<< "$ANSWER" | tr '[:upper:]' '[:lower:]')"
    if [[ "$ISSUER_ID" =~ ^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$ ]]; then break; fi
    problem "An Issuer ID looks like 57246542-96fe-1a63-e053-0824d011072a. If you don't see one, you are on Individual Keys; switch to Team Keys."
done

# MARK: Upload

say
if [[ "$DRY_RUN" == true ]]; then
    say "✓ Everything checks out. Dry run, so nothing was uploaded to $REPO."
    exit 0
fi

# The value comes from stdin, so it is never in an argument or on screen.
save() {
    if ! gh secret set "$1" --repo "$REPO" >/dev/null; then
        fail "GitHub didn't save $1. Some secrets may be saved already; it's safe to run this again."
    fi
    say "✓ $1"
}
say "==> Saving five encrypted secrets in $REPO"
/usr/bin/base64 < "$CERT" | save APPLE_CERT_P12_BASE64
printf '%s' "$CERT_PASSWORD" | save APPLE_CERT_PASSWORD
/usr/bin/base64 < "$API_KEY" | save APPLE_API_KEY_P8_BASE64
printf '%s' "$KEY_ID" | save APPLE_API_KEY_ID
printf '%s' "$ISSUER_ID" | save APPLE_API_ISSUER_ID

say
say "Done. Delete the .p12 now (it can sign apps as you), and keep the .p8 somewhere safe: Apple lets you download it only once."
say "  $CERT"
say
ANSWER=""
read -rp "Start a test build now? It signs and notarizes, but publishes nothing. (y/N) " ANSWER || true
if [[ "$ANSWER" == [yY] || "$ANSWER" == [yY][eE][sS] ]]; then
    if gh workflow run release.yml --repo "$REPO" -f version=0.1.0 -f dry_run=true </dev/null; then
        say "Started. Follow it here:"
    else
        problem "GitHub didn't start it. Click Run workflow here, enter 0.1.0 and tick dry_run:"
    fi
else
    say "When you're ready, click Run workflow here, enter 0.1.0 and tick dry_run:"
fi
say "  https://github.com/$REPO/actions/workflows/release.yml"
