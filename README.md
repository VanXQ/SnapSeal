# SnapSeal

<p>
  <strong>English</strong> · <a href="./README.zh-CN.md">简体中文</a>
</p>

A fast, lightweight, 100% offline native macOS screenshot, desktop pinning, full-vector annotation, and local Apple Vision smart-redaction utility built in pure SwiftPM (`Swift 6` + `AppKit` + `CoreImage` + `Vision` + `ScreenCaptureKit` + `ServiceManagement`, zero third-party dependencies, zero Xcode project required).

- **App bundle**: ~2.6 MB signed native binary
- **Idle footprint**: low resident memory, `0.0%` idle CPU, zero background polling
- **Ephemeral Vision worker**: OCR runs inside a dedicated `--vision-worker` child process that auto-reaps after 45 s of inactivity, returning Vision/CoreML memory completely to macOS
- **Privacy**: zero network entitlements, zero telemetry, zero update/donation popups, zero disk persistence unless explicitly saved (`⌘S`)

---

## Features

### 1. Instant Multi-Display HiDPI Capture (`⌥C`)
- Freezes every connected display at native physical resolution via cached `SCDisplay` progressive capture (`ScreenCaptureKit`, 1x/2x/3x mixed-DPI safe, negative secondary-display coordinates supported) with zero window pop-in animation.
- Sub-millisecond window snapping via `CGWindowList` plus asynchronous optional Accessibility sub-element hover (`Tab` cycles window / AX element / full display), GPU `contentsRect` 1:1 pixel loupe (`C` copies `#RRGGBB`), and arrow-key nudging (`1 px` / `⇧ 10 px`).
- **Auto-Copy After Capture** (enabled by default in the menu bar): release to publish a deferred Retina PNG promise immediately (`PasteboardImagePromiseController`) and restore focus to the previous app. Hold **`⌘` on release** (or disable Auto-Copy in the menu bar) to jump straight into the vector editor.

### 2. Snipaste-Grade Desktop Pinning (`⌥V`)
- GPU-backed non-activating floating `NSPanel` visible across all Spaces and full-screen apps without stealing focus.
- Pin a capture selection (`T` / `⌥V`, preserving unflattened vector annotations) or pin clipboard images, text/code snippets, or `#HEX` color cards (`⌥V` outside capture).
- Drag smoothly across mixed-DPI displays with constant logical size; scroll to zoom (`5%–500%`); `⌘/⇧ + scroll` for opacity (`15%–100%`); double-click to collapse (`48×48 pt`); `X` for click-through (recoverable from menu bar); `Esc` to close and `⇧⌘T` to reopen the last 10 closed pins.
- Press **`E`** on any pin to open the full vector editor in place without flattening.

### 3. Full-Vector 9-Tool Annotation Editor (120Hz Layered Canvas)
All annotations live in top-left **Image Pixel Space** inside a single `CanvasDocument` shared by capture editing and pin editing, rendered on a 120Hz layered canvas with cached redaction layers, pure AppKit floating toolbar/HUD, and an infinite Undo/Redo stack (`⌘Z` / `⇧⌘Z`):

| Key | Tool / Action |
| :--- | :--- |
| `1` | Select / Move / Resize handles (`Delete` removes selected item) |
| `2` / `3` | Rectangle / Ellipse (toggle fill) |
| `4` | Bendable quadratic-Bezier Arrow (drag midpoint handle to curve) |
| `5` | Auto-numbering Step Badge (①②③, auto-renumbers on deletion) |
| `6` | Multiply Highlighter (hold `⇧` for straight horizontal line) |
| `7` | Inline Text (IME-ready, `⇧Enter` newline, double-click to edit, optional capsule) |
| `8` | Spotlight / Local Magnifying Loupe (press `8` again to toggle; loupe never leaks redacted pixels) |
| `9` | Redaction Block (`Smart` border-median fill / `Mosaic` / `Blur`) |
| `R` | One-click Smart Redact all detected secrets / toggle uncovered highlights |
| `O` | Local Apple Vision OCR to clipboard (reads composited image on pins) |
| `T` / `⌥V` | Pin selection to desktop with unflattened vector layers |
| `⌘C` / `Enter` | Composite and copy Retina PNG (with high-risk secret guard when enabled) |
| `⌘S` | Composite and save non-overwriting Retina PNG to `~/Desktop/SnapSeal_yyyyMMdd_HHmmss.png` |

### 4. Local Apple Vision OCR & Smart Redaction (`RedactionCore`)
- Runs `VNRecognizeTextRequest` (`.accurate`, `["zh-Hans", "en-US"]`, `usesLanguageCorrection = false`) out-of-process in the auto-reaping `--vision-worker` helper so OCR stays responsive without keeping Vision frameworks resident at idle.
- Substring-level bounding-box localization: redacts only the secret value (e.g., token after `Authorization: Bearer `, or `<username>` inside `/Users/<username>/...`), preserving surrounding labels.
- **3-Tier Rule Engine**:
  - **High-risk credentials** (triggers a 1-line non-modal confirmation bar before copy/save if left unredacted): OpenAI, GitHub, AWS, Google API, Slack, JWT, Bearer tokens, PEM private key headers, key-value credential assignments.
  - **Medium-risk PII**: Email, China Mainland 11-digit mobile, 18-digit GB 11643-1999 checksum-validated ID card, IPv4 (version strings excluded), IPv6, macOS `/Users/<username>/` path segment.
  - **Custom user rules & allowlist** hot-reloaded from `~/.config/snapseal/redact-rules.json` (fail-open on invalid JSON or bad regex, with live diagnostics in **Menu Bar → Redaction Rules & Settings…**).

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

### 5. Native Launch at Login (`SMAppService`) & CLI Flags
- Toggle **Launch at Login** directly from the menu bar via native macOS `SMAppService.mainApp`.
- Also controllable from the command line:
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

# 2. Build Release .app, sign with fixed certificate leaf DR, and install atomically to /Applications/SnapSeal.app
./scripts/build-app.sh --install

# 3. Launch
open /Applications/SnapSeal.app
```

Subsequent rebuilds only need `./scripts/build-app.sh --install` and will not reset your macOS Screen Recording permission.

### Running Tests & Security Checks
```bash
./scripts/check-no-literal-secrets.sh
swift build -c release -Xswiftc -warnings-as-errors
swift test --disable-xctest --enable-swift-testing
```

---

## Architecture

Strictly acyclic SwiftPM module graph (`CanvasModel` and `RedactionCore` have zero UI framework imports and are 100% unit-testable via `swift test`):

```text
SnapSealApp (CarbonHotKeyManager, StatusBarController, LaunchAtLoginManager, PermissionGuideWindow, RedactionSettingsWindow)
  ├── CaptureCore   (Cached SCDisplay progressive capture + CGWindowList / async AX window snapping)
  ├── PinBoard      (PinBoardStore, GPU-backed PinPanel, PinBoardController, ClipboardContentRenderer)
  ├── CanvasRender  (120Hz layered AnnotationCanvasView, RedactionRenderCache, GPU contentsRect Loupe, PasteboardImagePromiseController, pure AppKit FloatingToolbarPanel & HUDToastPanel)
  ├── RedactionCore (RedactionConfigStore, SensitiveTextMatcher, VisionOCRService, auto-reaping VisionWorkerClient / VisionWorkerProtocol)
  └── CanvasModel   (Detached-crop ImageBackingStore, CanvasDocument, 9-tool AnnotationItem, CanvasHitTesting, CanvasUndoStack)
```
