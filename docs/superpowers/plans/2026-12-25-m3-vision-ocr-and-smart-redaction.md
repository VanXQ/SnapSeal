# SnapSeal M3: Local Apple Vision OCR & Smart Redaction Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Deliver Milestone 3 of SnapSeal — a 100% offline Apple Vision OCR and substring-level sensitive information redaction engine (`RedactionCore`), 3-tier built-in secret/PII rules with fail-open hot-reloaded user JSON configuration (`~/.config/snapseal/redact-rules.json`), silent background scanning in selection and pin editing (`🔒 N` badge + `R` one-click vector redaction + highlight toggle), `O` local OCR text extraction with lightweight HUD toast, a 1-line non-modal high-risk credential confirmation bar before copy/save, and a lightweight Redaction Rules & Settings window.

**Architecture:** Extends the strict acyclic SwiftPM DAG (`CanvasModel` ← `RedactionCore` ← `CanvasRender` ← `PinBoard` ← `SnapSealApp`). `RedactionCore` has zero AppKit/UI dependencies so rule matching, fail-open JSON loading, Vision coordinate conversion, and end-to-end synthetic-image OCR redaction are 100% verifiable via `swift test`. `RedactionCandidate` lives inside the value-type `CanvasDocument` (single source of truth), kept synchronized across `CanvasUndoStack` snapshots so undo/redo never drops scan results and pinning never loses scanned candidates.

**Tech Stack:** Swift 6.0 language mode (Swift 6.4.4 CommandLineTools, macOS 14.0+, arm64), SwiftPM, `Vision` (`VNRecognizeTextRequest`, `usesLanguageCorrection = false`), AppKit, SwiftUI (floating toolbar badge & non-modal guard bar), CoreGraphics, Swift Testing (`import Testing`, `swift test --disable-xctest --enable-swift-testing`).

---

## File Map (M3 Scope)

```text
SnapSeal/
├── Package.swift                                        (add RedactionCore library & RedactionCoreTests; wire into CanvasRender, PinBoard, SnapSealApp)
├── Sources/
│   ├── CanvasModel/
│   │   ├── AnnotationTypes.swift                        (add Codable conformance to RedactionStyle & RedactionSeverity)
│   │   ├── CanvasDocument.swift                         (full RedactionCandidate model, exact 2D coverageRatio, uncovered queries, applyRedactionCandidates)
│   │   └── CanvasUndoStack.swift                        (updateRedactionCandidates(_:) keeping candidates synced across undo/redo snapshots)
│   ├── RedactionCore/
│   │   ├── RedactionConfig.swift                        (Codable JSON schema, CustomRedactionRule, built-in allowlist, fail-open parser with warnings)
│   │   ├── RedactionConfigStore.swift                   (hot-reloading loader/saver for ~/.config/snapseal/redact-rules.json)
│   │   ├── SensitiveTextMatcher.swift                   (3-tier High/Medium/User rule engine, GB 11643-1999 ID checksum, allowlist, overlap dedup)
│   │   └── VisionOCRService.swift                       (offline Vision OCR extraction, substring bounding-box bridge to top-left Image Pixel Space)
│   ├── CanvasRender/
│   │   ├── HUDToastPanel.swift                          (non-activating lightweight auto-dismissing toast for OCR/HEX/redaction feedback)
│   │   ├── FloatingToolbarPanel.swift                   (🔒 N smart-redact badge button, O OCR button, 1-line non-modal HighRiskGuardPrompt bar)
│   │   ├── AnnotationCanvasView.swift                   (background Vision scan, R one-click redact / highlight toggle, O OCR, high-risk copy/save guard)
│   │   ├── CaptureOverlayView.swift                     (O OCR shortcut in selection/hover, forward OCR & toast notifications to coordinator)
│   │   └── CaptureSessionCoordinator.swift              (delegate forwarding for OCR text & HUD toast)
│   ├── PinBoard/
│   │   ├── PinPanel.swift                               (O key & context menu OCR, forward OCR/toast/config-aware redaction during pin E editing)
│   │   └── PinBoardController.swift                     (OCR extraction on composited pin bitmap, copy text to pasteboard + HUD toast)
│   └── SnapSealApp/
│       ├── RedactionSettingsWindow.swift                (lightweight native settings & JSON rule diagnostics window, created lazily)
│       ├── StatusBarController.swift                    (Redaction Rules & Settings menu item + High-Risk Copy Guard toggle)
│       └── AppDelegate.swift                            (wire HUDToastPanel, OCR copy, RedactionSettingsWindow, hot-reloaded RedactionConfigStore)
└── Tests/
    ├── CanvasModelTests/
    │   └── RedactionCandidateTests.swift
    ├── RedactionCoreTests/
    │   ├── RedactionConfigTests.swift
    │   ├── SensitiveTextMatcherTests.swift
    │   └── VisionOCRServiceTests.swift
    ├── CanvasRenderTests/
    │   └── SmartRedactionInteractionTests.swift
    └── PinBoardTests/
        └── PinOCRAndRedactionTests.swift
```

---

### Task 1: `CanvasModel` — Rich `RedactionCandidate`, Exact 2D Coverage Math & `CanvasUndoStack` Candidate Sync

