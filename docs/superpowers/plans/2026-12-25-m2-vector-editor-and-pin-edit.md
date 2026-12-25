# SnapSeal M2: Full Vector Annotation Editor & In-Place Pin Editing Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Deliver Milestone 2 of SnapSeal — all 9 core vector annotation tools (rectangle, ellipse, bendable quadratic-Bezier arrow, auto-renumbering step badge, multiply highlighter with `Shift` straight-line lock, inline-editable text, multi-region spotlight dim, magnifying loupe, and unified redaction block with `smartFill` / `pixelate` / `blur`), lightweight infinite Undo/Redo, compact floating toolbar, and Snipaste-beating in-place pin editing (`E` on any floating pin without premature flattening).

**Architecture:** Extends the M1 strict acyclic SwiftPM DAG (`CanvasModel` ← `CaptureCore` ← `CanvasRender` ← `PinBoard` ← `SnapSealApp`). Every annotation lives in top-left **Image Pixel Space** inside the value-type `CanvasDocument` while the base bitmap stays immutable in `ImageBackingStore`; `UndoStack` snapshots only lightweight `CanvasDocument` structs (KB-sized, never copying bitmaps). `CanvasCompositor` renders `ImageBackingStore + CanvasDocument` identically for live preview, pin display, clipboard copy (`⌘C`), and PNG save (`⌘S`). `AnnotationCanvasView` + `FloatingToolbarPanel` are shared identically between capture selection editing (when auto-copy is off or `⌘` held on release) and pin in-place editing (`E`).

**Tech Stack:** Swift 6.0 language mode (Swift 6.4.4 CommandLineTools, macOS 14.0+, arm64), SwiftPM, AppKit, SwiftUI (compact floating toolbar capsule), CoreGraphics, CoreImage (`CIPixellate`, `CIGaussianBlur`), CoreText, Swift Testing (`import Testing`, `swift test --disable-xctest --enable-swift-testing`).

---

## File Map (M2 Scope)

```text
SnapSeal/
├── Package.swift                                   (add CanvasRender dependency to PinBoard & PinBoardTests)
├── Sources/
│   ├── CanvasModel/
│   │   ├── AnnotationTypes.swift                   (RGBAColor, AnnotationStyle, RedactionStyle/Source/Severity, AnnotationTool, AnnotationPayload, AnnotationItem)
│   │   ├── CanvasDocument.swift                    (update to use full AnnotationItem + step-badge auto-numbering/renumbering helpers)
│   │   ├── CanvasHitTesting.swift                  (ViewportTransform, AnnotationHandle, hit-testing, translate, handle-drag mutation in Image Pixel Space)
│   │   └── CanvasUndoStack.swift                   (lightweight value-type Undo/Redo stack storing only CanvasDocument snapshots)
│   ├── CanvasRender/
│   │   ├── BackgroundColorSampler.swift            (border median RGB sampler for smartFill redaction)
│   │   ├── CanvasCompositor.swift                  (CoreGraphics + CoreImage offscreen renderer for all 9 tools + export to ImageBackingStore)
│   │   ├── AnnotationCanvasView.swift              (shared interactive vector canvas NSView: draw/select/move/resize/bend-arrow/inline-NSTextView/1-9/⌘Z/Delete)
│   │   ├── FloatingToolbarPanel.swift              (compact floating non-activating SwiftUI tool capsule: 1-9 tools, palette, stroke width, style toggle, actions)
│   │   ├── CaptureOverlayView.swift                (integrate embedded AnnotationCanvasView + FloatingToolbarPanel when in .selected editing mode; ⌘+release keeps selection open)
│   │   └── CaptureSessionCoordinator.swift         (pass CanvasDocument to didPinImage without flattening; composite only on copy/save)
│   ├── PinBoard/
│   │   ├── PinBoardStore.swift                     (add updateDocument(id:document:) and toggleEditing(id:))
│   │   ├── PinPanel.swift                          (render composited document when idle; press E to enter in-place AnnotationCanvasView + FloatingToolbarPanel; Enter/E exits editing keeping vector document)
│   │   └── PinBoardController.swift                (composite document on copy/save; sync document mutations back to PinBoardStore; handle E key & context menu Edit)
│   └── SnapSealApp/
│       └── AppDelegate.swift                       (forward unflattened CanvasDocument from captureCoordinator didPinImage to pinBoardController)
└── Tests/
    ├── CanvasModelTests/
    │   ├── AnnotationHitTestingTests.swift
    │   └── CanvasUndoStackTests.swift
    ├── CanvasRenderTests/
    │   ├── BackgroundColorSamplerTests.swift
    │   └── CanvasCompositorTests.swift
    └── PinBoardTests/
        └── PinDocumentEditingTests.swift
```

---

### Task 1: `CanvasModel` — 9-Tool Vector Schema & Step-Badge Renumbering

**Files:**
- Create: `Sources/CanvasModel/AnnotationTypes.swift`
- Modify: `Sources/CanvasModel/CanvasDocument.swift`
- Create: `Tests/CanvasModelTests/AnnotationSchemaTests.swift`

