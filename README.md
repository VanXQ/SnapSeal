# SnapSeal

<p>
  <strong>English</strong> · <a href="./README.zh-CN.md">简体中文</a>
</p>

A fast, lightweight, 100% offline native macOS screenshot, desktop pinning, full-vector annotation, and local Apple Vision smart-redaction utility built in pure SwiftPM (`Swift 6` + `AppKit` + `Accelerate/vImage` + `Vision` + `ScreenCaptureKit` + `ServiceManagement`, zero third-party dependencies, zero `CoreImage`, zero `SwiftUI`, zero Xcode project required).

- **App bundle**: `~2.3 MB` signed native `.app` (`233 KB` resident host + `1.5 MB` ephemeral session helper + `544 KB` ephemeral Vision worker)
- **Zero-drift pure-background host**: `~12 MB` steady-state RAM, `0.0%` idle CPU, zero Dock icon, zero menu bar icon, zero background polling; re-open `SnapSeal.app` via Spotlight or Finder anytime to show the unified Settings window
- **Three-binary process isolation**: heavy capture/editing/pinning (`SnapSealSession`) and offline OCR (`SnapSealVisionWorker`) run in dedicated helpers that auto-reap after 45 s of inactivity, returning 100% of peak memory and system framework caches to macOS
- **Privacy & fail-closed security**: zero network entitlements, zero telemetry, zero disk persistence by default (closed-pin history uses bounded compressed in-memory storage, max 10 entries / 32 MiB; files are only written when you explicitly press `⌘S`), and fail-closed redaction compositing that blocks copy/save/OCR rather than ever falling back to unredacted pixels

---

## Features

### 1. Instant Multi-Display HiDPI Capture (`⌥C`)
- Freezes every connected display at native physical resolution via TTL-cached `SCDisplay` progressive capture (`ScreenCaptureKit`, 60 s idle cache expiry, 1x/2x/3x mixed-DPI safe, negative secondary-display coordinates supported) with zero window pop-in animation.
- Sub-millisecond window snapping via `CGWindowList` plus asynchronous optional Accessibility sub-element hover (`Tab` cycles window / AX element / full display), GPU `contentsRect` 1:1 pixel loupe (`C` copies `#RRGGBB`), and arrow-key nudging (`1 px` / `⇧ 10 px`).
- **Auto-Copy After Capture** (enabled by default in **SnapSeal Settings**): release to publish a deferred Retina PNG promise immediately (`PasteboardImagePromiseController`, releasing raw RGBA backing bytes right after PNG encode and committing concrete PNG bytes cleanly to the pasteboard) and restore focus to the previous app. Hold **`⌘` on release** (or disable Auto-Copy in Settings) to jump straight into the vector editor.

### 2. Snipaste-Grade Desktop Pinning (`⌥V`)
- GPU-backed non-activating floating `NSPanel` visible across all Spaces and full-screen apps without stealing focus.
- Pin a capture selection (`T` / `⌥V`, preserving unflattened vector annotations) or pin clipboard images, text/code snippets, or `#HEX` color cards (`⌥V` outside capture).
- Drag smoothly across mixed-DPI displays with constant logical size; trackpad two-finger pinch, two-finger scroll, or mouse wheel to zoom around the cursor (`5%–500%` with a transient zoom badge; smart-magnify two-finger double-tap or `0`/`⌘0` resets to `100%`); `⌘/⇧ + scroll` for opacity (`15%–100%`); double-click to collapse (`48×48 pt`); `X` for click-through (recoverable from Settings); `Esc` to close into bounded compressed in-memory history (last 10 closed pins / 32 MiB cap, zero temp files on disk, restorable from Settings).
- Press **`E`** on any pin to open the full vector editor in place without flattening.

### 3. Full-Vector 9-Tool Annotation Editor (120Hz Layered Canvas)
All annotations live in top-left **Image Pixel Space** inside a single `CanvasDocument` shared by capture editing and pin editing, rendered on a 120Hz layered canvas with cached CPU/`vImage` redaction layers, pure AppKit floating toolbar/HUD, fail-closed compositing, and an infinite Undo/Redo stack (`⌘Z` / `⇧⌘Z`):