**Files:**
- Modify: `Sources/CanvasModel/AnnotationTypes.swift`
- Modify: `Sources/CanvasModel/CanvasDocument.swift`
- Modify: `Sources/CanvasModel/CanvasUndoStack.swift`
- Create: `Tests/CanvasModelTests/RedactionCandidateTests.swift`

- [ ] **Step 1: Write failing tests in `Tests/CanvasModelTests/RedactionCandidateTests.swift`**

Cover:
1. `RedactionCandidate` stores `id`, `ruleID`, `label`, `matchedText`, `pixelRect`, and `severity`, and compares equatably.
2. `RedactionStyle` and `RedactionSeverity` encode/decode JSON string raw values cleanly (`smartFill`, `pixelate`, `blur`; `high`, `medium`, `user`).
3. `CanvasDocument.coverageRatio(of:)` computes exact 2D union coverage ratio against `.redaction` items only (ignoring `.rectangle`, `.highlighter`, etc.):
   - 0% when no redaction intersects.
   - 50% when half is covered (`isCandidateCovered == false` for 0.60 threshold).
   - 80% when two non-overlapping redaction rects each cover 40% (`isCandidateCovered == true`).
   - 60% (NOT 100%) when two overlapping redaction rects each cover 50% with 40% overlap (exact 2D union via coordinate compression, no double counting).
4. `uncoveredCandidates()` and `uncoveredHighRiskCandidates()` filter strictly by coverage `< 0.60` and severity `== .high`.
5. `applyRedactionCandidates(style:threshold:)` converts only uncovered candidates into independent `.redaction(rect:style:source:.auto(ruleID:),severity:)` items, is idempotent on repeated calls, and removing one auto-redacted item makes that candidate uncovered again.
6. `CanvasUndoStack.updateRedactionCandidates(_:)` updates `redactionCandidates` across `current`, `undoStack`, and `redoStack` so background scan results survive `undo()` and `redo()`.

- [ ] **Step 2: Run test to verify it fails**

Run: `swift test --disable-xctest --enable-swift-testing --filter RedactionCandidateTests`
Expected: FAIL (missing `RedactionCandidate` properties, coverage methods, and `updateRedactionCandidates`).

- [ ] **Step 3: Implement `CanvasModel` changes**

1. In `Sources/CanvasModel/AnnotationTypes.swift`:
   - Add `Codable` to `RedactionStyle` and `RedactionSeverity`.
2. In `Sources/CanvasModel/CanvasDocument.swift`:
   - Expand `RedactionCandidate`:
     ```swift
     public struct RedactionCandidate: Sendable, Equatable, Identifiable {
         public let id: UUID
         public let ruleID: String
         public let label: String
         public let matchedText: String
         public let pixelRect: CGRect
         public let severity: RedactionSeverity

         public init(
             id: UUID = UUID(),
             ruleID: String,
             label: String,
             matchedText: String,
             pixelRect: CGRect,
             severity: RedactionSeverity
         ) {
             self.id = id
             self.ruleID = ruleID
             self.label = label
             self.matchedText = matchedText
             self.pixelRect = pixelRect.standardized
             self.severity = severity
         }
     }
     ```
   - Add exact 2D union area helper using x/y coordinate compression over clipped redaction rectangles intersecting `candidate.pixelRect`:
     - `public static let defaultRedactionCoverageThreshold: CGFloat = 0.60`
     - `public func coverageRatio(of candidate: RedactionCandidate) -> CGFloat`
     - `public func isCandidateCovered(_ candidate: RedactionCandidate, threshold: CGFloat = defaultRedactionCoverageThreshold) -> Bool`
     - `public func uncoveredCandidates(threshold: CGFloat = defaultRedactionCoverageThreshold) -> [RedactionCandidate]`
     - `public func uncoveredHighRiskCandidates(threshold: CGFloat = defaultRedactionCoverageThreshold) -> [RedactionCandidate]`
     - `@discardableResult public mutating func applyRedactionCandidates(style: RedactionStyle = .smartFill, threshold: CGFloat = defaultRedactionCoverageThreshold) -> Int`
3. In `Sources/CanvasModel/CanvasUndoStack.swift`:
   - Add `public mutating func updateRedactionCandidates(_ candidates: [RedactionCandidate])` updating `current.redactionCandidates` and every snapshot in `undoStack` / `redoStack`.

- [ ] **Step 4: Run build and tests**

Run:
```bash
swift build -c release -Xswiftc -warnings-as-errors && swift test --disable-xctest --enable-swift-testing
```
Expected: 0 warnings, all tests pass.

- [ ] **Step 5: Commit**

```bash
git add Sources/CanvasModel Tests/CanvasModelTests/RedactionCandidateTests.swift
git commit -m "feat(model): add full RedactionCandidate model, exact coverage math, and undo candidate sync"
```

---

### Task 2: `RedactionCore` — SwiftPM Target, Fail-Open User JSON Config & Hot-Reload Store

**Files:**
- Modify: `Package.swift`
- Create: `Sources/RedactionCore/RedactionConfig.swift`
- Create: `Sources/RedactionCore/RedactionConfigStore.swift`
- Create: `Tests/RedactionCoreTests/RedactionConfigTests.swift`