- [ ] **Step 1: Write failing tests in `Tests/CanvasModelTests/AnnotationSchemaTests.swift`**

```swift
import CoreGraphics
import Foundation
import Testing
@testable import CanvasModel

@Test func allNineAnnotationPayloadsConstructAndCompareEquatably() {
    let style = AnnotationStyle(strokeColor: .accentRed, lineWidth: 4, filled: false)
    let items: [AnnotationItem] = [
        AnnotationItem(payload: .rectangle(rect: CGRect(x: 10, y: 20, width: 100, height: 60), cornerRadius: 6), style: style),
        AnnotationItem(payload: .ellipse(rect: CGRect(x: 30, y: 40, width: 80, height: 80)), style: style),
        AnnotationItem(payload: .arrow(start: CGPoint(x: 10, y: 10), control: CGPoint(x: 60, y: 0), end: CGPoint(x: 120, y: 40)), style: style),
        AnnotationItem(payload: .stepBadge(center: CGPoint(x: 50, y: 50), tail: CGPoint(x: 80, y: 80), number: 1), style: style),
        AnnotationItem(payload: .highlighter(points: [CGPoint(x: 0, y: 10), CGPoint(x: 100, y: 10)], width: 24), style: style),
        AnnotationItem(payload: .text(origin: CGPoint(x: 20, y: 30), content: "Hello", fontSize: 28, capsuleBackground: true), style: style),
        AnnotationItem(payload: .spotlight(rect: CGRect(x: 50, y: 50, width: 200, height: 120), dimOpacity: 0.55), style: style),
        AnnotationItem(payload: .loupe(sourceCenter: CGPoint(x: 100, y: 100), displayCenter: CGPoint(x: 260, y: 100), radius: 70, magnification: 2.0), style: style),
        AnnotationItem(payload: .redaction(rect: CGRect(x: 40, y: 90, width: 180, height: 28), style: .smartFill, source: .manual, severity: nil), style: style)
    ]

    var doc = CanvasDocument(baseImageSize: CGSize(width: 800, height: 600), baseScaleFactor: 2.0, items: items)
    #expect(doc.items.count == 9)
    #expect(doc == doc)
    doc.selectedItemID = items[2].id
    #expect(doc.selectedItemID == items[2].id)
}

@Test func stepBadgesAutoIncrementAndRenumberSequentiallyWhenMiddleDeleted() {
    var doc = CanvasDocument(baseImageSize: CGSize(width: 800, height: 600), baseScaleFactor: 2.0)
    #expect(doc.nextStepBadgeNumber() == 1)

    let b1 = doc.appendStepBadge(center: CGPoint(x: 10, y: 10), tail: nil, style: .defaultAnnotation)
    let b2 = doc.appendStepBadge(center: CGPoint(x: 50, y: 50), tail: nil, style: .defaultAnnotation)
    let b3 = doc.appendStepBadge(center: CGPoint(x: 90, y: 90), tail: nil, style: .defaultAnnotation)

    #expect(doc.nextStepBadgeNumber() == 4)
    #expect(doc.stepBadgeNumbers() == [1, 2, 3])

    doc.removeItem(id: b2.id)
    #expect(doc.stepBadgeNumbers() == [1, 2])
    #expect(doc.items.map(\.id) == [b1.id, b3.id])
    #expect(doc.nextStepBadgeNumber() == 3)
}

@Test func removingSelectedItemClearsSelectedItemID() {
    var doc = CanvasDocument(baseImageSize: CGSize(width: 400, height: 300), baseScaleFactor: 2.0)
    let rect = AnnotationItem(payload: .rectangle(rect: CGRect(x: 10, y: 10, width: 80, height: 40), cornerRadius: 0), style: .defaultAnnotation)
    doc.items.append(rect)
    doc.selectedItemID = rect.id

    doc.removeItem(id: rect.id)
    #expect(doc.items.isEmpty)
    #expect(doc.selectedItemID == nil)
}
```

- [ ] **Step 2: Run test to verify it fails**

Run: `swift test --disable-xctest --enable-swift-testing --filter CanvasModelTests`
Expected: FAIL (`AnnotationStyle`, `AnnotationPayload`, `nextStepBadgeNumber`, `appendStepBadge` undefined).

- [ ] **Step 3: Implement `Sources/CanvasModel/AnnotationTypes.swift` and update `Sources/CanvasModel/CanvasDocument.swift`**

