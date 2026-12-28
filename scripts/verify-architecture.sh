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
    otool_out="$(otool -L "$bin")"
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

# 2. Zero CoreImage / Vision symbol references in Host & Session; zero NSStatusBar/NSStatusItem in pure-background Host
for bin in "$MAIN_BIN" "$SESSION_BIN"; do
    if nm -u "$bin" 2>/dev/null | grep -Eq "CIContext|CIImage|CIFilter|VNRecognizeTextRequest|VNImageRequestHandler"; then
        fail "${bin} references forbidden CoreImage/Vision symbols"
    fi
done

if nm -u "$MAIN_BIN" 2>/dev/null | grep -Eq "NSStatusBar|NSStatusItem"; then
    fail "${MAIN_BIN} must remain pure-background (references forbidden NSStatusBar/NSStatusItem symbols)"
fi

# 3. Main resident binary size gate (<= 1.3 MiB)
MAIN_BYTES="$(stat -f%z "$MAIN_BIN")"
if (( MAIN_BYTES > MAX_MAIN_BYTES )); then
    fail "Main binary ${MAIN_BIN} is ${MAIN_BYTES} bytes (exceeds ${MAX_MAIN_BYTES} byte limit)"
fi

# 4. Code signature & Designated Requirement gates
codesign --verify --deep --strict "$APP_BUNDLE" >/dev/null 2>&1 || fail "codesign --verify --deep --strict failed"

for target in "$APP_BUNDLE" "$SESSION_BIN" "$VISION_BIN"; do
    DR_OUT="$(codesign -d -r - "$target" 2>&1)"
    if [[ "$DR_OUT" == *"anchor trusted"* ]]; then
        fail "${target} Designated Requirement must not contain 'anchor trusted' (root tccd rejects login-keychain self-signed trust)"
    fi
done

OUTER_DR="$(codesign -d -r - "$APP_BUNDLE" 2>&1)"
if [[ "$OUTER_DR" != *'identifier "com.vanxq.SnapSeal"'* ]]; then
    fail "Outer bundle Designated Requirement missing identifier \"com.vanxq.SnapSeal\": ${OUTER_DR}"
fi

# 5. Shift-Left no-literal-secrets gate
"${ROOT_DIR}/scripts/check-no-literal-secrets.sh"

SESSION_BYTES="$(stat -f%z "$SESSION_BIN")"
VISION_BYTES="$(stat -f%z "$VISION_BIN")"
printf "ARCHITECTURE GATES PASSED: Host=%d KB | Session=%d KB | VisionWorker=%d KB | Bundle=%s\n" \
    $((MAIN_BYTES / 1024)) \
    $((SESSION_BYTES / 1024)) \
    $((VISION_BYTES / 1024)) \
    "$(du -sh "$APP_BUNDLE" | awk '{print $1}')"
