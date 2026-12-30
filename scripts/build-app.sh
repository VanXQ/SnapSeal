#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
APP_NAME="SnapSeal"
SESSION_NAME="SnapSealSession"
VISION_WORKER_NAME="SnapSealVisionWorker"
BUNDLE_ID="com.vanxq.SnapSeal"
SESSION_BUNDLE_ID="${BUNDLE_ID}.session"
VISION_BUNDLE_ID="${BUNDLE_ID}.vision-worker"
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

GIT_DESC="$(git describe --always --dirty --abbrev=8)"
if [[ -z "$GIT_DESC" ]]; then
    echo "Error: Failed to determine GIT_DESC via git describe." >&2
    exit 1
fi

BUILD_FLAGS=(
    -c release
    -Xswiftc -warnings-as-errors
    -Xcc "-DGIT_DESC=\"${GIT_DESC}\""
    -Xlinker -dead_strip
)
swift build "${BUILD_FLAGS[@]}" --product "$APP_NAME"
swift build "${BUILD_FLAGS[@]}" --product "$SESSION_NAME"
swift build "${BUILD_FLAGS[@]}" --product "$VISION_WORKER_NAME"

BIN_DIR="$(swift build "${BUILD_FLAGS[@]}" --show-bin-path)"
HOST_BIN="${BIN_DIR}/${APP_NAME}"
SESSION_BIN="${BIN_DIR}/${SESSION_NAME}"
VISION_BIN="${BIN_DIR}/${VISION_WORKER_NAME}"

for bin in "$HOST_BIN" "$SESSION_BIN" "$VISION_BIN"; do
    if [[ ! -x "$bin" ]]; then
        echo "Release binary not found at $bin" >&2
        exit 1
    fi
done

rm -rf "$DIST_APP"
mkdir -p "${DIST_APP}/Contents/MacOS" "${DIST_APP}/Contents/Helpers" "${DIST_APP}/Contents/Resources"
cp "$HOST_BIN" "${DIST_APP}/Contents/MacOS/${APP_NAME}"
cp "$SESSION_BIN" "${DIST_APP}/Contents/Helpers/${SESSION_NAME}"
cp "$VISION_BIN" "${DIST_APP}/Contents/Helpers/${VISION_WORKER_NAME}"
cp "${ROOT_DIR}/packaging/Info.plist" "${DIST_APP}/Contents/Info.plist"

# Strip local/non-global symbols from all 3 binaries before signing to minimize bundle & __LINKEDIT size.
strip -x "${DIST_APP}/Contents/MacOS/${APP_NAME}"
strip -x "${DIST_APP}/Contents/Helpers/${SESSION_NAME}"
strip -x "${DIST_APP}/Contents/Helpers/${VISION_WORKER_NAME}"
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

sign_target() {
    local target_path="$1"
    local target_id="$2"
    local sign_identity="$3"
    local custom_req="$4"

    if [[ -n "$custom_req" ]]; then
        codesign --force --sign "$sign_identity" \
            --identifier "$target_id" \
            --entitlements "${ROOT_DIR}/packaging/SnapSeal.entitlements" \
            --requirements "$custom_req" \
            "$target_path"
    else
        codesign --force --sign "$sign_identity" \
            --identifier "$target_id" \
            --entitlements "${ROOT_DIR}/packaging/SnapSeal.entitlements" \
            "$target_path"
    fi
}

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
    SESSION_REQ="=designated => identifier \"${SESSION_BUNDLE_ID}\" and certificate leaf = H\"${CERT_HASH}\""
    VISION_REQ="=designated => identifier \"${VISION_BUNDLE_ID}\" and certificate leaf = H\"${CERT_HASH}\""
    APP_REQ="=designated => identifier \"${BUNDLE_ID}\" and certificate leaf = H\"${CERT_HASH}\""

    # Sign inner helpers first, then outer .app bundle.
    sign_target "${DIST_APP}/Contents/Helpers/${VISION_WORKER_NAME}" "$VISION_BUNDLE_ID" "$CERT_HASH" "$VISION_REQ"
    sign_target "${DIST_APP}/Contents/Helpers/${SESSION_NAME}" "$SESSION_BUNDLE_ID" "$CERT_HASH" "$SESSION_REQ"
    sign_target "$DIST_APP" "$BUNDLE_ID" "$CERT_HASH" "$APP_REQ"
elif [[ "$ALLOW_ADHOC" == true ]]; then
    echo "Warning: '${SIGN_IDENTITY}' not found; using ad-hoc signature (--adhoc). TCC permissions will reset on rebuild." >&2
    sign_target "${DIST_APP}/Contents/Helpers/${VISION_WORKER_NAME}" "$VISION_BUNDLE_ID" "-" ""
    sign_target "${DIST_APP}/Contents/Helpers/${SESSION_NAME}" "$SESSION_BUNDLE_ID" "-" ""
    sign_target "$DIST_APP" "$BUNDLE_ID" "-" ""
else
    echo "Error: Signing identity '${SIGN_IDENTITY}' not found." >&2
    echo "Run ./scripts/setup-signing.sh once (or pass --adhoc for a temporary smoke build)." >&2
    exit 1
fi

codesign --verify --deep --strict --verbose=2 "$DIST_APP"
"${ROOT_DIR}/scripts/verify-architecture.sh" "$DIST_APP"
BUILT_VERSION="$("${DIST_APP}/Contents/MacOS/${APP_NAME}" --version)"
if [[ "$BUILT_VERSION" != "$GIT_DESC" ]]; then
    echo "Error: Built binary --version mismatch (got '${BUILT_VERSION}', expected '${GIT_DESC}')." >&2
    exit 1
fi
echo "Version: ${BUILT_VERSION}"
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