`Sources/CanvasModel/AnnotationTypes.swift`:
```swift
import CoreGraphics
import Foundation

public struct RGBAColor: Sendable, Equatable, Hashable {
    public var red: CGFloat
    public var green: CGFloat
    public var blue: CGFloat
    public var alpha: CGFloat

    public init(red: CGFloat, green: CGFloat, blue: CGFloat, alpha: CGFloat = 1.0) {
        self.red = min(1, max(0, red.isFinite ? red : 0))
        self.green = min(1, max(0, green.isFinite ? green : 0))
        self.blue = min(1, max(0, blue.isFinite ? blue : 0))
        self.alpha = min(1, max(0, alpha.isFinite ? alpha : 1))
    }

    public static let accentRed = RGBAColor(red: 0.94, green: 0.27, blue: 0.27)
    public static let accentOrange = RGBAColor(red: 0.98, green: 0.55, blue: 0.15)
    public static let accentYellow = RGBAColor(red: 0.99, green: 0.85, blue: 0.18)
    public static let accentGreen = RGBAColor(red: 0.16, green: 0.78, blue: 0.42)
    public static let accentBlue = RGBAColor(red: 0.18, green: 0.52, blue: 0.98)
    public static let accentPurple = RGBAColor(red: 0.65, green: 0.35, blue: 0.95)
    public static let white = RGBAColor(red: 1.0, green: 1.0, blue: 1.0)
    public static let black = RGBAColor(red: 0.08, green: 0.08, blue: 0.10)

    public static let defaultPalette: [RGBAColor] = [
        .accentRed, .accentOrange, .accentYellow, .accentGreen, .accentBlue, .accentPurple, .white, .black
    ]

    public var cgColor: CGColor {
        let space = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        return CGColor(colorSpace: space, components: [red, green, blue, alpha])
            ?? CGColor(red: red, green: green, blue: blue, alpha: alpha)
    }
}

public struct AnnotationStyle: Sendable, Equatable, Hashable {
    public var strokeColor: RGBAColor
    /// Line width in logical points (scaled by `CanvasDocument.baseScaleFactor` when drawn in pixel space).
    public var lineWidth: CGFloat
    public var filled: Bool

    public init(strokeColor: RGBAColor, lineWidth: CGFloat = 3.0, filled: Bool = false) {
        self.strokeColor = strokeColor
        self.lineWidth = max(1.0, min(24.0, lineWidth.isFinite ? lineWidth : 3.0))
        self.filled = filled
    }

    public static let defaultAnnotation = AnnotationStyle(strokeColor: .accentRed, lineWidth: 3.0, filled: false)
    public static let defaultHighlighter = AnnotationStyle(strokeColor: .accentYellow, lineWidth: 16.0, filled: false)
}

public enum RedactionStyle: String, Sendable, Equatable, Hashable, CaseIterable {
    case smartFill
    case pixelate
    case blur
}

public enum RedactionSeverity: String, Sendable, Equatable, Hashable {
    case high
    case medium
    case user
}

public enum RedactionSource: Sendable, Equatable, Hashable {
    case manual
    case auto(ruleID: String)
}

public enum AnnotationTool: Int, CaseIterable, Sendable, Equatable, Hashable {
    case select = 1
    case rectangle = 2
    case ellipse = 3
    case arrow = 4
    case stepBadge = 5
    case highlighter = 6
    case text = 7
    case spotlight = 8
    case loupe = 18       // Secondary mode of key '8' (pressing 8 toggles spotlight <-> loupe)
    case redaction = 9

    public static func fromShortcutDigit(_ digit: Int, currentTool: AnnotationTool) -> AnnotationTool? {
        switch digit {
        case 1: return .select
        case 2: return .rectangle
        case 3: return .ellipse
        case 4: return .arrow
        case 5: return .stepBadge
        case 6: return .highlighter
        case 7: return .text
        case 8: return currentTool == .spotlight ? .loupe : .spotlight
        case 9: return .redaction
        default: return nil
        }
    }
}

/// All coordinates and radii are stored in top-left Image Pixel Space (physical pixels of the captured image).
public enum AnnotationPayload: Sendable, Equatable {
    case rectangle(rect: CGRect, cornerRadius: CGFloat)
    case ellipse(rect: CGRect)
    /// Quadratic Bezier when `control != nil`; straight arrow when `control == nil`.
    case arrow(start: CGPoint, control: CGPoint?, end: CGPoint)
    case stepBadge(center: CGPoint, tail: CGPoint?, number: Int)
    case highlighter(points: [CGPoint], width: CGFloat)
    case text(origin: CGPoint, content: String, fontSize: CGFloat, capsuleBackground: Bool)
    case spotlight(rect: CGRect, dimOpacity: CGFloat)
    case loupe(sourceCenter: CGPoint, displayCenter: CGPoint, radius: CGFloat, magnification: CGFloat)
    case redaction(rect: CGRect, style: RedactionStyle, source: RedactionSource, severity: RedactionSeverity?)
}

public struct AnnotationItem: Sendable, Equatable, Identifiable {
    public let id: UUID
    public var payload: AnnotationPayload
    public var style: AnnotationStyle

    public init(
        id: UUID = UUID(),
        payload: AnnotationPayload,
        style: AnnotationStyle = .defaultAnnotation
    ) {
        self.id = id
        self.payload = payload
        self.style = style
    }
}
```