- [ ] **Step 1: Wire `RedactionCore` and `RedactionCoreTests` in `Package.swift`**

- Add `.library(name: "RedactionCore", targets: ["RedactionCore"])` to `products`.
- Add `.target(name: "RedactionCore", dependencies: ["CanvasModel"], path: "Sources/RedactionCore")`.
- Add `"RedactionCore"` to dependencies of `CanvasRender`, `PinBoard`, and `SnapSealApp`.
- Add `.testTarget(name: "RedactionCoreTests", dependencies: ["RedactionCore", "CanvasModel", "CanvasRender"], path: "Tests/RedactionCoreTests")`.

- [ ] **Step 2: Write failing tests in `Tests/RedactionCoreTests/RedactionConfigTests.swift`**

Cover:
1. Missing config file → returns `RedactionConfig.default` (`version == 1`, `defaultStyle == .smartFill`, `enableHighRiskCopyGuard == true`), built-in allowlist present, `warnings.isEmpty`.
2. Valid JSON with custom regex + literal keyword + allowlist + `defaultStyle: "pixelate"` + `enableHighRiskCopyGuard: false` parses cleanly with 0 warnings and merges built-in allowlist (`127.0.0.1`, `0.0.0.0`, `localhost`, `example.com`).
3. Corrupted/malformed JSON → fail-open returns `RedactionConfig.default` + 1 non-empty human-readable warning; never throws.
4. Valid JSON containing one invalid regex rule (e.g. `"[unclosed"`) and one valid rule → valid rule is compiled and active, invalid rule is skipped, `warnings` contains readable diagnostic mentioning the bad rule ID.
5. Empty pattern or unknown `defaultStyle` → skipped/defaulted gracefully with warning.
6. `RedactionConfigStore` hot-reload: writing updated JSON to a temp file path is picked up automatically on subsequent `load()` calls without recreating the store; `save(_:)` writes pretty-printed JSON atomically and round-trips cleanly.

- [ ] **Step 3: Implement `RedactionConfig.swift` and `RedactionConfigStore.swift`**

- `CustomRedactionRule: Sendable, Equatable, Codable, Identifiable`:
  - `id: String`, `label: String`, `pattern: String`, `severity: RedactionSeverity`, `isRegex: Bool`
- `CompiledCustomRule: Sendable`:
  - Stores validated rule + precompiled `NSRegularExpression` (wrapped cleanly for Swift 6 Sendable) or literal string.
- `RedactionConfig: Sendable, Equatable`:
  - `version: Int` (default `1`)
  - `defaultStyle: RedactionStyle` (default `.smartFill`)
  - `enableHighRiskCopyGuard: Bool` (default `true`)
  - `allowlist: [String]` (user allowlist)
  - `customRules: [CustomRedactionRule]`
  - `effectiveAllowlist: [String]` (built-ins `["127.0.0.1", "0.0.0.0", "localhost", "example.com", "192.0.2.*"]` merged with user entries, deduplicated)
  - `static let default`: sensible defaults + sample factory `static func sampleJSONData() -> Data`
- `RedactionConfigLoadResult: Sendable, Equatable`:
  - `config: RedactionConfig`
  - `compiledCustomRules: [ValidatedCustomRule]`
  - `warnings: [String]`
  - `sourceURL: URL?`
  - `fileExists: Bool`
- `RedactionConfigParser.parse(data: Data) -> RedactionConfigLoadResult`:
  - Uses `JSONSerialization` / resilient decoding so one malformed entry inside `customRules` or invalid `defaultStyle` does NOT discard the rest of the file!
  - Validates every regex via `NSRegularExpression(pattern:)` during parse and collects human-readable warnings for invalid rules.
- `RedactionConfigStore`:
  - Default path: `~/.config/snapseal/redact-rules.json` (injectable `configURL: URL` for tests).
  - Thread-safe (`NSLock` or `OSAllocatedUnfairLock`) caching `(modificationDate, fileSize, cachedResult)` for zero-overhead hot-reload when file changes on disk.
  - Methods: `currentResult() -> RedactionConfigLoadResult`, `reload() -> RedactionConfigLoadResult`, `save(_ config: RedactionConfig) throws`, `ensureConfigFileExists() throws -> URL`.

- [ ] **Step 4: Run build and tests**

Run:
```bash
swift build -c release -Xswiftc -warnings-as-errors && swift test --disable-xctest --enable-swift-testing
```
Expected: 0 warnings, all tests pass including `RedactionConfigTests`.

- [ ] **Step 5: Commit**

```bash
git add Package.swift Sources/RedactionCore Tests/RedactionCoreTests/RedactionConfigTests.swift
git commit -m "feat(redaction): add RedactionCore target, fail-open JSON config parser, and hot-reload store"
```

---

### Task 3: `RedactionCore` — 3-Tier Built-In Sensitive Information Rule Engine (`SensitiveTextMatcher`)

**Files:**
- Create: `Sources/RedactionCore/SensitiveTextMatcher.swift`
- Create: `Tests/RedactionCoreTests/SensitiveTextMatcherTests.swift`

