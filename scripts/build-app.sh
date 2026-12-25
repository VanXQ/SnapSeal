#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
APP_NAME="SnapSeal"
BUNDLE_ID="com.vanxq.SnapSeal"
SIGN_IDENTITY="${SNAPSEAL_SIGN_IDENTITY:-SnapSeal Local CodeSign}"
DIST_APP="${ROOT_DIR}/dist/${APP_NAME}.app"
INSTALL_PATH="/Applications/${APP_NAME}.app"
DO_INSTALL=false
ALLOW_ADHOC=false
STAGE_APP=""
BACKUP_APP=""

cleanup() {
    if [[ -n "$BACKUP_APP" && -e "$BACKUP_APP" && ! -e "$INSTALL_PATH" ]]; then
        mv "$BACKUP_APP" "$INSTALL_PATH" || true
    fi
    if [[ -n "$STAGE_APP" && -e "$STAGE_APP" ]]; then
        rm -rf "$STAGE_APP"
    fi
}
trap cleanup EXIT

for arg in "$@"; do
    case "$arg" in
        --install) DO_INSTALL=true ;;
        --adhoc) ALLOW_ADHOC=true ;;
        *)
            echo "Unknown option: $arg" >&2
            echo "Usage: $0 [--install] [--adhoc]" >&2
            exit 1
            ;;
    esac
done

if [[ "$ALLOW_ADHOC" == true && "$DO_INSTALL" == true ]]; then
    echo "Error: --adhoc cannot be combined with --install (ad-hoc builds reset TCC Screen Recording permissions for ${INSTALL_PATH})." >&2
    echo "Run ./scripts/setup-signing.sh once, then run $0 --install." >&2
    exit 1
fi

cd "$ROOT_DIR"
swift build -c release
BIN_PATH="$(swift build -c release --show-bin-path)/${APP_NAME}"

if [[ ! -x "$BIN_PATH" ]]; then
    echo "Release binary not found at $BIN_PATH" >&2
    exit 1
fi

rm -rf "$DIST_APP"
mkdir -p "${DIST_APP}/Contents/MacOS" "${DIST_APP}/Contents/Resources"
cp "$BIN_PATH" "${DIST_APP}/Contents/MacOS/${APP_NAME}"
cp "${ROOT_DIR}/packaging/Info.plist" "${DIST_APP}/Contents/Info.plist"
xattr -cr "$DIST_APP"

IDENTITIES_OUTPUT="$(security find-identity -v -p codesigning)"
MATCHING_HASHES=()
while IFS= read -r line; do
    if [[ "$line" =~ ^[[:space:]]*[0-9]+\)[[:space:]]+([0-9A-Fa-f]{40})[[:space:]]+\"([^\"]+)\"([[:space:]]|$) ]]; then
        if [[ "${BASH_REMATCH[2]}" == "$SIGN_IDENTITY" ]]; then
            MATCHING_HASHES+=("${BASH_REMATCH[1]}")
        fi
    fi
done <<< "$IDENTITIES_OUTPUT"

if (( ${#MATCHING_HASHES[@]} > 1 )); then
    echo "Error: Multiple valid code signing identities match '${SIGN_IDENTITY}' (${#MATCHING_HASHES[@]} found):" >&2
    for hash in "${MATCHING_HASHES[@]}"; do
        echo "  - ${hash}" >&2
    done
    echo "Remove duplicate '${SIGN_IDENTITY}' certificates in Keychain Access and retry." >&2
    exit 1
elif (( ${#MATCHING_HASHES[@]} == 1 )); then
    CERT_HASH="${MATCHING_HASHES[0]}"
    # Pin Designated Requirement to Bundle ID + exact leaf certificate SHA-1 hash
    # (matching codesign's native self-signed DR). Do NOT include `anchor trusted`:
    # Screen Recording TCC is evaluated by system `tccd` (root), which does not read
    # user login.keychain-db trust settings and would reject `anchor trusted` even after granting.
    REQ="=designated => identifier \"${BUNDLE_ID}\" and certificate leaf = H\"${CERT_HASH}\""
    codesign --force --sign "$CERT_HASH" \
        --identifier "$BUNDLE_ID" \
        --entitlements "${ROOT_DIR}/packaging/SnapSeal.entitlements" \
        --requirements "$REQ" \
        "$DIST_APP"
elif [[ "$ALLOW_ADHOC" == true ]]; then
    echo "Warning: '${SIGN_IDENTITY}' not found; using ad-hoc signature (--adhoc). TCC permissions will reset on rebuild." >&2
    codesign --force --sign - \
        --identifier "$BUNDLE_ID" \
        --entitlements "${ROOT_DIR}/packaging/SnapSeal.entitlements" \
        "$DIST_APP"
else
    echo "Error: Signing identity '${SIGN_IDENTITY}' not found." >&2
    echo "Run ./scripts/setup-signing.sh once (or pass --adhoc for a temporary smoke build)." >&2
    exit 1
fi

codesign --verify --deep --strict --verbose=2 "$DIST_APP"
ACTUAL_DR="$(codesign -d -r - "$DIST_APP" 2>&1)"
if [[ "$ACTUAL_DR" == *"anchor trusted"* ]]; then
    echo "Error: Designated Requirement must not contain 'anchor trusted' for login-keychain self-signed certs (root tccd rejects it)." >&2
    exit 1
fi
echo "Bundle size: $(du -sh "$DIST_APP" | awk '{print $1}')"

if [[ "$DO_INSTALL" == true ]]; then
    STAGE_APP="/Applications/.${APP_NAME}.app.staging.$$"
    rm -rf "$STAGE_APP"
    ditto "$DIST_APP" "$STAGE_APP"

    if [[ -e "$INSTALL_PATH" ]]; then
        BACKUP_APP="/Applications/.${APP_NAME}.app.backup.$$"
        rm -rf "$BACKUP_APP"
        mv "$INSTALL_PATH" "$BACKUP_APP"
    fi

    if ! mv "$STAGE_APP" "$INSTALL_PATH"; then
        echo "Error: Failed to install staged bundle to ${INSTALL_PATH}; restoring previous installation." >&2
        if [[ -n "$BACKUP_APP" && -e "$BACKUP_APP" && ! -e "$INSTALL_PATH" ]]; then
            mv "$BACKUP_APP" "$INSTALL_PATH" || true
        fi
        exit 1
    fi

    if [[ -n "$BACKUP_APP" && -e "$BACKUP_APP" ]]; then
        rm -rf "$BACKUP_APP"
    fi
    echo "Installed safely to ${INSTALL_PATH}"
fi