Update `Sources/CanvasModel/CanvasDocument.swift` to remove the M1 placeholder `AnnotationItem` and add step-badge helpers + `removeItem(id:)`:
```swift
import CoreGraphics
import Foundation

/// Placeholder redaction candidate for M1/M2; M3 populates Vision OCR candidates.
public struct RedactionCandidate: Sendable, Equatable, Identifiable {
    public let id: UUID

    public init(id: UUID = UUID()) {
        self.id = id
    }
}

/// Single source of truth shared between capture editing and desktop pinning.
public struct CanvasDocument: Sendable, Equatable, Identifiable {
    public let id: UUID
    /// Physical pixel dimensions of the underlying base image.
    public let baseImageSize: CGSize
    public let baseScaleFactor: CGFloat
    public var items: [AnnotationItem]
    public var selectedItemID: UUID?
    public var redactionCandidates: [RedactionCandidate]

    public init(
        id: UUID = UUID(),
        baseImageSize: CGSize,
        baseScaleFactor: CGFloat,
        items: [AnnotationItem] = [],
        selectedItemID: UUID? = nil,
        redactionCandidates: [RedactionCandidate] = []
    ) {
        self.id = id
        self.baseImageSize = baseImageSize
        self.baseScaleFactor = max(1.0, baseScaleFactor)
        self.items = items
        self.selectedItemID = selectedItemID
        self.redactionCandidates = redactionCandidates
    }

    public var logicalSize: CGSize {
        CGSize(
            width: baseImageSize.width / baseScaleFactor,
            height: baseImageSize.height / baseScaleFactor
        )
    }

    public func nextStepBadgeNumber() -> Int {
        stepBadgeNumbers().count + 1
    }

    public func stepBadgeNumbers() -> [Int] {
        items.compactMap { item in
            if case .stepBadge(_, _, let number) = item.payload {
                return number
            }
            return nil
        }
    }

    @discardableResult
    public mutating func appendStepBadge(
        center: CGPoint,
        tail: CGPoint? = nil,
        style: AnnotationStyle
    ) -> AnnotationItem {
        let item = AnnotationItem(
            payload: .stepBadge(center: center, tail: tail, number: nextStepBadgeNumber()),
            style: style
        )
        items.append(item)
        selectedItemID = item.id
        return item
    }

    public mutating func removeItem(id: UUID) {
        let countBefore = items.count
        items.removeAll { $0.id == id }
        if selectedItemID == id {
            selectedItemID = nil
        }
        if items.count != countBefore {
            renumberStepBadges()
        }
    }

    public mutating func renumberStepBadges() {
        var nextNumber = 1
        for idx in items.indices {
            if case .stepBadge(let center, let tail, _) = items[idx].payload {
                items[idx].payload = .stepBadge(center: center, tail: tail, number: nextNumber)
                nextNumber += 1
            }
        }
    }
}
```

- [ ] **Step 4: Run tests to verify green**

Run: `swift build -Xswiftc -warnings-as-errors && swift test --disable-xctest --enable-swift-testing`
Expected: PASS, 0 Swift warnings.

- [ ] **Step 5: Commit**

```bash
git add Sources/CanvasModel Tests/CanvasModelTests
git commit -m "feat(model): define 9-tool vector AnnotationItem schema and step-badge renumbering"
```

---

### Task 2: `CanvasModel` — `ViewportTransform`, Hit-Testing, Handle Editing & `CanvasUndoStack`

**Files:**
- Create: `Sources/CanvasModel/CanvasHitTesting.swift`
- Create: `Sources/CanvasModel/CanvasUndoStack.swift`
- Create: `Tests/CanvasModelTests/AnnotationHitTestingTests.swift`
- Create: `Tests/CanvasModelTests/CanvasUndoStackTests.swift`

- [ ] **Step 1: Write failing tests for hit-testing, handle dragging (including bendable arrow control handle & loupe source/display/radius handles), and lightweight `CanvasUndoStack`**

`Tests/CanvasModelTests/AnnotationHitTestingTests.swift`:
- Tests `ViewportTransform` round-trip (`viewPoint <-> pixelPoint` at 1x/2x/3x and zoomed viewports `0.5x`, `2.0x` with `< 0.5 px` accuracy).
- Tests Z-order hit-testing across all 9 payloads (topmost item wins; hollow rectangle hits stroke border, filled rectangle hits interior; curved arrow hits along Bezier curve; highlighter hits along stroke; spotlight hits frame/interior; loupe hits display circle and source circle).
- Tests `translateItem(id:byPixelDelta:)` for all 9 payloads.
- Tests handle dragging:
  - Rectangle / ellipse / spotlight / redaction 4-corner resize without inverting below minimum 8 px.
  - Arrow start, end, and midpoint control handle (dragging midpoint converts straight `control == nil` arrow into curved `control != nil` quadratic Bezier!).
  - Loupe display center drag, source center drag, and radius handle drag (clamped `24...400 px`).
  - StepBadge tail handle drag.