- [ ] **Step 1: Write failing tests in `Tests/RedactionCoreTests/SensitiveTextMatcherTests.swift`**

Comprehensive 25+ positive cases + negative/allowlist + substring precision + overlap deduplication tests:
- **High-risk credentials**:
  1. OpenAI `sk-proj-<synthetic-token>` and legacy `sk-<synthetic-legacy-token>`
  2. GitHub `ghp_...`, `gho_...`, `ghu_...`, `ghs_...`, `github_pat_...`
  3. AWS `AKIA<16-char-key>` (and `ASIA...`)
  4. Google API key `AIza<35-char-key>` (39 chars)
  5. Slack `xoxb-<team>-<bot>-<token>` and `xoxp-...`
  6. JWT `eyJ<header>.eyJ<payload>.<sig>`
  7. `Authorization: Bearer gho_<synthetic-token>` → **substring range matches ONLY `gho_<synthetic-token>`**, NOT `Authorization: Bearer `
  8. Generic `Bearer eyAbCdEfGhIjKlMnOpQrStUvWxYz012345` → matches ONLY token after `Bearer `
  9. PEM private key header `-----BEGIN RSA PRIVATE KEY-----` and `-----BEGIN PRIVATE KEY-----`
  10. Key-value secrets: `password=MyS3cr3tPass!`, `passwd: supersecret99`, `api_key="k9x2m4p7q1z8"`, `"client_secret": "s3cr3tVal99"`, `token=abc123def456` → **matches ONLY the value**, preserving key name and delimiter
- **Medium-risk personal privacy**:
  11. Email `alice.smith@company.io`
  12. China 11-digit mobile `13812345678`, `19987654321`
  13. Valid China 18-digit ID card (passing GB 11643-1999 MOD 11-2 checksum, e.g. `11010519491231002X` and `440308199901101512`)
  14. IPv4 `10.24.8.15` and `192.168.1.42`
  15. IPv6 `2001:0db8:85a3:0000:0000:8a2e:0370:7334` and `fe80::1ff:fe23:4567:890a`
  16. macOS user home path `/Users/van_xq/Projects/SnapSeal` → **matches ONLY `van_xq`**, preserving `/Users/` and `/Projects/SnapSeal`
- **User custom rules**:
  17. Literal keyword (case-insensitive) e.g. `"AcmeSecretProject"` matches `"acmesecretproject"`
  18. Custom regex with capture group redacts capture group 1; custom regex without capture group redacts full match
- **False-positive / allowlist regressions**:
  19. Version numbers `v1.2.3.4`, `V2.0.1.5`, `version 1.2.3.4` do NOT trigger IPv4
  20. Allowlist `127.0.0.1`, `0.0.0.0`, `localhost`, `example.com`, `alice@example.com`, `192.0.2.55` are NOT flagged
  21. Invalid checksum 18-digit ID card (`110105194912310021`) is NOT flagged
  22. 16-digit order number `1381234567890123` is NOT flagged as mobile phone
  23. Wall-clock timestamps `12:34:56` and loopback `::1` are NOT flagged as IPv6
  24. `/Users/Shared/Data` is NOT flagged as personal username
  25. Overlap deduplication: `api_key=sk-proj-<synthetic-token>` produces 1 match (not 2 stacked matches), preserving highest severity.

- [ ] **Step 2: Run test to verify it fails**

Run: `swift test --disable-xctest --enable-swift-testing --filter SensitiveTextMatcherTests`
Expected: FAIL (`SensitiveTextMatcher` undefined).

- [ ] **Step 3: Implement `Sources/RedactionCore/SensitiveTextMatcher.swift`**

- `public struct SensitiveTextMatch: Sendable, Equatable`:
  - `ruleID: String`, `label: String`, `severity: RedactionSeverity`, `range: Range<String.Index>`, `matchedText: String`
- `public enum SensitiveTextMatcher`:
  - `public static func matches(in text: String, config: RedactionConfig = .default) -> [SensitiveTextMatch]`
  - `public static func isValidChineseIDCard(_ id: String) -> Bool` (MOD 11-2 check digit validation)
  - `public static func isAllowlisted(_ value: String, allowlist: [String]) -> Bool` (exact case-insensitive match, wildcard `*` suffix such as `192.0.2.*`, and email domain match `@example.com`)
  - Clean deduplication sorting by `lowerBound`, resolving overlapping ranges by keeping higher severity (`high > medium > user`), then longer/more specific secret match.

- [ ] **Step 4: Run build and tests**

Run:
```bash
swift build -c release -Xswiftc -warnings-as-errors && swift test --disable-xctest --enable-swift-testing
```
Expected: 0 warnings, all tests pass.

- [ ] **Step 5: Commit**

```bash
git add Sources/RedactionCore/SensitiveTextMatcher.swift Tests/RedactionCoreTests/SensitiveTextMatcherTests.swift
git commit -m "feat(redaction): implement 3-tier SensitiveTextMatcher with checksum, allowlist, and substring extraction"
```

---

### Task 4: `RedactionCore` — Offline Apple Vision OCR & Substring Bounding-Box Bridge (`VisionOCRService`)