| Key | Tool / Action |
| :--- | :--- |
| `1` | Select / Move / Resize handles (`Delete` removes selected item) |
| `2` / `3` | Rectangle / Ellipse (toggle fill) |
| `4` | Bendable quadratic-Bezier Arrow (drag midpoint handle to curve) |
| `5` | Auto-numbering Step Badge (①②③, auto-renumbers on deletion) |
| `6` | Multiply Highlighter (hold `⇧` for straight horizontal line) |
| `7` | Inline Text (IME-ready, `⇧Enter` newline, double-click to edit, optional capsule) |
| `8` | Spotlight / Local Magnifying Loupe (press `8` again to toggle; loupe never leaks redacted pixels) |
| `9` | Redaction Block (`Smart` border-median fill / CPU `Mosaic` / `Accelerate/vImage` `Blur`) |
| `R` | One-click Smart Redact all detected secrets / toggle uncovered highlights |
| `O` | Local Apple Vision OCR to clipboard (reads composited image on pins; blocked if compositing fails) |
| `T` / `⌥V` | Pin selection to desktop with unflattened vector layers |
| `⌘C` / `Enter` | Composite and copy Retina PNG (with high-risk secret guard when enabled; fails closed on compositing error) |
| `⌘S` | Composite and save non-overwriting Retina PNG to `~/Desktop/SnapSeal_yyyyMMdd_HHmmss.png` |

### 4. Local Apple Vision OCR & Smart Redaction (`RedactionCore` + `VisionEngine`)
- Runs `VNRecognizeTextRequest` (`.accurate`, `["zh-Hans", "en-US"]`, `usesLanguageCorrection = false`) out-of-process in the standalone `Contents/Helpers/SnapSealVisionWorker` binary (zero `AppKit` / `ScreenCaptureKit`), auto-reaping after 45 s of inactivity so neither the Host nor Session binary links `Vision.framework`.
- Substring-level bounding-box localization: redacts only the secret value (e.g., token after `Authorization: Bearer `, or `<username>` inside `/Users/<username>/...`), preserving surrounding labels.
- **Fail-closed redaction export**: if offscreen graphics context creation, any redaction filter (`smartFill` / `pixelate` / `blur`), or final image generation fails, SnapSeal throws `CanvasCompositorError`, blocks clipboard/file/OCR output, and alerts the user instead of returning unredacted pixels.
- **3-Tier Rule Engine**:
  - **High-risk credentials** (triggers a 1-line non-modal confirmation bar before copy/save if left unredacted): OpenAI, GitHub, AWS, Google API, Slack, JWT, Bearer tokens, PEM private key headers, key-value credential assignments.
  - **Medium-risk PII**: Email, China Mainland 11-digit mobile, 18-digit GB 11643-1999 checksum-validated ID card, IPv4 (version strings excluded), IPv6, macOS `/Users/<username>/` path segment.
  - **Custom user rules & allowlist** hot-reloaded from `~/.config/snapseal/redact-rules.json` (fail-open on invalid JSON or bad regex, with live diagnostics in **SnapSeal Settings**).

#### Custom Rules Schema (`~/.config/snapseal/redact-rules.json`)
```json
{
  "version": 1,
  "defaultStyle": "smartFill",
  "enableHighRiskCopyGuard": true,
  "allowlist": ["127.0.0.1", "localhost", "example.com"],
  "customRules": [
    {
      "id": "home-nas",
      "label": "Home Device",
      "pattern": "\\bmy-nas\\.tail[a-z0-9]+\\.ts\\.net\\b",
      "severity": "medium",
      "isRegex": true
    },
    {
      "id": "custom-word",
      "label": "Custom Keyword",
      "pattern": "ConfidentialProject",
      "severity": "medium",
      "isRegex": false
    }
  ]
}
```