`Tests/CanvasModelTests/CanvasUndoStackTests.swift`:
- Tests push, undo, redo, branching (new edit clears redo stack), `canUndo` / `canRedo`, no-op duplicate snapshot suppression, and verifying Undo/Redo restores exact `CanvasDocument` items & step-badge numbering without holding any `ImageBackingStore`.

- [ ] **Step 2: Run tests to verify failure**

Run: `swift test --disable-xctest --enable-swift-testing --filter CanvasModelTests`
Expected: FAIL (`ViewportTransform`, `AnnotationHandle`, `CanvasHitTesting`, `CanvasUndoStack` undefined).

- [ ] **Step 3: Implement `CanvasHitTesting.swift` and `CanvasUndoStack.swift`**

Key public APIs:
- `public struct ViewportTransform: Sendable, Equatable` (`imagePixelSize: CGSize`, `viewBounds: CGRect`; converts AppKit bottom-left view points/rects ↔ top-left Image Pixel Space points/rects cleanly at any zoom).
- `public enum AnnotationHandle: Sendable, Equatable, Hashable`:
  - `.topLeft`, `.topRight`, `.bottomLeft`, `.bottomRight` (rect-based items)
  - `.arrowStart`, `.arrowControl`, `.arrowEnd`
  - `.badgeTail`
  - `.loupeSource`, `.loupeRadius`
- `public enum CanvasHitTesting`:
  - `public static func boundingPixelRect(of item: AnnotationItem, scaleFactor: CGFloat) -> CGRect`
  - `public static func handles(for item: AnnotationItem, scaleFactor: CGFloat) -> [(AnnotationHandle, CGPoint)]`
  - `public static func hitTestHandle(in document: CanvasDocument, atPixelPoint point: CGPoint, tolerancePx: CGFloat) -> (UUID, AnnotationHandle)?`
  - `public static func hitTestItem(in document: CanvasDocument, atPixelPoint point: CGPoint, tolerancePx: CGFloat) -> UUID?`
  - `public static func translate(_ item: AnnotationItem, by delta: CGPoint) -> AnnotationItem`
  - `public static func applyHandleDrag(_ item: AnnotationItem, handle: AnnotationHandle, to pixelPoint: CGPoint, imageBounds: CGSize) -> AnnotationItem`
- `public struct CanvasUndoStack: Sendable, Equatable`:
  - `public private(set) var current: CanvasDocument`
  - `public var canUndo: Bool`, `public var canRedo: Bool`
  - `public init(initial: CanvasDocument)`
  - `public mutating func commit(_ next: CanvasDocument)` (ignores if `next == current`, clears redo stack)
  - `public mutating func undo() -> CanvasDocument?`
  - `public mutating func redo() -> CanvasDocument?`
  - `public mutating func replaceCurrentWithoutHistory(_ document: CanvasDocument)` (for ephemeral selection-only changes like `selectedItemID`)

- [ ] **Step 4: Run tests to verify green**

Run: `swift build -Xswiftc -warnings-as-errors && swift test --disable-xctest --enable-swift-testing`
Expected: PASS, 0 warnings.

- [ ] **Step 5: Commit**

```bash
git add Sources/CanvasModel Tests/CanvasModelTests
git commit -m "feat(model): add ViewportTransform, 9-tool hit-testing/handle editing, and CanvasUndoStack"
```

---

### Task 3: `CanvasRender` — `BackgroundColorSampler` & `CanvasCompositor` (All 9 Tools + CoreImage)

**Files:**
- Create: `Sources/CanvasRender/BackgroundColorSampler.swift`
- Create: `Sources/CanvasRender/CanvasCompositor.swift`
- Create: `Tests/CanvasRenderTests/BackgroundColorSamplerTests.swift`
- Create: `Tests/CanvasRenderTests/CanvasCompositorTests.swift`

- [ ] **Step 1: Write failing tests**

`Tests/CanvasRenderTests/BackgroundColorSamplerTests.swift`:
- Draws a known dark terminal background (`#1E1E1E`) with a bright white text rectangle inside; verifies `BackgroundColorSampler.medianBorderColor(in:around:)` samples a 2–4 px ring outside the rect and returns `(~30, ~30, ~30)` (unaffected by outliers/text!).
- Tests edge clamping when redaction rect touches image border (0,0 or maxX/maxY) and non-finite/empty rect safety.
- Strictly uses `withUnsafeMutableBytes` (no dangling `CGContext(data: &array)` UB!).

`Tests/CanvasRenderTests/CanvasCompositorTests.swift`:
- Pixel-level regression tests on synthetic 2x `ImageBackingStore` (e.g. `400×300 px`):
  1. Empty `CanvasDocument` returns exact same pixel dimensions & scaleFactor.
  2. Rectangle, ellipse, curved Bezier arrow, step badge, multiply highlighter (preserves dark text under yellow highlight!), text with capsule background, multi-spotlight union cutout (outside dimmed, BOTH spotlight rects stay full brightness!), magnifying loupe (`2.0x` zoomed region inside circular clip), and all 3 redaction styles (`smartFill` blends to surrounding background, `pixelate` and `blur` destroy high-frequency stripe pattern inside target rect without bleeding outside!).