**Files:**
- Create: `Sources/RedactionCore/VisionOCRService.swift`
- Create: `Tests/RedactionCoreTests/VisionOCRServiceTests.swift`

- [ ] **Step 1: Write failing tests in `Tests/RedactionCoreTests/VisionOCRServiceTests.swift`**

Cover:
1. Pure coordinate conversion `VisionOCRService.visionNormalizedRectToImagePixelRect(_:imageSize:)` tests:
   - Bottom-left Vision `(0.25, 0.70, 0.50, 0.10)` on `1000×500` image maps to top-left `(250, 100, 500, 50)` before padding, and with padding `max(2.0, 0.08 * 50) = 4.0` becomes `(246, 96, 508, 58)`.
   - Edge rect touching `(0, 0)` or `(1, 1)` clamps cleanly inside `[0, W] × [0, H]`.
   - Tiny line height `10 px` uses minimum `2.0 px` padding.
2. End-to-end offline Vision OCR test on a programmatically rendered synthetic high-contrast `CGImage` (e.g., `1200×360` white background with dark crisp monospace/system text rendered via CoreText):
   - Line 1: `"Authorization: Bearer gho_<synthetic-token>"`
   - Line 2: `"Contact: alice@corp.io"`
   - `VisionOCRService.recognizeText(in:)` extracts both lines cleanly (non-empty text containing `"Authorization"` and `"alice@corp.io"`).
   - `VisionOCRService.scanRedactionCandidates(in:config:)` finds at least the high-risk GitHub/Bearer token candidate and email candidate, with `pixelRect` inside image bounds and strictly to the right of `"Authorization:"` (proving substring-level localization, not whole-line masking!).
   - Applying candidates to `CanvasDocument` with `.smartFill` and rendering via `CanvasCompositor.render` masks the secret token pixels to match the white background while leaving `"Authorization:"` pixels visibly dark (intact)!

- [ ] **Step 2: Run test to verify it fails**

Run: `swift test --disable-xctest --enable-swift-testing --filter VisionOCRServiceTests`
Expected: FAIL (`VisionOCRService` undefined).

- [ ] **Step 3: Implement `Sources/RedactionCore/VisionOCRService.swift`**

- `public struct OCRRecognizedLine: Sendable, Equatable`: `text: String`, `pixelRect: CGRect`
- `public struct OCRResult: Sendable, Equatable`: `fullText: String`, `lines: [OCRRecognizedLine]`
- `public enum VisionOCRService`:
  - `public static func visionNormalizedRectToImagePixelRect(_ normalizedRect: CGRect, imageSize: CGSize, applyPadding: Bool = true) -> CGRect`
  - `public static func recognizeText(in backingStore: ImageBackingStore) async throws -> OCRResult`
  - `public static func scanRedactionCandidates(in backingStore: ImageBackingStore, config: RedactionConfig = .default) async throws -> [RedactionCandidate]`
  - Executes `VNRecognizeTextRequest` inside `Task.detached(priority: .utility)` with `recognitionLevel = .accurate`, `recognitionLanguages = ["zh-Hans", "en-US"]`, `usesLanguageCorrection = false`, checking `Task.checkCancellation()` before and during observation processing.
  - Sorts OCR lines in natural reading order (top-to-bottom, grouping lines whose vertical overlap > 50% left-to-right) and joins with `\n`.
  - Uses `candidate.boundingBox(for: match.range)?.boundingBox ?? observation.boundingBox` for exact substring localization.

- [ ] **Step 4: Run build and tests**

Run:
```bash
swift build -c release -Xswiftc -warnings-as-errors && swift test --disable-xctest --enable-swift-testing
```
Expected: 0 warnings, all tests pass including end-to-end Vision OCR + masking verification!

- [ ] **Step 5: Commit**

```bash
git add Sources/RedactionCore/VisionOCRService.swift Tests/RedactionCoreTests/VisionOCRServiceTests.swift
git commit -m "feat(redaction): add offline VisionOCRService with substring bounding-box localization"
```

---

### Task 5: `CanvasRender` — Background Scan, `🔒 N` Badge, `R` Redact, `O` OCR, Non-Modal High-Risk Guard Bar & HUD Toast

**Files:**
- Create: `Sources/CanvasRender/HUDToastPanel.swift`
- Modify: `Sources/CanvasRender/FloatingToolbarPanel.swift`
- Modify: `Sources/CanvasRender/AnnotationCanvasView.swift`
- Modify: `Sources/CanvasRender/CaptureOverlayView.swift`
- Modify: `Sources/CanvasRender/CaptureSessionCoordinator.swift`
- Create: `Tests/CanvasRenderTests/SmartRedactionInteractionTests.swift`

- [ ] **Step 1: Write failing tests in `Tests/CanvasRenderTests/SmartRedactionInteractionTests.swift`**

