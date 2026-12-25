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

if security find-identity -v -p codesigning | grep -Fq "\"${SIGN_IDENTITY}\""; then
    # Pin Designated Requirement to Bundle ID + certificate CN so rebuilds never reset TCC Screen Recording permission.
    REQ="=designated => identifier \"${BUNDLE_ID}\" and certificate leaf[subject.CN] = \"${SIGN_IDENTITY}\""
    codesign --force --sign "$SIGN_IDENTITY" \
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
echo "Bundle size: $(du -sh "$DIST_APP" | awk '{print $1}')"

if [[ "$DO_INSTALL" == true ]]; then
    STAGE_APP="/Applications/.${APP_NAME}.app.staging.$$"
    rm -rf "$STAGE_APP"
    ditto "$DIST_APP" "$STAGE_APP"
    rm -rf "$INSTALL_PATH"
    mv "$STAGE_APP" "$INSTALL_PATH"
    echo "Installed atomically to ${INSTALL_PATH}"
fi