- [ ] **Step 2: Run tests to verify failure**

Run: `swift test --disable-xctest --enable-swift-testing --filter CanvasRenderTests`
Expected: FAIL (`BackgroundColorSampler`, `CanvasCompositor` undefined).

- [ ] **Step 3: Implement `BackgroundColorSampler.swift` & `CanvasCompositor.swift`**

Key implementation invariants:
- Pure CoreGraphics + CoreText + shared `CIContext(options: [.useSoftwareRenderer: false])` — thread-safe, top-left Image Pixel Space (flip CGContext vertically once: `translateBy(x: 0, y: height); scaleBy(x: 1, y: -1)` so every single pixel coordinate matches `AnnotationPayload` directly; flip locally only for `CTLineDraw` / `CGContext.draw(cgImage)`!).
- Draw order:
  1. Base `backingStore.cgImage`
  2. All `.redaction` items (`.smartFill` via `BackgroundColorSampler` + 2px rounded corner; `.pixelate` via `CIPixellate` with `scale = clamp(height * 0.28, 6, 18)` clipped to rect; `.blur` via `CIGaussianBlur` with `radius = clamp(height * 0.32, 6, 20)` on clamped-extent crop so edges never bleed dark/transparent!)
  3. All `.highlighter` items using `.multiply` blend mode
  4. Combined `.spotlight` even-odd dim overlay across all spotlight rects simultaneously (union cutout!)
  5. `.rectangle`, `.ellipse`, `.arrow` (straight or quadratic Bezier with clean arrowhead aligned to end tangent!), `.stepBadge` (circle + optional pointer tail + crisp centered number), `.text` (optional translucent/accent capsule background + crisp text)
  6. `.loupe` (drawn last on top: optional connector line from source ring to display circle, circular clipped `magnification×` crop from composited base + redactions, crisp hairline border & subtle drop shadow).
- Zero UB: all raw byte buffers scoped strictly inside `withUnsafeMutableBytes`.

- [ ] **Step 4: Run tests to verify green**

Run: `swift build -Xswiftc -warnings-as-errors && swift test --disable-xctest --enable-swift-testing`
Expected: PASS, 0 warnings.

- [ ] **Step 5: Commit**

```bash
git add Sources/CanvasRender Tests/CanvasRenderTests
git commit -m "feat(render): add BackgroundColorSampler and 9-tool CoreGraphics/CoreImage CanvasCompositor"
```

---

### Task 4: `CanvasRender` — Shared Interactive `AnnotationCanvasView` & `FloatingToolbarPanel`

**Files:**
- Create: `Sources/CanvasRender/AnnotationCanvasView.swift`
- Create: `Sources/CanvasRender/FloatingToolbarPanel.swift`

- [ ] **Step 1: Implement `AnnotationCanvasView.swift`**

Shared `@MainActor public final class AnnotationCanvasView: NSView`:
- Public delegate `@MainActor public protocol AnnotationCanvasViewDelegate: AnyObject`:
  - `annotationCanvas(_ view: AnnotationCanvasView, didUpdateDocument document: CanvasDocument)`
  - `annotationCanvas(_ view: AnnotationCanvasView, didChangeActiveTool tool: AnnotationTool)`
  - `annotationCanvasDidRequestCopy(_ view: AnnotationCanvasView)`
  - `annotationCanvasDidRequestSave(_ view: AnnotationCanvasView)`
  - `annotationCanvasDidRequestPin(_ view: AnnotationCanvasView)`
  - `annotationCanvasDidRequestFinish(_ view: AnnotationCanvasView)`
- Holds `backingStore: ImageBackingStore`, `undoStack: CanvasUndoStack`, `activeTool: AnnotationTool`, `activeStyle: AnnotationStyle`, `activeRedactionStyle: RedactionStyle`.
- Interactive behaviors:
  - Draws live composited preview via `CanvasCompositor.render(document:backingStore:)` (caching rendered `CGImage` per `(document.items, baseImageSize)` so selection-only highlight/handle updates are instant!).
  - Draws crisp selection bounding frame + draggable handles for `selectedItemID` (including midpoint handle on straight arrows so dragging it bends the arrow into a smooth curve!).
  - Pointer creation & editing for all 9 tools:
    - `.select`: click selects topmost item; drag item moves; drag handle resizes/bends; double-click `.text` enters inline `NSTextView` editing.
    - `.rectangle` / `.ellipse` / `.spotlight` / `.redaction`: drag to create.
    - `.arrow`: drag from start to end (`control = nil`).
    - `.stepBadge`: click places badge (or drag from center to set optional pointer tail).
    - `.highlighter`: freehand polyline; holding `Shift` constrains to horizontal straight segment!
    - `.text`: click opens inline `NSTextView` editor; `Return` / click-outside commits (non-empty text); `Esc` cancels text entry first before dismissing canvas.
    - `.loupe`: click/drag places circular magnifier (`2.0x`, `radius` scaled to `baseScaleFactor`).
  - Keyboard shortcuts (exact Spec 4.3):
    - `1`–`9`: switch tools (`8` toggles `.spotlight` ↔ `.loupe`)
    - `⌘Z` / `⇧⌘Z`: undo / redo
    - `Delete` / `Backspace`: delete selected item (auto-renumbers step badges!)
    - `⌘C` / `Enter`: copy composited image
    - `⌘S`: save composited PNG
    - `T`: pin (when in capture mode)
    - `Esc`: exit active text editor first, otherwise finish/cancel.