Cover:
1. `AnnotationToolbarState` carries `isScanningRedactions`, `uncoveredRedactionCount`, `uncoveredHighRiskCount`, `isHighlightingUncoveredCandidates`, and `highRiskGuardPrompt`.
2. `AnnotationCanvasView` with injected mock scanner populates `document.redactionCandidates` asynchronously without polluting Undo stack (`canUndo == false`).
3. `applySmartRedaction()` (`R` shortcut):
   - First invocation converts all uncovered candidates into independent `.redaction` items in a single undoable commit (`canUndo == true`, `uncoveredRedactionCount == 0`).
   - Deleting one auto-redacted item makes `uncoveredRedactionCount == 1`.
   - Pressing `R` again while other auto-redaction items exist toggles `isHighlightingUncoveredCandidates` (spec 4.3).
   - `undo()` reverts the batch auto-redaction cleanly while keeping `document.redactionCandidates` intact (`uncoveredRedactionCount` restored!).
4. High-risk copy/save guard:
   - With `enableHighRiskCopyGuard == true` and 1 uncovered `.high` candidate: requesting copy sets `highRiskGuardPrompt = HighRiskGuardPrompt(uncoveredHighRiskCount: 1, pendingAction: .copy)` and does NOT call delegate `didRequestCopy` yet.
   - `confirmRedactAndProceed()` (`Return`) applies redactions, clears prompt, and fires `didRequestCopy` with masked pixels!
   - `confirmProceedWithoutRedacting()` (`⇧Return`) clears prompt and fires `didRequestCopy` without redacting.
   - `cancelHighRiskGuard()` (`Esc`) clears prompt without copying.
   - With only `.medium` candidates or with `enableHighRiskCopyGuard == false`: requesting copy fires `didRequestCopy` immediately with zero prompt.
5. `FloatingToolbarPanel.computeAnchoredFrame` handles taller panel size when the 1-line guard bar is expanded above the capsule, flipping/clamping cleanly on primary and negative-origin secondary displays.

- [ ] **Step 2: Run test to verify it fails**

Run: `swift test --disable-xctest --enable-swift-testing --filter SmartRedactionInteractionTests`
Expected: FAIL (missing M3 toolbar state fields, guard prompt, and smart-redaction methods).

- [ ] **Step 3: Implement `CanvasRender` M3 components**

1. **`Sources/CanvasRender/HUDToastPanel.swift`**:
   - Non-activating borderless `NSPanel` (`.nonactivatingPanel`, `canBecomeKey = false`, `ignoresMouseEvents = true`, `animationBehavior = .none`, level `.screenSaver + 2`, `collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]`).
   - `HUDToastController.shared.show(message: String, symbol: String? = nil, near globalPoint: CGPoint? = nil, duration: TimeInterval = 1.5)` displays a clean pill near the pointer/active display top-center and auto-dismisses cleanly with timer cancellation on replacement.
2. **`Sources/CanvasRender/FloatingToolbarPanel.swift`**:
   - Add `public enum HighRiskExportAction: Sendable, Equatable { case copy, save }`.
   - Add `public struct HighRiskGuardPrompt: Sendable, Equatable { public let uncoveredHighRiskCount: Int; public let pendingAction: HighRiskExportAction }`.
   - Extend `AnnotationToolbarState` with `isScanningRedactions`, `uncoveredRedactionCount`, `uncoveredHighRiskCount`, `isHighlightingUncoveredCandidates`, `highRiskGuardPrompt` (all with sensible defaults so existing callers remain clean).
   - Add `FloatingToolbarPanelDelegate` methods: `toolbarDidRequestSmartRedact()`, `toolbarDidRequestOCR()`, `toolbarDidConfirmRedactAndProceed()`, `toolbarDidConfirmProceedWithoutRedacting()`, `toolbarDidCancelHighRiskGuard()`.
   - Render in SwiftUI `FloatingToolbarContentView`:
     - Optional 1-line non-modal high-risk confirmation bar directly above the main capsule when `highRiskGuardPrompt != nil`:
       - Warning icon + `"Detected \(count) unredacted high-risk secret(s)"`
       - Primary pill button: `"[Redact & Copy (⏎)]"` / `"[Redact & Save (⏎)]"`
       - Secondary pill button: `"[Copy Anyway (⇧⏎)]"` / `"[Save Anyway (⇧⏎)]"`
       - Dismiss button: `"[Cancel (Esc)]"`
     - In the main capsule's actions/smart section:
       - Smart Redact button (`lock.shield` + badge `N` when `uncoveredRedactionCount > 0`, warm red/orange tint when `uncoveredHighRiskCount > 0`, subtle progress dot when scanning, tooltip `"Smart Redact (R)"`).
       - OCR button (`text.viewfinder`, tooltip `"Extract Text via OCR (O)"`).
   - Update `FloatingToolbarPanel.update(state:)` to re-measure and reposition whenever `uncoveredRedactionCount`, `isScanningRedactions`, or `highRiskGuardPrompt` changes.
