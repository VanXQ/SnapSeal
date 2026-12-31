#!/usr/bin/env bash
set -euo pipefail

APP_BUNDLE="${1:?Usage: $0 <path-to-SnapSeal.app>}"
ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"

MAIN_BIN="${APP_BUNDLE}/Contents/MacOS/SnapSeal"
SESSION_BIN="${APP_BUNDLE}/Contents/Helpers/SnapSealSession"
VISION_BIN="${APP_BUNDLE}/Contents/Helpers/SnapSealVisionWorker"

# 1.3 MiB hard ceiling for main resident host binary
MAX_MAIN_BYTES=$((13 * 1024 * 1024 / 10))

fail() {
    echo "ARCHITECTURE GATE FAILED: $*" >&2
    exit 1
}

for bin in "$MAIN_BIN" "$SESSION_BIN" "$VISION_BIN"; do
    [[ -x "$bin" ]] || fail "Missing executable: $bin"
done

check_forbidden_libs() {
    local label="$1"
    local bin="$2"
    shift 2
    local otool_out
    otool_out="$(otool -L "$bin")" || fail "otool -L failed on ${label} (${bin})"
    for pattern in "$@"; do
        if grep -Eq "$pattern" <<< "$otool_out"; then
            echo "$otool_out" >&2
            fail "${label} (${bin}) links forbidden library matching /${pattern}/"
        fi
    done
}

# 1. Framework linkage gates (strict three-binary isolation)
check_forbidden_libs "SnapSeal (Thin Host)" "$MAIN_BIN" \
    "CoreImage\.framework" \
    "Vision\.framework" \
    "libswiftVision" \
    "ScreenCaptureKit\.framework" \
    "SwiftUI\.framework" \
    "AttributeGraph\.framework" \
    "Accelerate\.framework"

check_forbidden_libs "SnapSealSession" "$SESSION_BIN" \
    "CoreImage\.framework" \
    "Vision\.framework" \
    "libswiftVision" \
    "SwiftUI\.framework" \
    "AttributeGraph\.framework"

check_forbidden_libs "SnapSealVisionWorker" "$VISION_BIN" \
    "AppKit\.framework" \
    "CoreImage\.framework" \
    "ScreenCaptureKit\.framework" \
    "SwiftUI\.framework" \
    "AttributeGraph\.framework"

# 2. Zero CoreImage / Vision symbol references in Host & Session; zero NSStatusBar/NSStatusItem in pure-background Host.
# Capture `nm -u` exit code explicitly so a failing `nm` invocation can never produce a false green.
for bin in "$MAIN_BIN" "$SESSION_BIN"; do
    nm_out="$(nm -u "$bin")" || fail "nm -u failed on ${bin}"
    if grep -Eq "CIContext|CIImage|CIFilter|VNRecognizeTextRequest|VNImageRequestHandler" <<< "$nm_out"; then
        fail "${bin} references forbidden CoreImage/Vision symbols"
    fi
done

main_nm_out="$(nm -u "$MAIN_BIN")" || fail "nm -u failed on ${MAIN_BIN}"
if grep -Eq "NSStatusBar|NSStatusItem" <<< "$main_nm_out"; then
    fail "${MAIN_BIN} must remain pure-background (references forbidden NSStatusBar/NSStatusItem symbols)"
fi

# 3. Main resident binary size gate (<= 1.3 MiB)
MAIN_BYTES="$(stat -f%z "$MAIN_BIN")"
if (( MAIN_BYTES > MAX_MAIN_BYTES )); then
    fail "Main binary ${MAIN_BIN} is ${MAIN_BYTES} bytes (exceeds ${MAX_MAIN_BYTES} byte limit)"
fi

# 4. Code signature & Designated Requirement gates across all 3 binaries
codesign --verify --deep --strict "$APP_BUNDLE" >/dev/null 2>&1 || fail "codesign --verify --deep --strict failed"

verify_designated_requirement() {
    local target="$1"
    local expected_id="$2"
    local dr_out
    dr_out="$(codesign -d -r - "$target" 2>&1)" || fail "codesign -d -r - failed for ${target}: ${dr_out}"
    if [[ "$dr_out" == *"anchor trusted"* ]]; then
        fail "${target} Designated Requirement must not contain 'anchor trusted' (root tccd rejects login-keychain self-signed trust)"
    fi
    if [[ "$dr_out" != *"identifier \"${expected_id}\""* ]]; then
        fail "${target} Designated Requirement missing identifier \"${expected_id}\": ${dr_out}"
    fi
    if [[ ! "$dr_out" =~ certificate[[:space:]]leaf[[:space:]]=[[:space:]]H\"([0-9A-Fa-f]{40})\" ]]; then
        fail "${target} Designated Requirement missing pinned leaf certificate hash: ${dr_out}"
    fi
    local leaf_hash="${BASH_REMATCH[1]}"
    if [[ -z "${EXPECTED_LEAF_HASH:-}" ]]; then
        EXPECTED_LEAF_HASH="$leaf_hash"
    elif [[ "$leaf_hash" != "$EXPECTED_LEAF_HASH" ]]; then
        fail "${target} leaf certificate hash (${leaf_hash}) does not match outer bundle (${EXPECTED_LEAF_HASH})"
    fi
}

EXPECTED_LEAF_HASH=""
verify_designated_requirement "$APP_BUNDLE" "com.vanxq.SnapSeal"
verify_designated_requirement "$SESSION_BIN" "com.vanxq.SnapSeal.session"
verify_designated_requirement "$VISION_BIN" "com.vanxq.SnapSeal.vision-worker"

# 5. Shift-Left no-literal-secrets gate
"${ROOT_DIR}/scripts/check-no-literal-secrets.sh"

SESSION_BYTES="$(stat -f%z "$SESSION_BIN")"
VISION_BYTES="$(stat -f%z "$VISION_BIN")"
printf "ARCHITECTURE GATES PASSED: Host=%d KB | Session=%d KB | VisionWorker=%d KB | Bundle=%s\n" \
    $((MAIN_BYTES / 1024)) \
    $((SESSION_BYTES / 1024)) \
    $((VISION_BYTES / 1024)) \
    "$(du -sh "$APP_BUNDLE" | awk '{print $1}')"