- [ ] **Step 2: Implement `FloatingToolbarPanel.swift`**

Shared `@MainActor public final class FloatingToolbarPanel: NSPanel` hosting a compact dark/light adaptive SwiftUI capsule (`FloatingToolbarView`):
- `styleMask = [.borderless, .nonactivatingPanel]`, `animationBehavior = .none`, `isReleasedWhenClosed = false`, `level = .screenSaver` (in capture mode) or `.floating` (in pin mode), `collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]`.
- Compact horizontal capsule UI:
  - Tool icons (`1`–`9` tooltips): Select, Rect, Ellipse, Arrow, Step Badge, Highlighter, Text, Spotlight/Loupe, Redaction
  - Separator + 8-dot color palette + 3 stroke-width dots (Thin/Medium/Thick) + contextual toggle (Filled for Rect/Ellipse, Capsule for Text, `SmartFill`/`Pixelate`/`Blur` segmented pill for Redaction)
  - Separator + Undo / Redo + Action buttons: Pin (`T`), Save (`⌘S`), Copy (`⌘C` / `Enter`) or Done (`E`) when editing a pin.
- `position(near anchorGlobalRect: CGRect)` places the capsule cleanly 10 pt below the selection/pin (or above if near bottom edge), clamped inside the screen's `visibleFrame`.

- [ ] **Step 3: Build & test**

Run: `swift build -c release -Xswiftc -warnings-as-errors && swift test --disable-xctest --enable-swift-testing`
Expected: PASS, 0 Swift warnings.

- [ ] **Step 4: Commit**

```bash
git add Sources/CanvasRender
git commit -m "feat(render): add shared interactive AnnotationCanvasView and FloatingToolbarPanel"
```

---

### Task 5: Wire `PinBoard` In-Place Editing (`E`) & Non-Flattened Vector Pin Pipeline

**Files:**
- Modify: `Package.swift` (add `"CanvasRender"` dependency to `PinBoard` and `PinBoardTests`)
- Modify: `Sources/PinBoard/PinBoardStore.swift`
- Modify: `Sources/PinBoard/PinPanel.swift`
- Modify: `Sources/PinBoard/PinBoardController.swift`
- Create: `Tests/PinBoardTests/PinDocumentEditingTests.swift`

- [ ] **Step 1: Write failing tests in `Tests/PinBoardTests/PinDocumentEditingTests.swift`**

- Tests `PinBoardStore.updateDocument(id:document:)` updates vector items while keeping original `backingStore` immutable and unflattened.
- Tests `PinBoardStore.toggleEditing(id:)` toggles `isEditing`, automatically expands collapsed pin & disables click-through when entering edit mode, and resets `isEditing = false` when closed/reopened.
- Tests `PinBoardController.compositedBackingStore(for:)` renders annotations on top of `backingStore` at export time without mutating `item.backingStore` (so deleting an annotation later restores original pixels 100% losslessly!).

- [ ] **Step 2: Run tests to verify failure**

Run: `swift test --disable-xctest --enable-swift-testing --filter PinBoardTests`
Expected: FAIL (`updateDocument`, `toggleEditing`, `compositedBackingStore` undefined).

- [ ] **Step 3: Update `Package.swift`, `PinBoardStore.swift`, `PinPanel.swift`, `PinBoardController.swift`**

- `PinBoardStore`: add `updateDocument(id:document:)` and `toggleEditing(id:)` (if collapsed → expand first; if click-through → disable click-through).
- `PinPanel`:
  - Renders `CanvasCompositor.render(document: item.document, backingStore: item.backingStore)` (cached by `document.items`) when not editing, so annotations stay visible after exiting edit mode!
  - Pressing **`E`** (or context menu **"Edit Annotations (E)"**) toggles `isEditing`:
    - Entering edit mode embeds `AnnotationCanvasView` inside `PinPanel` and presents a synchronized `FloatingToolbarPanel` directly beneath the pin!
    - Dragging the pin is disabled while drawing annotations; pressing **`E`** or **`Enter`** exits edit mode, hides the toolbar, saves the unflattened `CanvasDocument` into `PinBoardStore`, and keeps the pin floating!
    - Pressing `⌘C` or `⌘S` (in either idle or edit mode) composites `item.document` + `item.backingStore` via `CanvasCompositor` and exports crisp Retina PNG without ever flattening `item.backingStore`.

- [ ] **Step 4: Run tests to verify green**