3. **`Sources/CanvasRender/AnnotationCanvasView.swift`**:
   - Add `AnnotationCanvasViewDelegate` method `annotationCanvasDidRequestOCR(_ view: AnnotationCanvasView)`.
   - Inject `redactionConfigProvider: @MainActor () -> RedactionConfig` (defaulting to `RedactionConfigStore.shared.currentResult().config`) and `redactionScanner: @Sendable (ImageBackingStore, RedactionConfig) async throws -> [RedactionCandidate]` (defaulting to `VisionOCRService.scanRedactionCandidates`) + `autoStartRedactionScan: Bool = true`.
   - Start background Vision scan task when entering editing if `document.redactionCandidates.isEmpty` and `autoStartRedactionScan == true`; cancel immediately in `teardown()`.
   - Apply default redaction style from `RedactionConfig.defaultStyle` on init.
   - Draw dashed amber highlights around `document.uncoveredCandidates()` in `draw(_:)` whenever `isHighlightingUncoveredCandidates == true`.
   - Keyboard shortcuts:
     - `R`: `handleSmartRedactShortcut()` (first press applies all uncovered candidates; if auto-redactions already exist, toggles `isHighlightingUncoveredCandidates`).
     - `O`: `delegate?.annotationCanvasDidRequestOCR(self)`.
     - When `highRiskGuardPrompt != nil`: `Return` → `confirmRedactAndProceed()`, `⇧Return` → `confirmProceedWithoutRedacting()`, `Esc` → `cancelHighRiskGuard()`.
   - Public methods for toolbar & tests: `applySmartRedaction(forceApply: Bool = false)`, `requestGuardedCopy()`, `requestGuardedSave()`, `confirmRedactAndProceed()`, `confirmProceedWithoutRedacting()`, `cancelHighRiskGuard()`.
4. **`Sources/CanvasRender/CaptureOverlayView.swift` & `CaptureSessionCoordinator.swift`**:
   - Forward `O` key (both inside `AnnotationCanvasView` and when hovering/selected in `CaptureOverlayView`), `toolbarDidRequestSmartRedact`, `toolbarDidRequestOCR`, and guard confirmation actions.
   - Route `toolbarDidRequestCopy` / `toolbarDidRequestSave` through `annotationCanvasView?.requestGuardedCopy()` / `requestGuardedSave()` so toolbar clicks ALSO obey the high-risk guard!
   - Add `captureCoordinator(_:didRequestOCRFor:)` delegate method so `AppDelegate` runs `VisionOCRService.recognizeText`, copies result to `NSPasteboard.general`, and shows `HUDToastPanel`.

- [ ] **Step 4: Run build and tests**

Run:
```bash
swift build -c release -Xswiftc -warnings-as-errors && swift test --disable-xctest --enable-swift-testing
```
Expected: 0 warnings, all tests pass.

- [ ] **Step 5: Commit**

```bash
git add Sources/CanvasRender Tests/CanvasRenderTests/SmartRedactionInteractionTests.swift
git commit -m "feat(render): add background Vision scan, smart-redact toolbar badge, high-risk guard bar, OCR, and HUD toast"
```

---

### Task 6: `PinBoard` & `SnapSealApp` — Pin `O` OCR, In-Place `E`/`R` Smart Redaction, High-Risk Guard, Menu & Settings Window

**Files:**
- Modify: `Sources/PinBoard/PinPanel.swift`
- Modify: `Sources/PinBoard/PinBoardController.swift`
- Create: `Sources/SnapSealApp/RedactionSettingsWindow.swift`
- Modify: `Sources/SnapSealApp/StatusBarController.swift`
- Modify: `Sources/SnapSealApp/AppDelegate.swift`
- Create: `Tests/PinBoardTests/PinOCRAndRedactionTests.swift`

- [ ] **Step 1: Write failing tests in `Tests/PinBoardTests/PinOCRAndRedactionTests.swift`**

Cover:
1. `PinBoardStore` preserves `CanvasDocument.redactionCandidates` across `addPin`, `updateDocument`, `closePin`, and `reopenLastClosed`.
2. `PinBoardController.extractTextForPin(item:)` runs offline `VisionOCRService.recognizeText` on the **composited** pin image:
   - Unredacted synthetic pin extracts the secret text cleanly.
   - After applying redaction candidates to `item.document`, `extractTextForPin(item:)` does NOT leak the redacted secret substring while still extracting unredacted text!
3. `PinBoardController.copyTextToPasteboard(_:pasteboard:)` writes UTF-8 text cleanly to an isolated `NSPasteboard`.
4. `RedactionConfigStore` round-trip update from Settings (`defaultStyle`, `enableHighRiskCopyGuard`) persists to disk and is picked up by subsequent loads.

- [ ] **Step 2: Run test to verify it fails**

Run: `swift test --disable-xctest --enable-swift-testing --filter PinOCRAndRedactionTests`
Expected: FAIL (`extractTextForPin` / `copyTextToPasteboard` undefined).

- [ ] **Step 3: Implement `PinBoard` & `SnapSealApp` M3 integration**

1. **`Sources/PinBoard/PinPanel.swift`**:
   - Add `pinPanelDidRequestOCR(_ panel: PinPanel)` to `PinPanelDelegate`.
   - In `PinContentView`:
     - Handle `O` key (unmodified) → `pinDelegate?.pinPanelDidRequestOCR(panel)`.
     - Add `"Extract Text (OCR) (O)"` context menu item right below `"Edit Annotations (E)"`.
   - In `PinPanel` (`AnnotationCanvasViewDelegate` & `FloatingToolbarPanelDelegate`):
     - Forward `annotationCanvasDidRequestOCR` → `pinDelegate?.pinPanelDidRequestOCR(self)`.
     - Forward `toolbarDidRequestSmartRedact`, `toolbarDidRequestOCR`, `toolbarDidConfirmRedactAndProceed`, `toolbarDidConfirmProceedWithoutRedacting`, `toolbarDidCancelHighRiskGuard`.
     - Route `toolbarDidRequestCopy` / `toolbarDidRequestSave` / `requestCopyFromMenu` / `requestSaveFromMenu` through `annotationCanvasView?.requestGuardedCopy()` / `requestGuardedSave()` when editing!