### 5. Unified Settings, Native Launch at Login (`SMAppService`) & CLI Flags
- Cold launch runs silently in the background (`LSUIElement = true`, zero menu bar icon). Re-open `SnapSeal.app` via Spotlight, Finder, or `open -a SnapSeal` (or launch with `--settings`) to open the on-demand **SnapSeal Settings** window (`Auto-Copy`, `Launch at Login`, Screen Recording permission status, `Reopen Last Closed Pin`, `Restore Click-Through Pins`, Smart Redaction rules/diagnostics, and `Quit SnapSeal`; destroyed immediately on close).
- Launch at Login is also controllable from the command line:
```bash
/Applications/SnapSeal.app/Contents/MacOS/SnapSeal --launch-at-login-status
/Applications/SnapSeal.app/Contents/MacOS/SnapSeal --enable-launch-at-login
/Applications/SnapSeal.app/Contents/MacOS/SnapSeal --disable-launch-at-login
```

---

## Build, Local Signing & Installation

**Requirements**: macOS 14.0+ (Apple Silicon / Intel) and Swift 6 Command Line Tools (`xcode-select --install`). No Xcode IDE needed.

```bash
# 1. One-time local self-signed code-signing identity (preserves Screen Recording TCC grant across rebuilds)
./scripts/setup-signing.sh

# 2. Build Release .app (-dead_strip + strip -x), sign inner helpers & outer bundle with fixed leaf cert DR,
#    verify architecture/security gates, and install atomically to /Applications/SnapSeal.app
./scripts/build-app.sh --install

# 3. Launch (runs silently in background; re-open anytime to show Settings)
open /Applications/SnapSeal.app
```

Subsequent rebuilds only need `./scripts/build-app.sh --install` and will not reset your macOS Screen Recording permission.

### Running Tests & Shift-Left Gates
```bash
./scripts/check-no-literal-secrets.sh
swift test -Xswiftc -warnings-as-errors --disable-xctest --enable-swift-testing
./scripts/build-app.sh
./scripts/verify-architecture.sh dist/SnapSeal.app
```

---

## Architecture

Three-binary process isolation over a strictly acyclic SwiftPM module graph (`CanvasModel`, `SessionIPC`, and `RedactionCore` have zero UI framework imports and are 100% unit-testable via `swift test`):

```text
Contents/MacOS/SnapSeal (Thin Pure-Background Host — CarbonHotKeyManager, LaunchAtLoginManager, AppDelegate)
  └── SessionIPC      (Framed POSIX-pipe IPC, sequenced two-phase idle handshake, SessionHostController)

Contents/Helpers/SnapSealSession (Ephemeral UI/Capture/Pin Session — auto-reaps after 45 s idle)
  ├── SessionIPC
  ├── CaptureCore     (TTL-cached SCDisplay progressive capture + CGWindowList / async AX window snapping)
  ├── PinBoard        (Bounded in-memory PinBoardStore, GPU-backed PinPanel, PinBoardController, PasteboardImagePromiseController, opt-in ClosedPinArchiveStore)
  ├── CanvasRender    (Fail-closed CPU/vImage CanvasCompositor, 120Hz AnnotationCanvasView, RedactionRenderCache, GPU contentsRect Loupe, pure AppKit FloatingToolbarPanel & HUDToastPanel)
  ├── RedactionCore   (RedactionConfigStore, SensitiveTextMatcher, VisionOCRService, VisionWorkerClient)
  └── CanvasModel     (Detached-crop ImageBackingStore, Codable CanvasDocument, 9-tool AnnotationItem, CanvasHitTesting, CanvasUndoStack)

Contents/Helpers/SnapSealVisionWorker (Standalone Offline OCR Worker — zero AppKit/ScreenCaptureKit, auto-reaps after 45 s idle)
  └── VisionEngine    (VisionInProcessBackend, VisionWorkerServer)
        └── RedactionCore / CanvasModel
```