Run: `swift build -c release -Xswiftc -warnings-as-errors && swift test --disable-xctest --enable-swift-testing`
Expected: PASS, 0 Swift warnings.

- [ ] **Step 5: Commit**

```bash
git add Package.swift Sources/PinBoard Tests/PinBoardTests
git commit -m "feat(pinboard): add non-flattened vector pin rendering and in-place E editing mode"
```

---

### Task 6: Integrate `AnnotationCanvasView` & `FloatingToolbarPanel` into Capture Selection Mode + Full M2 Verification

**Files:**
- Modify: `Sources/CanvasRender/CaptureOverlayView.swift`
- Modify: `Sources/CanvasRender/CaptureSessionCoordinator.swift`
- Modify: `Sources/SnapSealApp/AppDelegate.swift`

- [ ] **Step 1: Wire capture editing seamlessly alongside user's instant auto-copy preference**

- Keep **`Auto-Copy After Capture` ON by default** (so normal `⌥C` → click/drag → release still instant-copies with zero extra friction!).
- Two effortless ways to enter full vector editing right from `⌥C`:
  1. Hold **`⌘` (Command)** while releasing the mouse during `⌥C` (one-shot edit mode without changing your default setting!), **OR**
  2. Uncheck `Auto-Copy After Capture` in the menu bar.
  *(Plus: after instant auto-copy, pressing `⌥V` → `E` also enters the exact same vector editor on the pinned image!)*
- When a capture selection stays open in `.selected`:
  - Embed `AnnotationCanvasView` cleanly over the selection rect + present `FloatingToolbarPanel` beneath it.
  - Pressing `Enter`/`⌘C` composites the annotations and copies to clipboard.
  - Pressing `⌘S` composites and saves PNG.
  - Pressing `⌥V` or `T` pins the selection **passing the unflattened `CanvasDocument` + cropped `ImageBackingStore`** to `PinBoardController` so pressing `E` on that pin continues editing every single arrow/box/badge/redaction losslessly!
- Update `CaptureSessionCoordinatorDelegate.captureCoordinator(_:didPinImage:document:globalFrame:)` and `AppDelegate` to forward the unflattened `CanvasDocument`.

- [ ] **Step 2: Run full build, full test suite, signed install & live M2 verification**

Run:
```bash
swift build -c release -Xswiftc -warnings-as-errors && \
swift test --disable-xctest --enable-swift-testing && \
./scripts/build-app.sh --install
```
Expected:
- 0 Swift warnings, 100% Swift Testing tests green across all 4 targets.
- Signed `/Applications/SnapSeal.app` `< 5 MB`, TCC Screen Recording preserved without prompt.
- Live 3-display verification:
  1. `⌥C` normal drag → still instant auto-copy, zero zoom jump.
  2. `⌥C` + hold `⌘` on release (or toggle menu) → floating toolbar appears; draw rectangle, curved arrow, step badges ①②③ (delete ② → ③ becomes ②), multiply highlighter (`Shift` straight line), inline text, 2 spotlights, 2x loupe, and smartFill/pixelate/blur redaction; test `⌘Z`/`⇧⌘Z` and `⌥V` pin.
  3. On pinned image, press `E` → continue moving/deleting annotations losslessly → `E` to exit → `⌘C` copy composited result.
  4. Verify `leaks` = 0 and idle footprint remains `< 40 MB`.

- [ ] **Step 3: Commit**

```bash
git add Sources/CanvasRender Sources/SnapSealApp
git commit -m "feat(capture): integrate vector AnnotationCanvasView, FloatingToolbarPanel, and unflattened pin handoff"
```

---

## Self-Review Check

- **Spec coverage (Section 3, 4.3, 4.4, 5.3, 8 M2)**:
  - All 9 tools (`rectangle`, `ellipse`, bendable `arrow`, auto-renumbering `stepBadge`, `.multiply` + `Shift` `highlighter`, inline `text`, multi-cutout `spotlight`, `2.0x` `loupe`, 3-style `redaction`) → Tasks 1, 2, 3, 4.
  - Single source of truth `CanvasDocument` + lightweight value-type Undo/Redo without bitmap copying → Tasks 1, 2, 5, 6.
  - `1`–`9` (with `8` toggling spotlight/loupe), `⌘Z`/`⇧⌘Z`, `Delete`, `Enter`/`⌘C`, `⌘S`, `T`/`⌥V`, `Esc` → Tasks 4, 5, 6.
  - Pin in-place editing (`E`) without flattening → Task 5.
  - Preserves user's M1 preference (instant auto-copy default + zero zoom animation) while enabling 1-gesture `⌘`+release editing & `⌥V` → `E` editing → Task 6.
- **No placeholders**: Every module boundary, type name, method signature, and test contract is specified concretely.
- **Shift-Left lessons from M1 baked in**: Checked `Sendable`, zero `CGContext(data: &array)` UB, `animationBehavior = .none`, `isReleasedWhenClosed = false`, `Swift Testing` (`import Testing`), zero-copy `CALayer` backdrop.