2. **`Sources/PinBoard/PinBoardController.swift`**:
   - Add `public static func extractTextForPin(item: PinItem) async throws -> OCRResult` (uses `compositedBackingStore(for: item)` + `VisionOCRService.recognizeText`).
   - Add `public static func copyTextToPasteboard(_ text: String, pasteboard: NSPasteboard = .general)`.
   - Add `public var onShowHUDMessage: ((String, String?) -> Void)?` callback so OCR feedback shows `HUDToastPanel` without coupling `PinBoard` to app chrome.
   - Handle `pinPanelDidRequestOCR(_:)`: launches async Task calling `extractTextForPin`, copies text to pasteboard, triggers `onShowHUDMessage("Copied OCR text (\(count) chars)", "text.viewfinder")` (or `"No text detected"` if empty).
3. **`Sources/SnapSealApp/RedactionSettingsWindow.swift`**:
   - Clean, lightweight native AppKit `NSWindow` (`~480×320`, created lazily on demand):
     - Default Redaction Style segmented control (`Smart Fill` / `Mosaic` / `Blur`)
     - Checkbox: `Warn before copying or saving unredacted high-risk secrets`
     - Config file path (`~/.config/snapseal/redact-rules.json`) with `"Open JSON…"` (ensures default file exists then opens with `NSWorkspace.shared.open`) and `"Reload"` button
     - Live status & readable warning display box showing custom rule count, allowlist count, and any JSON/regex validation warnings from `RedactionConfigStore.shared.reload()`.
4. **`Sources/SnapSealApp/StatusBarController.swift` & `AppDelegate.swift`**:
   - Add `"Redaction Rules & Settings…"` menu item and `"High-Risk Secret Copy Guard"` checkmark toggle in `StatusBarController`.
   - Wire `captureCoordinator(_:didRequestOCRFor:)` in `AppDelegate`: runs `VisionOCRService.recognizeText`, copies extracted text to `NSPasteboard.general`, and shows `HUDToastController.shared.show(...)`.
   - Wire `captureCoordinator(_:didCopyHexColor:)` to also show a subtle toast `"Copied #RRGGBB"`.
   - Wire `pinBoardController.onShowHUDMessage` to `HUDToastController.shared.show(...)`.
   - Ensure `HUDToastController.shared.dismiss()` is called in `applicationWillTerminate`.

- [ ] **Step 4: Run full release build, full test suite, and packaging verification**

Run:
```bash
swift build -c release -Xswiftc -warnings-as-errors && \
swift test --disable-xctest --enable-swift-testing && \
./scripts/build-app.sh --install
```
Expected: 0 warnings, 100% tests pass, bundle size `< 5 MB`, valid TCC-preserving Designated Requirement (without `anchor trusted`), zero network entitlements.

- [ ] **Step 5: Commit**

```bash
git add Sources/PinBoard Sources/SnapSealApp Tests/PinBoardTests/PinOCRAndRedactionTests.swift
git commit -m "feat(app): wire pin OCR, in-place smart redaction, HUD toasts, and RedactionSettingsWindow"
```

---

## Self-Review Checklist
- **Spec coverage**:
  - Vision OCR (`recognitionLevel = .accurate`, `["zh-Hans", "en-US"]`, `usesLanguageCorrection = false`, substring `boundingBox(for:)` + `max(2px, 0.08 * lineHeight)` padding) → Task 4.
  - All 3 tiers of rules (High: OpenAI, GitHub, AWS, Google, Slack, JWT, Bearer, PEM, key-value; Medium: Email, CN phone, CN 18-digit checksum ID, IPv4 excluding versions, IPv6, `/Users/<username>/`; User: keywords, regexes, allowlist) → Task 3.
  - `~/.config/snapseal/redact-rules.json` schema, fail-open loading, hot reload, readable error display in Settings → Tasks 2 & 6.
  - `🔒 N` badge, `R` one-click redaction & uncovered highlight toggle, `O` OCR in capture & pins, 1-line non-modal high-risk copy/save confirmation bar (`Enter` / `⇧Enter` / `Esc`) → Tasks 5 & 6.
  - Unflattened `CanvasDocument` preserves `redactionCandidates` across capture → pin → `E` edit → undo/redo → Tasks 1, 5, 6.
- **No placeholders**: Every task names exact files, types, methods, test scenarios, and verification commands.
- **Type consistency**: `RedactionCandidate`, `RedactionConfig`, `RedactionConfigStore`, `SensitiveTextMatcher`, `VisionOCRService`, `HighRiskGuardPrompt`, `HUDToastController` names and signatures are consistent across all 6 tasks.
