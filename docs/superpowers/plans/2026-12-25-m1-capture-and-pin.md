# SnapSeal M1: Three-Display HiDPI Capture & Snipaste-Grade Pinning Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Build and package SnapSeal Milestone 1 — a pure SwiftPM native macOS menu-bar utility delivering three-display HiDPI frozen screenshots (`⌥C`) with default `CGWindowList` auto window snapping + pixel loupe, Snipaste-grade floating `NSPanel` pinning (`⌥V` for clipboard image/text/`#HEX` and active selections), and stable local self-signed `.app` packaging that preserves macOS TCC Screen Recording permissions across rebuilds.

**Architecture:** Strict acyclic SwiftPM module DAG matching `docs/superpowers/specs/2026-12-25-snapseal-design.md`: `CanvasModel` (pure geometry + single-source `CanvasDocument` + immutable `ImageBackingStore`) ← `CaptureCore` (ScreenCaptureKit per-display HiDPI capture + `CGWindowList` Z-order snapping) & `PinBoard` (pure `PinBoardStore` state machine + `ClipboardContentRenderer` + `PinPanel` UI) ← `CanvasRender` (selection state machine + loupe sampler + multi-display frozen overlays) ← `SnapSealApp` (`AppShell`: Carbon `RegisterEventHotKey`, `NSStatusItem`, permission guide). All unit tests use Apple's bundled **Swift Testing** (`import Testing`, invoked with `swift test --disable-xctest --enable-swift-testing`) because this machine runs Apple Swift 6.4.4 CommandLineTools without Xcode/XCTest.

**Tech Stack:** Swift 6.0 language mode (Swift 6.4.4 CommandLineTools, arm64, macOS 14.0+ deployment target), SwiftPM, AppKit, ScreenCaptureKit, CoreGraphics, Carbon (`HIToolbox`), ApplicationServices, Swift Testing (`Testing.framework`), OpenSSL 4 + `codesign` + `security`.

---

## File Map (M1 Scope)

```text
SnapSeal/
├── Package.swift
├── packaging/
│   ├── Info.plist
│   └── SnapSeal.entitlements
├── scripts/
│   ├── setup-signing.sh
│   └── build-app.sh
├── Sources/
│   ├── CanvasModel/
│   │   ├── ImageBackingStore.swift
│   │   ├── CanvasDocument.swift
│   │   └── DisplayGeometry.swift
│   ├── CaptureCore/
│   │   ├── WindowCandidate.swift
│   │   ├── WindowSnapEngine.swift
│   │   └── DisplayCaptureService.swift
│   ├── PinBoard/
│   │   ├── PinItem.swift
│   │   ├── PinBoardStore.swift
│   │   ├── ClipboardContentRenderer.swift
│   │   ├── PinPanel.swift
│   │   └── PinBoardController.swift
│   ├── CanvasRender/
│   │   ├── OverlaySelectionState.swift
│   │   ├── LoupePixelSampler.swift
│   │   ├── CaptureOverlayView.swift
│   │   ├── CaptureOverlayWindow.swift
│   │   └── CaptureSessionCoordinator.swift
│   └── SnapSealApp/
│       ├── CarbonHotKeyManager.swift
│       ├── PermissionGuideWindow.swift
│       ├── StatusBarController.swift
│       ├── AppDelegate.swift
│       └── main.swift
└── Tests/
    ├── CanvasModelTests/
    │   └── DisplayGeometryTests.swift
    ├── CaptureCoreTests/
    │   └── WindowSnapEngineTests.swift
    ├── PinBoardTests/
    │   ├── PinBoardStoreTests.swift
    │   └── ClipboardContentRendererTests.swift
    └── CanvasRenderTests/
        ├── OverlaySelectionStateTests.swift
        └── LoupePixelSamplerTests.swift
```

---

### Task 1: SwiftPM Workspace Skeleton & Swift Testing Harness

**Files:**
- Create: `Package.swift`
- Create: `Sources/CanvasModel/CanvasModelMarker.swift`
- Create: `Sources/CaptureCore/CaptureCoreMarker.swift`
- Create: `Sources/PinBoard/PinBoardMarker.swift`
- Create: `Sources/CanvasRender/CanvasRenderMarker.swift`
- Create: `Sources/SnapSealApp/main.swift`
- Create: `Tests/CanvasModelTests/SmokeTests.swift`
- Create: `Tests/CaptureCoreTests/SmokeTests.swift`
- Create: `Tests/PinBoardTests/SmokeTests.swift`
- Create: `Tests/CanvasRenderTests/SmokeTests.swift`

- [ ] **Step 1: Create `Package.swift` with exact acyclic target DAG**

```swift
// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "SnapSeal",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .executable(name: "SnapSeal", targets: ["SnapSealApp"]),
        .library(name: "CanvasModel", targets: ["CanvasModel"]),
        .library(name: "CaptureCore", targets: ["CaptureCore"]),
        .library(name: "PinBoard", targets: ["PinBoard"]),
        .library(name: "CanvasRender", targets: ["CanvasRender"])
    ],
    targets: [
        .target(
            name: "CanvasModel",
            path: "Sources/CanvasModel"
        ),
        .target(
            name: "CaptureCore",
            dependencies: ["CanvasModel"],
            path: "Sources/CaptureCore"
        ),
        .target(
            name: "PinBoard",
            dependencies: ["CanvasModel"],
            path: "Sources/PinBoard"
        ),
        .target(
            name: "CanvasRender",
            dependencies: ["CanvasModel", "CaptureCore"],
            path: "Sources/CanvasRender"
        ),
        .executableTarget(
            name: "SnapSealApp",
            dependencies: ["CanvasModel", "CaptureCore", "PinBoard", "CanvasRender"],
            path: "Sources/SnapSealApp",
            linkerSettings: [
                .linkedFramework("Carbon"),
                .linkedFramework("AppKit"),
                .linkedFramework("ScreenCaptureKit")
            ]
        ),
        .testTarget(
            name: "CanvasModelTests",
            dependencies: ["CanvasModel"],
            path: "Tests/CanvasModelTests"
        ),
        .testTarget(
            name: "CaptureCoreTests",
            dependencies: ["CaptureCore", "CanvasModel"],
            path: "Tests/CaptureCoreTests"
        ),
        .testTarget(
            name: "PinBoardTests",
            dependencies: ["PinBoard", "CanvasModel"],
            path: "Tests/PinBoardTests"
        ),
        .testTarget(
            name: "CanvasRenderTests",
            dependencies: ["CanvasRender", "CaptureCore", "CanvasModel"],
            path: "Tests/CanvasRenderTests"
        )
    ],
    swiftLanguageModes: [.v6]
)
```

- [ ] **Step 2: Create minimal module files and Swift Testing smoke tests**

`Sources/CanvasModel/CanvasModelMarker.swift`:
```swift
public enum CanvasModelModule {
    public static let version = "0.1.0"
}
```

`Sources/CaptureCore/CaptureCoreMarker.swift`:
```swift
import CanvasModel

public enum CaptureCoreModule {
    public static let modelVersion = CanvasModelModule.version
}
```

`Sources/PinBoard/PinBoardMarker.swift`:
```swift
import CanvasModel

public enum PinBoardModule {
    public static let modelVersion = CanvasModelModule.version
}
```

`Sources/CanvasRender/CanvasRenderMarker.swift`:
```swift
import CanvasModel
import CaptureCore

public enum CanvasRenderModule {
    public static let modelVersion = CaptureCoreModule.modelVersion
}
```

`Sources/SnapSealApp/main.swift`:
```swift
import CanvasRender
import PinBoard

_ = CanvasRenderModule.modelVersion
_ = PinBoardModule.modelVersion
```

`Tests/CanvasModelTests/SmokeTests.swift`:
```swift
import Testing
@testable import CanvasModel

@Test func canvasModelLoads() {
    #expect(CanvasModelModule.version == "0.1.0")
}
```

`Tests/CaptureCoreTests/SmokeTests.swift`:
```swift
import Testing
@testable import CaptureCore

@Test func captureCoreLoads() {
    #expect(CaptureCoreModule.modelVersion == "0.1.0")
}
```

`Tests/PinBoardTests/SmokeTests.swift`:
```swift
import Testing
@testable import PinBoard

@Test func pinBoardLoads() {
    #expect(PinBoardModule.modelVersion == "0.1.0")
}
```

`Tests/CanvasRenderTests/SmokeTests.swift`:
```swift
import Testing
@testable import CanvasRender

@Test func canvasRenderLoads() {
    #expect(CanvasRenderModule.modelVersion == "0.1.0")
}
```

- [ ] **Step 3: Verify SwiftPM build and Swift Testing runner on CommandLineTools**

Run: `swift build && swift test --disable-xctest --enable-swift-testing`
Expected: `Build complete!` and 4 passing tests across all 4 test targets, exit code 0.

- [ ] **Step 4: Commit**

```bash
git add Package.swift Sources Tests
git commit -m "chore: bootstrap SwiftPM module skeleton and Swift Testing harness"
```

---

### Task 2: `CanvasModel` — `ImageBackingStore`, `CanvasDocument` & Multi-Display Pixel Geometry

**Files:**
- Delete: `Sources/CanvasModel/CanvasModelMarker.swift`
- Delete: `Tests/CanvasModelTests/SmokeTests.swift`
- Create: `Sources/CanvasModel/ImageBackingStore.swift`
- Create: `Sources/CanvasModel/CanvasDocument.swift`
- Create: `Sources/CanvasModel/DisplayGeometry.swift`
- Create: `Tests/CanvasModelTests/DisplayGeometryTests.swift`

- [ ] **Step 1: Write failing tests in `Tests/CanvasModelTests/DisplayGeometryTests.swift`**

```swift
import CoreGraphics
import Foundation
import Testing
@testable import CanvasModel

private func makeSyntheticImage(width: Int, height: Int) -> CGImage {
    let colorSpace = CGColorSpaceCreateDeviceRGB()
    let context = CGContext(
        data: nil,
        width: width,
        height: height,
        bitsPerComponent: 8,
        bytesPerRow: width * 4,
        space: colorSpace,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    )!
    context.setFillColor(CGColor(red: 0.2, green: 0.4, blue: 0.8, alpha: 1.0))
    context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    return context.makeImage()!
}

@Test func multiDisplayCoordinateRoundTripAcrossMixedHiDPIAndNegativeOrigins() {
    let primaryHeight: CGFloat = 1296
    let displays = [
        DisplayGeometry(
            displayID: 1,
            appKitFrame: CGRect(x: 0, y: 0, width: 2304, height: 1296),
            scaleFactor: 2.0,
            primaryDisplayHeight: primaryHeight
        ),
        DisplayGeometry(
            displayID: 2,
            appKitFrame: CGRect(x: -1920, y: 120, width: 1920, height: 1080),
            scaleFactor: 1.0,
            primaryDisplayHeight: primaryHeight
        ),
        DisplayGeometry(
            displayID: 3,
            appKitFrame: CGRect(x: 2304, y: -200, width: 1512, height: 982),
            scaleFactor: 3.0,
            primaryDisplayHeight: primaryHeight
        )
    ]

    let localRects = [
        CGRect(x: 100.5, y: 200.25, width: 320, height: 180),
        CGRect(x: 10, y: 40, width: 640, height: 480),
        CGRect(x: 33.33, y: 77.67, width: 400, height: 250)
    ]

    for (display, localRect) in zip(displays, localRects) {
        let pixelRect = display.localAppKitRectToPixelRect(localRect)
        let roundTrippedLocal = display.pixelRectToLocalAppKitRect(pixelRect)

        #expect(abs(roundTrippedLocal.origin.x - localRect.origin.x) * display.scaleFactor < 0.5)
        #expect(abs(roundTrippedLocal.origin.y - localRect.origin.y) * display.scaleFactor < 0.5)
        #expect(abs(roundTrippedLocal.size.width - localRect.size.width) * display.scaleFactor < 0.5)
        #expect(abs(roundTrippedLocal.size.height - localRect.size.height) * display.scaleFactor < 0.5)

        let globalAppKit = display.localAppKitRectToGlobalAppKitRect(localRect)
        let cgGlobal = display.globalAppKitRectToCGGlobalRect(globalAppKit)
        let backToAppKit = display.cgGlobalRectToGlobalAppKitRect(cgGlobal)
        #expect(abs(backToAppKit.origin.x - globalAppKit.origin.x) < 0.001)
        #expect(abs(backToAppKit.origin.y - globalAppKit.origin.y) < 0.001)
        #expect(abs(backToAppKit.width - globalAppKit.width) < 0.001)
        #expect(abs(backToAppKit.height - globalAppKit.height) < 0.001)
    }
}

@Test func topLeftPixelOriginMapsToTopOfDisplayInAppKit() {
    let display = DisplayGeometry(
        displayID: 1,
        appKitFrame: CGRect(x: 0, y: 0, width: 1000, height: 500),
        scaleFactor: 2.0,
        primaryDisplayHeight: 500
    )
    // Top-left 100x50 pt in AppKit local coordinates has origin (0, 450)
    let topLeftLocal = CGRect(x: 0, y: 450, width: 100, height: 50)
    let pixelRect = display.localAppKitRectToPixelRect(topLeftLocal)
    #expect(pixelRect == PixelRect(x: 0, y: 0, width: 200, height: 100))
}

@Test func imageBackingStoreCroppingClampsToBoundsAndPreservesScale() throws {
    let store = ImageBackingStore(
        cgImage: makeSyntheticImage(width: 400, height: 200),
        scaleFactor: 2.0
    )
    let cropped = try #require(store.cropped(to: PixelRect(x: 350, y: 150, width: 100, height: 100)))
    #expect(cropped.pixelSize == CGSize(width: 50, height: 50))
    #expect(cropped.logicalSize == CGSize(width: 25, height: 25))
    #expect(cropped.scaleFactor == 2.0)
}

@Test func canvasDocumentMaintainsSingleSourceMetadata() {
    let doc = CanvasDocument(baseImageSize: CGSize(width: 800, height: 600), baseScaleFactor: 2.0)
    #expect(doc.logicalSize == CGSize(width: 400, height: 300))
    #expect(doc.items.isEmpty)
    #expect(doc.selectedItemID == nil)
}
```

- [ ] **Step 2: Run test to verify it fails**

Run: `swift test --disable-xctest --enable-swift-testing --filter CanvasModelTests`
Expected: FAIL with missing types `DisplayGeometry`, `PixelRect`, `ImageBackingStore`, `CanvasDocument`.

- [ ] **Step 3: Implement `ImageBackingStore.swift`, `CanvasDocument.swift`, and `DisplayGeometry.swift`**

`Sources/CanvasModel/ImageBackingStore.swift`:
```swift
import CoreGraphics
import Foundation

public struct PixelRect: Sendable, Equatable, Hashable {
    public var x: CGFloat
    public var y: CGFloat
    public var width: CGFloat
    public var height: CGFloat

    public init(x: CGFloat, y: CGFloat, width: CGFloat, height: CGFloat) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }

    public init(cgRect: CGRect) {
        let normalized = cgRect.standardized
        self.x = normalized.origin.x
        self.y = normalized.origin.y
        self.width = normalized.size.width
        self.height = normalized.size.height
    }

    public var cgRect: CGRect {
        CGRect(x: x, y: y, width: width, height: height)
    }

    public var isEmpty: Bool {
        width <= 0 || height <= 0
    }

    public func integralClamped(to bounds: CGSize) -> PixelRect? {
        let maxW = max(0, bounds.width)
        let maxH = max(0, bounds.height)
        let minX = max(0, min(maxW, floor(x)))
        let minY = max(0, min(maxH, floor(y)))
        let maxX = max(minX, min(maxW, ceil(x + width)))
        let maxY = max(minY, min(maxH, ceil(y + height)))
        let w = maxX - minX
        let h = maxY - minY
        guard w >= 1, h >= 1 else { return nil }
        return PixelRect(x: minX, y: minY, width: w, height: h)
    }
}

/// Immutable, thread-safe wrapper around a physical-pixel CGImage.
public final class ImageBackingStore: @unchecked Sendable {
    public let cgImage: CGImage
    public let scaleFactor: CGFloat

    public init(cgImage: CGImage, scaleFactor: CGFloat) {
        self.cgImage = cgImage
        self.scaleFactor = max(1.0, scaleFactor)
    }

    public var pixelSize: CGSize {
        CGSize(width: CGFloat(cgImage.width), height: CGFloat(cgImage.height))
    }

    public var logicalSize: CGSize {
        CGSize(width: pixelSize.width / scaleFactor, height: pixelSize.height / scaleFactor)
    }

    /// Crops using top-left Image Pixel Space coordinates.
    public func cropped(to pixelRect: PixelRect) -> ImageBackingStore? {
        guard let clamped = pixelRect.integralClamped(to: pixelSize),
              let croppedImage = cgImage.cropping(to: clamped.cgRect) else {
            return nil
        }
        return ImageBackingStore(cgImage: croppedImage, scaleFactor: scaleFactor)
    }
}
```

`Sources/CanvasModel/CanvasDocument.swift`:
```swift
import CoreGraphics
import Foundation

/// Placeholder vector item for M1; M2 populates all 9 annotation cases without breaking PinItem or CanvasDocument.
public struct AnnotationItem: Sendable, Equatable, Identifiable {
    public let id: UUID

    public init(id: UUID = UUID()) {
        self.id = id
    }
}

/// Placeholder redaction candidate for M1; M3 populates Vision OCR candidates.
public struct RedactionCandidate: Sendable, Equatable, Identifiable {
    public let id: UUID

    public init(id: UUID = UUID()) {
        self.id = id
    }
}

/// Single source of truth shared between capture editing and desktop pinning.
public struct CanvasDocument: Sendable, Equatable, Identifiable {
    public let id: UUID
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
}
```

`Sources/CanvasModel/DisplayGeometry.swift`:
```swift
import CoreGraphics
import Foundation

/// Maps cleanly between:
/// 1. CoreGraphics Global Space (origin top-left of primary display, Y downward, logical pt)
/// 2. AppKit Global Space (origin bottom-left of primary display, Y upward, logical pt)
/// 3. Display-Local AppKit Space (origin bottom-left of this display, Y upward, logical pt)
/// 4. Image Pixel Space (origin top-left of captured CGImage, Y downward, physical px)
public struct DisplayGeometry: Sendable, Equatable, Hashable {
    public let displayID: CGDirectDisplayID
    public let appKitFrame: CGRect
    public let scaleFactor: CGFloat
    public let primaryDisplayHeight: CGFloat

    public init(
        displayID: CGDirectDisplayID,
        appKitFrame: CGRect,
        scaleFactor: CGFloat,
        primaryDisplayHeight: CGFloat
    ) {
        self.displayID = displayID
        self.appKitFrame = appKitFrame
        self.scaleFactor = max(1.0, scaleFactor)
        self.primaryDisplayHeight = primaryDisplayHeight
    }

    public var pixelSize: CGSize {
        CGSize(
            width: round(appKitFrame.width * scaleFactor),
            height: round(appKitFrame.height * scaleFactor)
        )
    }

    public var cgGlobalFrame: CGRect {
        globalAppKitRectToCGGlobalRect(appKitFrame)
    }

    public func cgGlobalRectToGlobalAppKitRect(_ cgRect: CGRect) -> CGRect {
        let r = cgRect.standardized
        return CGRect(
            x: r.origin.x,
            y: primaryDisplayHeight - (r.origin.y + r.height),
            width: r.width,
            height: r.height
        )
    }

    public func globalAppKitRectToCGGlobalRect(_ akRect: CGRect) -> CGRect {
        let r = akRect.standardized
        return CGRect(
            x: r.origin.x,
            y: primaryDisplayHeight - (r.origin.y + r.height),
            width: r.width,
            height: r.height
        )
    }

    public func cgGlobalPointToGlobalAppKitPoint(_ cgPoint: CGPoint) -> CGPoint {
        CGPoint(x: cgPoint.x, y: primaryDisplayHeight - cgPoint.y)
    }

    public func globalAppKitPointToCGGlobalPoint(_ akPoint: CGPoint) -> CGPoint {
        CGPoint(x: akPoint.x, y: primaryDisplayHeight - akPoint.y)
    }

    public func globalAppKitRectToLocalAppKitRect(_ globalRect: CGRect) -> CGRect {
        let r = globalRect.standardized
        return CGRect(
            x: r.origin.x - appKitFrame.origin.x,
            y: r.origin.y - appKitFrame.origin.y,
            width: r.width,
            height: r.height
        )
    }

    public func localAppKitRectToGlobalAppKitRect(_ localRect: CGRect) -> CGRect {
        let r = localRect.standardized
        return CGRect(
            x: r.origin.x + appKitFrame.origin.x,
            y: r.origin.y + appKitFrame.origin.y,
            width: r.width,
            height: r.height
        )
    }

    public func localAppKitPointToPixelPoint(_ localPoint: CGPoint) -> CGPoint {
        CGPoint(
            x: localPoint.x * scaleFactor,
            y: (appKitFrame.height - localPoint.y) * scaleFactor
        )
    }

    public func localAppKitRectToPixelRect(_ localRect: CGRect) -> PixelRect {
        let r = localRect.standardized
        return PixelRect(
            x: r.origin.x * scaleFactor,
            y: (appKitFrame.height - (r.origin.y + r.height)) * scaleFactor,
            width: r.width * scaleFactor,
            height: r.height * scaleFactor
        )
    }

    public func pixelRectToLocalAppKitRect(_ pixelRect: PixelRect) -> CGRect {
        CGRect(
            x: pixelRect.x / scaleFactor,
            y: appKitFrame.height - (pixelRect.y + pixelRect.height) / scaleFactor,
            width: pixelRect.width / scaleFactor,
            height: pixelRect.height / scaleFactor
        )
    }
}
```

- [ ] **Step 4: Update temporary markers in dependent targets and run tests**

Remove `CanvasModelMarker.swift` and update `CaptureCoreMarker.swift` and `PinBoardMarker.swift` to reference `CanvasDocument` (or keep them until Tasks 4/5 replace them):

`Sources/CaptureCore/CaptureCoreMarker.swift`:
```swift
import CanvasModel
import CoreGraphics

public enum CaptureCoreModule {
    public static let sampleLogicalWidth = CanvasDocument(baseImageSize: CGSize(width: 200, height: 100), baseScaleFactor: 2.0).logicalSize.width
}
```

`Sources/PinBoard/PinBoardMarker.swift`:
```swift
import CanvasModel
import CoreGraphics

public enum PinBoardModule {
    public static let sampleLogicalWidth = CanvasDocument(baseImageSize: CGSize(width: 200, height: 100), baseScaleFactor: 2.0).logicalSize.width
}
```

`Sources/CanvasRender/CanvasRenderMarker.swift`:
```swift
import CaptureCore

public enum CanvasRenderModule {
    public static let sampleLogicalWidth = CaptureCoreModule.sampleLogicalWidth
}
```

`Sources/SnapSealApp/main.swift`:
```swift
import CanvasRender
import PinBoard

_ = CanvasRenderModule.sampleLogicalWidth
_ = PinBoardModule.sampleLogicalWidth
```

`Tests/CaptureCoreTests/SmokeTests.swift`:
```swift
import Testing
@testable import CaptureCore

@Test func captureCoreLoads() {
    #expect(CaptureCoreModule.sampleLogicalWidth == 100)
}
```

`Tests/PinBoardTests/SmokeTests.swift`:
```swift
import Testing
@testable import PinBoard

@Test func pinBoardLoads() {
    #expect(PinBoardModule.sampleLogicalWidth == 100)
}
```

`Tests/CanvasRenderTests/SmokeTests.swift`:
```swift
import Testing
@testable import CanvasRender

@Test func canvasRenderLoads() {
    #expect(CanvasRenderModule.sampleLogicalWidth == 100)
}
```

Run: `swift test --disable-xctest --enable-swift-testing`
Expected: PASS (all `CanvasModelTests` + smoke tests green).

- [ ] **Step 5: Commit**

```bash
git add -A
git commit -m "feat(model): add ImageBackingStore, CanvasDocument, and multi-display DisplayGeometry"
```

---

### Task 3: Local Stable Self-Signing & App Bundle Packaging Scripts

**Files:**
- Create: `packaging/Info.plist`
- Create: `packaging/SnapSeal.entitlements`
- Create: `scripts/setup-signing.sh`
- Create: `scripts/build-app.sh`

- [ ] **Step 1: Create `packaging/Info.plist` and `packaging/SnapSeal.entitlements` (zero network entitlements)**

`packaging/Info.plist`:
```xml
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>en</string>
    <key>CFBundleExecutable</key>
    <string>SnapSeal</string>
    <key>CFBundleIdentifier</key>
    <string>com.vanxq.SnapSeal</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>SnapSeal</string>
    <key>CFBundleDisplayName</key>
    <string>SnapSeal</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>0.1.0</string>
    <key>CFBundleVersion</key>
    <string>1</string>
    <key>LSMinimumSystemVersion</key>
    <string>14.0</string>
    <key>LSUIElement</key>
    <true/>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSScreenCaptureUsageDescription</key>
    <string>SnapSeal needs Screen Recording permission to capture frozen screenshots across your displays.</string>
    <key>NSPrincipalClass</key>
    <string>NSApplication</string>
</dict>
</plist>
```

`packaging/SnapSeal.entitlements`:
```xml
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>com.apple.security.app-sandbox</key>
    <false/>
</dict>
</plist>
```

- [ ] **Step 2: Create idempotent `scripts/setup-signing.sh`**

```bash
#!/usr/bin/env bash
set -euo pipefail

CERT_NAME="${SNAPSEAL_SIGN_IDENTITY:-SnapSeal Local CodeSign}"
KEYCHAIN="${HOME}/Library/Keychains/login.keychain-db"

if security find-identity -v -p codesigning "$KEYCHAIN" | grep -Fq "\"${CERT_NAME}\""; then
    echo "Code signing identity '${CERT_NAME}' already exists in ${KEYCHAIN}."
    exit 0
fi

OPENSSL_BIN="$(command -v openssl)"
TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

cat > "${TMP_DIR}/codesign.cnf" <<EOF
[req]
distinguished_name = req_distinguished_name
x509_extensions = v3_codesign
prompt = no

[req_distinguished_name]
CN = ${CERT_NAME}

[v3_codesign]
basicConstraints = critical, CA:false
keyUsage = critical, digitalSignature
extendedKeyUsage = critical, codeSigning
subjectKeyIdentifier = hash
EOF

"$OPENSSL_BIN" req -x509 -newkey rsa:2048 -nodes \
    -keyout "${TMP_DIR}/key.pem" \
    -out "${TMP_DIR}/cert.pem" \
    -days 3650 \
    -config "${TMP_DIR}/codesign.cnf"

P12_PASS="snapseal-local-import"
if "$OPENSSL_BIN" pkcs12 -help 2>&1 | grep -q -- "-legacy"; then
    "$OPENSSL_BIN" pkcs12 -export -legacy \
        -inkey "${TMP_DIR}/key.pem" \
        -in "${TMP_DIR}/cert.pem" \
        -out "${TMP_DIR}/cert.p12" \
        -passout "pass:${P12_PASS}"
else
    "$OPENSSL_BIN" pkcs12 -export \
        -inkey "${TMP_DIR}/key.pem" \
        -in "${TMP_DIR}/cert.pem" \
        -out "${TMP_DIR}/cert.p12" \
        -passout "pass:${P12_PASS}"
fi

security import "${TMP_DIR}/cert.p12" \
    -k "$KEYCHAIN" \
    -P "$P12_PASS" \
    -T /usr/bin/codesign \
    -T /usr/bin/security

echo "Marking '${CERT_NAME}' as trusted for code signing (macOS may prompt for your login password / Touch ID)..."
security add-trusted-cert -p codeSign -k "$KEYCHAIN" "${TMP_DIR}/cert.pem"

security find-identity -v -p codesigning "$KEYCHAIN" | grep -F "\"${CERT_NAME}\""
echo "Done: '${CERT_NAME}' is ready for stable TCC-preserving local builds."
```

- [ ] **Step 3: Create `scripts/build-app.sh` with stable Designated Requirement signing and atomic install**

```bash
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
```

- [ ] **Step 4: Make scripts executable and validate syntax + plist + smoke bundle**

Run:
```bash
chmod +x scripts/setup-signing.sh scripts/build-app.sh && \
bash -n scripts/setup-signing.sh && \
bash -n scripts/build-app.sh && \
plutil -lint packaging/Info.plist packaging/SnapSeal.entitlements && \
./scripts/build-app.sh --adhoc
```
Expected: Both scripts pass `bash -n`, both plists return `OK`, `dist/SnapSeal.app` builds, passes `codesign --verify --deep --strict`, and prints bundle size `< 5 MB`.

- [ ] **Step 5: Commit**

```bash
git add packaging scripts
git commit -m "chore(packaging): add TCC-preserving local self-signing and .app build scripts"
```

---

### Task 4: `CaptureCore` — Window Snapping Engine & Multi-Display ScreenCaptureKit Service

**Files:**
- Delete: `Sources/CaptureCore/CaptureCoreMarker.swift`
- Delete: `Tests/CaptureCoreTests/SmokeTests.swift`
- Create: `Sources/CaptureCore/WindowCandidate.swift`
- Create: `Sources/CaptureCore/WindowSnapEngine.swift`
- Create: `Sources/CaptureCore/DisplayCaptureService.swift`
- Create: `Tests/CaptureCoreTests/WindowSnapEngineTests.swift`

- [ ] **Step 1: Write failing tests in `Tests/CaptureCoreTests/WindowSnapEngineTests.swift`**

```swift
import CoreGraphics
import Testing
@testable import CanvasModel
@testable import CaptureCore

@Test func topMostWindowWinsAndOverlayWindowsAreIgnoredWhilePinsRemainCapturable() {
    let primaryHeight: CGFloat = 1296
    let display = DisplayGeometry(
        displayID: 1,
        appKitFrame: CGRect(x: 0, y: 0, width: 2304, height: 1296),
        scaleFactor: 2.0,
        primaryDisplayHeight: primaryHeight
    )

    let overlayWindow = WindowCandidate(
        windowID: 100,
        ownerPID: 999,
        ownerName: "SnapSeal",
        title: "SnapSealOverlay",
        cgBounds: CGRect(x: 0, y: 0, width: 2304, height: 1296),
        layer: 1000,
        alpha: 1.0
    )
    let pinWindow = WindowCandidate(
        windowID: 101,
        ownerPID: 999,
        ownerName: "SnapSeal",
        title: "SnapSealPin",
        cgBounds: CGRect(x: 200, y: 200, width: 300, height: 200),
        layer: 3,
        alpha: 1.0
    )
    let editorWindow = WindowCandidate(
        windowID: 200,
        ownerPID: 500,
        ownerName: "Terminal",
        title: "zsh",
        cgBounds: CGRect(x: 100, y: 100, width: 800, height: 600),
        layer: 0,
        alpha: 1.0
    )

    let engine = WindowSnapEngine(
        windows: [overlayWindow, pinWindow, editorWindow],
        excludedWindowIDs: [100]
    )

    // Point (250, 250) in CG global coords -> AppKit global (250, 1296 - 250 = 1046)
    let hitOnPin = engine.snapRectInLocalAppKit(
        forLocalPoint: CGPoint(x: 250, y: 1046),
        on: display,
        granularity: .window
    )
    #expect(hitOnPin == CGRect(x: 200, y: 1296 - 400, width: 300, height: 200))

    // Point (700, 500) in CG global coords -> AppKit global (700, 796) hits Terminal window
    let hitOnTerminal = engine.snapRectInLocalAppKit(
        forLocalPoint: CGPoint(x: 700, y: 796),
        on: display,
        granularity: .window
    )
    #expect(hitOnTerminal == CGRect(x: 100, y: 1296 - 700, width: 800, height: 600))
}

@Test func negativeOriginSecondaryDisplayWindowClipsToDisplayBounds() {
    let primaryHeight: CGFloat = 1296
    // Secondary display placed left of primary: AppKit x in [-1920, 0], y in [0, 1080]
    // In CG global coords: x in [-1920, 0], y in [1296 - 1080 = 216, 1296]
    let leftDisplay = DisplayGeometry(
        displayID: 2,
        appKitFrame: CGRect(x: -1920, y: 0, width: 1920, height: 1080),
        scaleFactor: 1.0,
        primaryDisplayHeight: primaryHeight
    )

    // Window spans partially across the boundary from x=-400 to x=+200, CG y in [316, 816]
    let spanningWindow = WindowCandidate(
        windowID: 300,
        ownerPID: 700,
        ownerName: "Safari",
        title: "Docs",
        cgBounds: CGRect(x: -400, y: 316, width: 600, height: 500),
        layer: 0,
        alpha: 1.0
    )

    let engine = WindowSnapEngine(windows: [spanningWindow], excludedWindowIDs: [])
    // Local point on leftDisplay: x=1700 -> global x=-220; y=700 -> global y=700 -> CG y=596
    let snapped = engine.snapRectInLocalAppKit(
        forLocalPoint: CGPoint(x: 1700, y: 700),
        on: leftDisplay,
        granularity: .window
    )
    // Clipped to leftDisplay: global AppKit x in [-400, 0], y in [1296-816=480, 1296-316=980]
    // Local on leftDisplay (origin -1920, 0): x=1520, y=480, width=400, height=500
    #expect(snapped == CGRect(x: 1520, y: 480, width: 400, height: 500))
}

@Test func fullDisplayGranularityReturnsEntireDisplayBounds() {
    let display = DisplayGeometry(
        displayID: 1,
        appKitFrame: CGRect(x: 0, y: 0, width: 1512, height: 982),
        scaleFactor: 2.0,
        primaryDisplayHeight: 982
    )
    let engine = WindowSnapEngine(windows: [], excludedWindowIDs: [])
    let full = engine.snapRectInLocalAppKit(
        forLocalPoint: CGPoint(x: 50, y: 50),
        on: display,
        granularity: .fullDisplay
    )
    #expect(full == CGRect(x: 0, y: 0, width: 1512, height: 982))
}

@Test func snapGranularityCyclesPredictablyWithAndWithoutAccessibility() {
    #expect(SnapGranularity.window.next(accessibilityEnabled: false) == .fullDisplay)
    #expect(SnapGranularity.fullDisplay.next(accessibilityEnabled: false) == .window)
    #expect(SnapGranularity.window.next(accessibilityEnabled: true) == .element)
    #expect(SnapGranularity.element.next(accessibilityEnabled: true) == .fullDisplay)
    #expect(SnapGranularity.fullDisplay.next(accessibilityEnabled: true) == .window)
}
```

- [ ] **Step 2: Run test to verify it fails**

Run: `swift test --disable-xctest --enable-swift-testing --filter CaptureCoreTests`
Expected: FAIL with missing types `WindowCandidate`, `WindowSnapEngine`, `SnapGranularity`.

- [ ] **Step 3: Implement `WindowCandidate.swift`, `WindowSnapEngine.swift`, and `DisplayCaptureService.swift`**

`Sources/CaptureCore/WindowCandidate.swift`:
```swift
import CoreGraphics
import Foundation

public enum SnapGranularity: Sendable, Equatable {
    case window
    case element
    case fullDisplay

    public func next(accessibilityEnabled: Bool) -> SnapGranularity {
        switch self {
        case .window:
            return accessibilityEnabled ? .element : .fullDisplay
        case .element:
            return .fullDisplay
        case .fullDisplay:
            return .window
        }
    }
}

public struct WindowCandidate: Sendable, Equatable {
    public let windowID: CGWindowID
    public let ownerPID: pid_t
    public let ownerName: String
    public let title: String
    /// CoreGraphics global coordinates (top-left of primary display, Y downward, logical pt).
    public let cgBounds: CGRect
    public let layer: Int
    public let alpha: Double

    public init(
        windowID: CGWindowID,
        ownerPID: pid_t,
        ownerName: String,
        title: String,
        cgBounds: CGRect,
        layer: Int,
        alpha: Double
    ) {
        self.windowID = windowID
        self.ownerPID = ownerPID
        self.ownerName = ownerName
        self.title = title
        self.cgBounds = cgBounds
        self.layer = layer
        self.alpha = alpha
    }
}
```

`Sources/CaptureCore/WindowSnapEngine.swift`:
```swift
import ApplicationServices
import CanvasModel
import CoreGraphics
import Foundation

public struct WindowSnapEngine: Sendable {
    public let windows: [WindowCandidate]
    public let excludedWindowIDs: Set<CGWindowID>

    public init(windows: [WindowCandidate], excludedWindowIDs: Set<CGWindowID>) {
        self.windows = windows
        self.excludedWindowIDs = excludedWindowIDs
    }

    /// Snapshots visible on-screen windows in front-to-back Z-order (< 1 ms).
    public static func snapshotVisibleWindows(excluding excludedWindowIDs: Set<CGWindowID>) -> WindowSnapEngine {
        let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        guard let rawList = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else {
            return WindowSnapEngine(windows: [], excludedWindowIDs: excludedWindowIDs)
        }

        var parsed: [WindowCandidate] = []
        parsed.reserveCapacity(rawList.count)

        for info in rawList {
            guard let idNumber = info[kCGWindowNumber as String] as? UInt32,
                  let boundsDict = info[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: boundsDict),
                  bounds.width >= 8,
                  bounds.height >= 8 else {
                continue
            }
            let alpha = (info[kCGWindowAlpha as String] as? Double) ?? 1.0
            let layer = (info[kCGWindowLayer as String] as? Int) ?? 0
            guard alpha > 0.01 else { continue }
            // Keep normal app windows (0) and floating pin panels (<= 25), skip menu/status/cursor overlays above floating range
            guard layer >= 0 && layer <= 25 else { continue }

            let ownerPID = (info[kCGWindowOwnerPID as String] as? pid_t) ?? 0
            let ownerName = (info[kCGWindowOwnerName as String] as? String) ?? ""
            let title = (info[kCGWindowName as String] as? String) ?? ""
            if ownerName == "Window Server" || ownerName == "Dock" && title.isEmpty {
                continue
            }

            parsed.append(WindowCandidate(
                windowID: CGWindowID(idNumber),
                ownerPID: ownerPID,
                ownerName: ownerName,
                title: title,
                cgBounds: bounds,
                layer: layer,
                alpha: alpha
            ))
        }

        return WindowSnapEngine(windows: parsed, excludedWindowIDs: excludedWindowIDs)
    }

    public func snapRectInLocalAppKit(
        forLocalPoint localPoint: CGPoint,
        on display: DisplayGeometry,
        granularity: SnapGranularity
    ) -> CGRect {
        let fullLocal = CGRect(origin: .zero, size: display.appKitFrame.size)
        guard granularity != .fullDisplay else {
            return fullLocal
        }

        let globalAppKitPoint = CGPoint(
            x: localPoint.x + display.appKitFrame.origin.x,
            y: localPoint.y + display.appKitFrame.origin.y
        )
        let cgPoint = display.globalAppKitPointToCGGlobalPoint(globalAppKitPoint)

        if granularity == .element, AXIsProcessTrusted(), let axCGRect = accessibilityElementRect(at: cgPoint) {
            let globalAppKitRect = display.cgGlobalRectToGlobalAppKitRect(axCGRect)
            let clipped = globalAppKitRect.intersection(display.appKitFrame)
            if !clipped.isNull, clipped.width >= 4, clipped.height >= 4 {
                return display.globalAppKitRectToLocalAppKitRect(clipped)
            }
        }

        for candidate in windows {
            guard !excludedWindowIDs.contains(candidate.windowID),
                  candidate.alpha > 0.01,
                  candidate.cgBounds.contains(cgPoint) else {
                continue
            }
            let globalAppKitRect = display.cgGlobalRectToGlobalAppKitRect(candidate.cgBounds)
            let clipped = globalAppKitRect.intersection(display.appKitFrame)
            if !clipped.isNull, clipped.width >= 4, clipped.height >= 4 {
                return display.globalAppKitRectToLocalAppKitRect(clipped)
            }
        }

        return fullLocal
    }

    private func accessibilityElementRect(at cgPoint: CGPoint) -> CGRect? {
        let systemWide = AXUIElementCreateSystemWide()
        var elementRef: AXUIElement?
        let status = AXUIElementCopyElementAtPosition(systemWide, Float(cgPoint.x), Float(cgPoint.y), &elementRef)
        guard status == .success, let element = elementRef else { return nil }

        var posValue: CFTypeRef?
        var sizeValue: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &posValue) == .success,
              AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &sizeValue) == .success,
              let posAX = posValue,
              let sizeAX = sizeValue,
              CFGetTypeID(posAX) == AXValueGetTypeID(),
              CFGetTypeID(sizeAX) == AXValueGetTypeID() else {
            return nil
        }

        var origin = CGPoint.zero
        var size = CGSize.zero
        guard AXValueGetValue(posAX as! AXValue, .cgPoint, &origin),
              AXValueGetValue(sizeAX as! AXValue, .cgSize, &size),
              size.width >= 4, size.height >= 4 else {
            return nil
        }
        return CGRect(origin: origin, size: size)
    }
}
```

`Sources/CaptureCore/DisplayCaptureService.swift`:
```swift
import AppKit
import ApplicationServices
import CanvasModel
import CoreGraphics
import Foundation
import ScreenCaptureKit

public struct CapturedDisplayFrame: Sendable {
    public let geometry: DisplayGeometry
    public let backingStore: ImageBackingStore

    public init(geometry: DisplayGeometry, backingStore: ImageBackingStore) {
        self.geometry = geometry
        self.backingStore = backingStore
    }
}

public struct CaptureSnapshot: Sendable {
    public let frames: [CapturedDisplayFrame]
    public let snapEngine: WindowSnapEngine
    public let accessibilityEnabled: Bool

    public init(
        frames: [CapturedDisplayFrame],
        snapEngine: WindowSnapEngine,
        accessibilityEnabled: Bool
    ) {
        self.frames = frames
        self.snapEngine = snapEngine
        self.accessibilityEnabled = accessibilityEnabled
    }
}

public enum CaptureError: Error, LocalizedError, Sendable {
    case screenRecordingDenied
    case noDisplaysFound
    case captureFailed(String)

    public var errorDescription: String? {
        switch self {
        case .screenRecordingDenied:
            return "Screen Recording permission is required to capture your displays."
        case .noDisplaysFound:
            return "No active displays were detected."
        case .captureFailed(let reason):
            return "Screen capture failed: \(reason)"
        }
    }
}

public struct DisplayCaptureService: Sendable {
    public init() {}

    public static func hasScreenRecordingPermission() -> Bool {
        CGPreflightScreenCaptureAccess()
    }

    @discardableResult
    public static func requestScreenRecordingPermission() -> Bool {
        CGRequestScreenCaptureAccess()
    }

    @MainActor
    public static func openScreenRecordingSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(url)
        }
    }

    @MainActor
    public static func currentDisplayGeometries() -> [DisplayGeometry] {
        let screens = NSScreen.screens
        guard let primary = screens.first(where: { $0.frame.origin == .zero }) ?? screens.first else {
            return []
        }
        let primaryHeight = primary.frame.height
        return screens.compactMap { screen in
            guard let idNumber = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else {
                return nil
            }
            return DisplayGeometry(
                displayID: CGDirectDisplayID(idNumber.uint32Value),
                appKitFrame: screen.frame,
                scaleFactor: screen.backingScaleFactor,
                primaryDisplayHeight: primaryHeight
            )
        }
    }

    /// Captures all connected displays at native HiDPI resolution concurrently, excluding only SnapSeal overlay windows
    /// so desktop pin panels remain visible in the frozen frame.
    public func captureAllDisplays(excludingOverlayWindowIDs excludedIDs: Set<CGWindowID>) async throws -> CaptureSnapshot {
        guard Self.hasScreenRecordingPermission() else {
            throw CaptureError.screenRecordingDenied
        }

        let geometries = await MainActor.run { Self.currentDisplayGeometries() }
        guard !geometries.isEmpty else {
            throw CaptureError.noDisplaysFound
        }

        let snapEngine = WindowSnapEngine.snapshotVisibleWindows(excluding: excludedIDs)
        let axEnabled = AXIsProcessTrusted()

        let shareable: SCShareableContent
        do {
            shareable = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        } catch {
            throw CaptureError.captureFailed(error.localizedDescription)
        }

        let scDisplaysByID = Dictionary(uniqueKeysWithValues: shareable.displays.map { ($0.displayID, $0) })
        let excludedSCWindows = shareable.windows.filter { excludedIDs.contains($0.windowID) }

        var frames: [CapturedDisplayFrame] = []
        frames.reserveCapacity(geometries.count)

        try await withThrowingTaskGroup(of: CapturedDisplayFrame?.self) { group in
            for geometry in geometries {
                guard let scDisplay = scDisplaysByID[geometry.displayID] else { continue }
                group.addTask {
                    let filter = SCContentFilter(display: scDisplay, excludingWindows: excludedSCWindows)
                    let config = SCStreamConfiguration()
                    config.width = Int(geometry.pixelSize.width)
                    config.height = Int(geometry.pixelSize.height)
                    config.scalesToFit = false
                    config.showsCursor = false
                    config.pixelFormat = kCVPixelFormatType_32BGRA

                    let cgImage = try await SCScreenshotManager.captureImage(
                        contentFilter: filter,
                        configuration: config
                    )
                    // Derive true scale factor from captured physical pixels vs AppKit logical points
                    let actualScale = max(1.0, CGFloat(cgImage.width) / max(1.0, geometry.appKitFrame.width))
                    let normalizedGeometry = DisplayGeometry(
                        displayID: geometry.displayID,
                        appKitFrame: geometry.appKitFrame,
                        scaleFactor: actualScale,
                        primaryDisplayHeight: geometry.primaryDisplayHeight
                    )
                    let backing = ImageBackingStore(cgImage: cgImage, scaleFactor: actualScale)
                    return CapturedDisplayFrame(geometry: normalizedGeometry, backingStore: backing)
                }
            }

            for try await frame in group {
                if let frame {
                    frames.append(frame)
                }
            }
        }

        guard !frames.isEmpty else {
            throw CaptureError.noDisplaysFound
        }

        return CaptureSnapshot(
            frames: frames,
            snapEngine: snapEngine,
            accessibilityEnabled: axEnabled
        )
    }
}
```

- [ ] **Step 4: Run tests to verify `CaptureCoreTests` passes**

Update `Sources/CanvasRender/CanvasRenderMarker.swift` temporarily to remove reference to deleted `CaptureCoreModule`:
```swift
import CaptureCore

public enum CanvasRenderModule {
    public static let defaultGranularity = SnapGranularity.window
}
```
Update `Sources/SnapSealApp/main.swift`:
```swift
import CanvasRender
import PinBoard

_ = CanvasRenderModule.defaultGranularity
_ = PinBoardModule.sampleLogicalWidth
```
Update `Tests/CanvasRenderTests/SmokeTests.swift`:
```swift
import Testing
@testable import CanvasRender
@testable import CaptureCore

@Test func canvasRenderLoads() {
    #expect(CanvasRenderModule.defaultGranularity == .window)
}
```

Run: `swift test --disable-xctest --enable-swift-testing`
Expected: PASS (all `CanvasModelTests` + `CaptureCoreTests` + remaining smoke tests green).

- [ ] **Step 5: Commit**

```bash
git add -A
git commit -m "feat(capture): add WindowSnapEngine and multi-display HiDPI ScreenCaptureKit service"
```

---

### Task 5: `PinBoard` Core — `PinBoardStore` State Machine & `ClipboardContentRenderer`

**Files:**
- Delete: `Sources/PinBoard/PinBoardMarker.swift`
- Delete: `Tests/PinBoardTests/SmokeTests.swift`
- Create: `Sources/PinBoard/PinItem.swift`
- Create: `Sources/PinBoard/PinBoardStore.swift`
- Create: `Sources/PinBoard/ClipboardContentRenderer.swift`
- Create: `Tests/PinBoardTests/PinBoardStoreTests.swift`
- Create: `Tests/PinBoardTests/ClipboardContentRendererTests.swift`

- [ ] **Step 1: Write failing tests for `PinBoardStore` and `ClipboardContentRenderer`**

`Tests/PinBoardTests/PinBoardStoreTests.swift`:
```swift
import CoreGraphics
import Foundation
import Testing
@testable import CanvasModel
@testable import PinBoard

private func makePinBacking(width: Int = 400, height: Int = 200, scale: CGFloat = 2.0) -> ImageBackingStore {
    let ctx = CGContext(
        data: nil,
        width: width,
        height: height,
        bitsPerComponent: 8,
        bytesPerRow: width * 4,
        space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    )!
    return ImageBackingStore(cgImage: ctx.makeImage()!, scaleFactor: scale)
}

@Test func zoomClampsAndAnchorsAroundCursorPoint() {
    var store = PinBoardStore()
    let backing = makePinBacking(width: 400, height: 200, scale: 2.0) // 200x100 logical
    let item = store.addPin(backingStore: backing, initialOrigin: CGPoint(x: 100, y: 100))

    // Anchor at window center (200, 150) in global coords, zoom from 1.0 -> 2.0
    let zoomed = store.adjustZoom(id: item.id, factor: 2.0, anchorGlobalPoint: CGPoint(x: 200, y: 150))!
    #expect(zoomed.zoom == 2.0)
    #expect(zoomed.lastFrameOnScreen == CGRect(x: 0, y: 100 - 50, width: 400, height: 200))

    // Extreme upper clamp 5.0
    let maxZoomed = store.adjustZoom(id: item.id, factor: 10.0, anchorGlobalPoint: CGPoint(x: 200, y: 150))!
    #expect(maxZoomed.zoom == PinItem.maxZoom)

    // Extreme lower clamp 0.05
    let minZoomed = store.adjustZoom(id: item.id, factor: 0.001, anchorGlobalPoint: CGPoint(x: 200, y: 150))!
    #expect(minZoomed.zoom == PinItem.minZoom)
}

@Test func opacityClampsBetween15And100Percent() {
    var store = PinBoardStore()
    let item = store.addPin(backingStore: makePinBacking(), initialOrigin: .zero)

    #expect(store.adjustOpacity(id: item.id, delta: -2.0)?.opacity == PinItem.minOpacity)
    #expect(store.adjustOpacity(id: item.id, delta: 2.0)?.opacity == PinItem.maxOpacity)
}

@Test func collapseShrinksTo48PtBadgeAndRestoresPreviousExpandedFrame() {
    var store = PinBoardStore()
    let item = store.addPin(backingStore: makePinBacking(width: 400, height: 200, scale: 2.0), initialOrigin: CGPoint(x: 100, y: 200))

    let collapsed = store.toggleCollapse(id: item.id)!
    #expect(collapsed.isCollapsed == true)
    #expect(collapsed.lastFrameOnScreen.size == CGSize(width: 48, height: 48))

    let restored = store.toggleCollapse(id: item.id)!
    #expect(restored.isCollapsed == false)
    #expect(restored.lastFrameOnScreen == CGRect(x: 100, y: 200, width: 200, height: 100))
}

@Test func clickThroughTogglesAndRestoresAllAtOnce() {
    var store = PinBoardStore()
    let a = store.addPin(backingStore: makePinBacking(), initialOrigin: .zero)
    let b = store.addPin(backingStore: makePinBacking(), initialOrigin: CGPoint(x: 50, y: 50))

    #expect(store.toggleClickThrough(id: a.id)?.isClickThrough == true)
    #expect(store.toggleClickThrough(id: b.id)?.isClickThrough == true)

    let restoredIDs = store.restoreAllClickThrough()
    #expect(Set(restoredIDs) == Set([a.id, b.id]))
    #expect(store.pin(for: a.id)?.isClickThrough == false)
    #expect(store.pin(for: b.id)?.isClickThrough == false)
}

@Test func recentlyClosedQueueCapsAt10AndReopensLIFO() {
    var store = PinBoardStore(maxClosedHistory: 10)
    var ids: [UUID] = []
    for i in 0..<12 {
        let p = store.addPin(backingStore: makePinBacking(), initialOrigin: CGPoint(x: CGFloat(i), y: 0))
        ids.append(p.id)
        store.closePin(id: p.id)
    }

    #expect(store.activePins.isEmpty)
    #expect(store.closedHistoryCount == 10)

    let reopenedLatest = store.reopenLastClosed()
    #expect(reopenedLatest?.id == ids[11])
    #expect(store.closedHistoryCount == 9)
    #expect(store.activePins.count == 1)
}
```

`Tests/PinBoardTests/ClipboardContentRendererTests.swift`:
```swift
import CoreGraphics
import Testing
@testable import PinBoard

@Test func hexColorParserRecognizes3And6And8DigitHex() {
    let red3 = ClipboardContentRenderer.parseHexColor("#F00")
    #expect(red3 != nil)
    #expect(abs((red3?.red ?? 0) - 1.0) < 0.01)
    #expect(abs((red3?.green ?? 1) - 0.0) < 0.01)

    let accent6 = ClipboardContentRenderer.parseHexColor("  #1E88E5 \n")
    #expect(accent6 != nil)
    #expect(abs((accent6?.blue ?? 0) - (0xE5 / 255.0)) < 0.01)

    #expect(ClipboardContentRenderer.parseHexColor("not-a-color") == nil)
    #expect(ClipboardContentRenderer.parseHexColor("#12345") == nil)
}

@Test func colorCardRendersAt2xRetinaScale() throws {
    let backing = try #require(ClipboardContentRenderer.renderTextOrColorCard("#3B82F6", darkMode: true))
    #expect(backing.scaleFactor == 2.0)
    #expect(backing.pixelSize.width >= 200)
    #expect(backing.pixelSize.height >= 120)
}

@Test func multilineTextCardRendersCrisp2xRetinaImage() throws {
    let code = """
    func greet(_ name: String) -> String {
        "Hello, \\(name)!"
    }
    """
    let backing = try #require(ClipboardContentRenderer.renderTextOrColorCard(code, darkMode: false))
    #expect(backing.scaleFactor == 2.0)
    #expect(backing.pixelSize.width > 100)
    #expect(backing.pixelSize.height > 60)
}
```

- [ ] **Step 2: Run tests to verify they fail**

Run: `swift test --disable-xctest --enable-swift-testing --filter PinBoardTests`
Expected: FAIL with missing types `PinBoardStore`, `PinItem`, `ClipboardContentRenderer`.

- [ ] **Step 3: Implement `PinItem.swift`, `PinBoardStore.swift`, and `ClipboardContentRenderer.swift`**

`Sources/PinBoard/PinItem.swift`:
```swift
import CanvasModel
import CoreGraphics
import Foundation

public struct PinItem: Sendable, Identifiable {
    public static let minZoom: CGFloat = 0.05
    public static let maxZoom: CGFloat = 5.0
    public static let minOpacity: CGFloat = 0.15
    public static let maxOpacity: CGFloat = 1.0
    public static let collapsedDimension: CGFloat = 48.0

    public let id: UUID
    public let backingStore: ImageBackingStore
    public var document: CanvasDocument
    public var zoom: CGFloat
    public var opacity: CGFloat
    public var isClickThrough: Bool
    public var isCollapsed: Bool
    public var isEditing: Bool
    public var lastFrameOnScreen: CGRect
    public var expandedFrameBeforeCollapse: CGRect?

    public init(
        id: UUID = UUID(),
        backingStore: ImageBackingStore,
        document: CanvasDocument? = nil,
        zoom: CGFloat = 1.0,
        opacity: CGFloat = 1.0,
        isClickThrough: Bool = false,
        isCollapsed: Bool = false,
        isEditing: Bool = false,
        lastFrameOnScreen: CGRect
    ) {
        self.id = id
        self.backingStore = backingStore
        self.document = document ?? CanvasDocument(
            baseImageSize: backingStore.pixelSize,
            baseScaleFactor: backingStore.scaleFactor
        )
        self.zoom = min(Self.maxZoom, max(Self.minZoom, zoom))
        self.opacity = min(Self.maxOpacity, max(Self.minOpacity, opacity))
        self.isClickThrough = isClickThrough
        self.isCollapsed = isCollapsed
        self.isEditing = isEditing
        self.lastFrameOnScreen = lastFrameOnScreen
        self.expandedFrameBeforeCollapse = nil
    }

    public var baseLogicalSize: CGSize {
        document.logicalSize
    }
}
```

`Sources/PinBoard/PinBoardStore.swift`:
```swift
import CanvasModel
import CoreGraphics
import Foundation

public struct PinBoardStore: Sendable {
    public private(set) var activePins: [PinItem] = []
    private var closedHistory: [PinItem] = []
    public let maxClosedHistory: Int

    public init(maxClosedHistory: Int = 10) {
        self.maxClosedHistory = max(1, maxClosedHistory)
    }

    public var closedHistoryCount: Int {
        closedHistory.count
    }

    public func pin(for id: UUID) -> PinItem? {
        activePins.first(where: { $0.id == id })
    }

    @discardableResult
    public mutating func addPin(
        backingStore: ImageBackingStore,
        document: CanvasDocument? = nil,
        initialOrigin: CGPoint
    ) -> PinItem {
        let doc = document ?? CanvasDocument(
            baseImageSize: backingStore.pixelSize,
            baseScaleFactor: backingStore.scaleFactor
        )
        let frame = CGRect(origin: initialOrigin, size: doc.logicalSize)
        let item = PinItem(
            backingStore: backingStore,
            document: doc,
            lastFrameOnScreen: frame
        )
        activePins.append(item)
        return item
    }

    public mutating func updateFrame(id: UUID, frame: CGRect) {
        guard let idx = activePins.firstIndex(where: { $0.id == id }) else { return }
        activePins[idx].lastFrameOnScreen = frame
    }

    @discardableResult
    public mutating func adjustZoom(
        id: UUID,
        factor: CGFloat,
        anchorGlobalPoint: CGPoint
    ) -> PinItem? {
        guard let idx = activePins.firstIndex(where: { $0.id == id }),
              !activePins[idx].isCollapsed else {
            return nil
        }

        let oldZoom = activePins[idx].zoom
        let newZoom = min(PinItem.maxZoom, max(PinItem.minZoom, oldZoom * factor))
        let oldFrame = activePins[idx].lastFrameOnScreen
        let newWidth = max(16, activePins[idx].baseLogicalSize.width * newZoom)
        let newHeight = max(16, activePins[idx].baseLogicalSize.height * newZoom)

        let relX = oldFrame.width > 0 ? (anchorGlobalPoint.x - oldFrame.origin.x) / oldFrame.width : 0.5
        let relY = oldFrame.height > 0 ? (anchorGlobalPoint.y - oldFrame.origin.y) / oldFrame.height : 0.5

        let newOrigin = CGPoint(
            x: anchorGlobalPoint.x - relX * newWidth,
            y: anchorGlobalPoint.y - relY * newHeight
        )
        activePins[idx].zoom = newZoom
        activePins[idx].lastFrameOnScreen = CGRect(origin: newOrigin, size: CGSize(width: newWidth, height: newHeight))
        return activePins[idx]
    }

    @discardableResult
    public mutating func adjustOpacity(id: UUID, delta: CGFloat) -> PinItem? {
        guard let idx = activePins.firstIndex(where: { $0.id == id }) else { return nil }
        let next = min(PinItem.maxOpacity, max(PinItem.minOpacity, activePins[idx].opacity + delta))
        activePins[idx].opacity = next
        return activePins[idx]
    }

    @discardableResult
    public mutating func toggleCollapse(id: UUID) -> PinItem? {
        guard let idx = activePins.firstIndex(where: { $0.id == id }) else { return nil }
        if activePins[idx].isCollapsed {
            activePins[idx].isCollapsed = false
            if let expanded = activePins[idx].expandedFrameBeforeCollapse {
                // Keep top-left corner anchored at current collapsed badge top-left
                let currentTop = activePins[idx].lastFrameOnScreen.maxY
                let currentLeft = activePins[idx].lastFrameOnScreen.minX
                activePins[idx].lastFrameOnScreen = CGRect(
                    x: currentLeft,
                    y: currentTop - expanded.height,
                    width: expanded.width,
                    height: expanded.height
                )
            }
            activePins[idx].expandedFrameBeforeCollapse = nil
        } else {
            let expanded = activePins[idx].lastFrameOnScreen
            activePins[idx].expandedFrameBeforeCollapse = expanded
            activePins[idx].isCollapsed = true
            let side = PinItem.collapsedDimension
            activePins[idx].lastFrameOnScreen = CGRect(
                x: expanded.minX,
                y: expanded.maxY - side,
                width: side,
                height: side
            )
        }
        return activePins[idx]
    }

    @discardableResult
    public mutating func toggleClickThrough(id: UUID) -> PinItem? {
        guard let idx = activePins.firstIndex(where: { $0.id == id }) else { return nil }
        activePins[idx].isClickThrough.toggle()
        return activePins[idx]
    }

    public mutating func restoreAllClickThrough() -> [UUID] {
        var restored: [UUID] = []
        for idx in activePins.indices where activePins[idx].isClickThrough {
            activePins[idx].isClickThrough = false
            restored.append(activePins[idx].id)
        }
        return restored
    }

    public mutating func closePin(id: UUID) {
        guard let idx = activePins.firstIndex(where: { $0.id == id }) else { return }
        var closed = activePins.remove(at: idx)
        closed.isClickThrough = false
        closedHistory.append(closed)
        if closedHistory.count > maxClosedHistory {
            closedHistory.removeFirst(closedHistory.count - maxClosedHistory)
        }
    }

    public mutating func reopenLastClosed() -> PinItem? {
        guard let item = closedHistory.popLast() else { return nil }
        activePins.append(item)
        return item
    }
}
```

`Sources/PinBoard/ClipboardContentRenderer.swift`:
```swift
import AppKit
import CanvasModel
import CoreGraphics
import Foundation

public struct ParsedHexColor: Sendable, Equatable {
    public let hexString: String
    public let red: CGFloat
    public let green: CGFloat
    public let blue: CGFloat
    public let alpha: CGFloat
}

public enum ClipboardContentRenderer {
    public static func parseHexColor(_ raw: String) -> ParsedHexColor? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("#") else { return nil }
        let hex = String(trimmed.dropFirst())
        guard hex.allSatisfy({ $0.isHexDigit }) else { return nil }

        let expanded: String
        switch hex.count {
        case 3:
            expanded = hex.map { "\($0)\($0)" }.joined() + "FF"
        case 6:
            expanded = hex + "FF"
        case 8:
            expanded = hex
        default:
            return nil
        }

        guard let value = UInt32(expanded, radix: 16) else { return nil }
        let r = CGFloat((value >> 24) & 0xFF) / 255.0
        let g = CGFloat((value >> 16) & 0xFF) / 255.0
        let b = CGFloat((value >> 8) & 0xFF) / 255.0
        let a = CGFloat(value & 0xFF) / 255.0
        return ParsedHexColor(
            hexString: "#\(hex.uppercased())",
            red: r,
            green: g,
            blue: b,
            alpha: a
        )
    }

    public static func renderTextOrColorCard(_ text: String, darkMode: Bool) -> ImageBackingStore? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        if let color = parseHexColor(trimmed) {
            return renderColorSwatchCard(color, darkMode: darkMode)
        }
        return renderTextCard(text, darkMode: darkMode)
    }

    private static func renderColorSwatchCard(_ color: ParsedHexColor, darkMode: Bool) -> ImageBackingStore? {
        let scale: CGFloat = 2.0
        let logicalSize = CGSize(width: 220, height: 112)
        let pixelW = Int(logicalSize.width * scale)
        let pixelH = Int(logicalSize.height * scale)

        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: pixelW,
            pixelsHigh: pixelH,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ) else { return nil }
        rep.size = logicalSize

        guard let nsContext = NSGraphicsContext(bitmapImageRep: rep) else { return nil }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = nsContext

        let bg = darkMode ? NSColor(calibratedWhite: 0.13, alpha: 1.0) : NSColor(calibratedWhite: 0.98, alpha: 1.0)
        let fg = darkMode ? NSColor(calibratedWhite: 0.95, alpha: 1.0) : NSColor(calibratedWhite: 0.12, alpha: 1.0)
        let subFg = darkMode ? NSColor(calibratedWhite: 0.68, alpha: 1.0) : NSColor(calibratedWhite: 0.42, alpha: 1.0)

        let cardPath = NSBezierPath(roundedRect: CGRect(origin: .zero, size: logicalSize), xRadius: 10, yRadius: 10)
        bg.setFill()
        cardPath.fill()

        let swatchRect = CGRect(x: 14, y: 44, width: logicalSize.width - 28, height: 54)
        let swatchPath = NSBezierPath(roundedRect: swatchRect, xRadius: 6, yRadius: 6)
        NSColor(calibratedRed: color.red, green: color.green, blue: color.blue, alpha: color.alpha).setFill()
        swatchPath.fill()
        NSColor(calibratedWhite: darkMode ? 1.0 : 0.0, alpha: 0.14).setStroke()
        swatchPath.lineWidth = 1
        swatchPath.stroke()

        let titleAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedSystemFont(ofSize: 13, weight: .semibold),
            .foregroundColor: fg
        ]
        let rgbLabel = String(
            format: "RGB(%d, %d, %d)",
            Int(round(color.red * 255)),
            Int(round(color.green * 255)),
            Int(round(color.blue * 255))
        )
        let subAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedSystemFont(ofSize: 11, weight: .regular),
            .foregroundColor: subFg
        ]
        (color.hexString as NSString).draw(at: CGPoint(x: 14, y: 20), withAttributes: titleAttrs)
        (rgbLabel as NSString).draw(at: CGPoint(x: 14, y: 6), withAttributes: subAttrs)

        NSGraphicsContext.restoreGraphicsState()

        guard let cgImage = rep.cgImage else { return nil }
        return ImageBackingStore(cgImage: cgImage, scaleFactor: scale)
    }

    private static func renderTextCard(_ text: String, darkMode: Bool) -> ImageBackingStore? {
        let scale: CGFloat = 2.0
        let padding: CGFloat = 16
        let maxContentWidth: CGFloat = 560
        let maxContentHeight: CGFloat = 460
        let isCodeLike = text.contains("\n") && (text.contains("{") || text.contains("func ") || text.contains("def ") || text.contains("  "))
        let font = isCodeLike
            ? NSFont.monospacedSystemFont(ofSize: 13, weight: .regular)
            : NSFont.systemFont(ofSize: 14, weight: .regular)

        let fg = darkMode ? NSColor(calibratedWhite: 0.94, alpha: 1.0) : NSColor(calibratedWhite: 0.12, alpha: 1.0)
        let bg = darkMode ? NSColor(calibratedWhite: 0.13, alpha: 0.98) : NSColor(calibratedWhite: 0.99, alpha: 0.98)

        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = 3
        let attrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: fg,
            .paragraphStyle: paragraph
        ]
        let attributed = NSAttributedString(string: text, attributes: attrs)
        let measured = attributed.boundingRect(
            with: CGSize(width: maxContentWidth, height: maxContentHeight),
            options: [.usesLineFragmentOrigin, .usesFontLeading]
        )

        let logicalSize = CGSize(
            width: ceil(max(120, min(maxContentWidth, measured.width)) + padding * 2),
            height: ceil(max(44, min(maxContentHeight, measured.height)) + padding * 2)
        )
        let pixelW = Int(logicalSize.width * scale)
        let pixelH = Int(logicalSize.height * scale)

        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: pixelW,
            pixelsHigh: pixelH,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ) else { return nil }
        rep.size = logicalSize

        guard let nsContext = NSGraphicsContext(bitmapImageRep: rep) else { return nil }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = nsContext

        let cardRect = CGRect(origin: .zero, size: logicalSize)
        bg.setFill()
        NSBezierPath(roundedRect: cardRect, xRadius: 8, yRadius: 8).fill()

        let textRect = cardRect.insetBy(dx: padding, dy: padding)
        attributed.draw(with: textRect, options: [.usesLineFragmentOrigin, .usesFontLeading])

        NSGraphicsContext.restoreGraphicsState()

        guard let cgImage = rep.cgImage else { return nil }
        return ImageBackingStore(cgImage: cgImage, scaleFactor: scale)
    }
}
```

- [ ] **Step 4: Update `Sources/SnapSealApp/main.swift` and run all tests**

`Sources/SnapSealApp/main.swift`:
```swift
import CanvasRender
import PinBoard

_ = CanvasRenderModule.defaultGranularity
_ = PinBoardStore()
```

Run: `swift test --disable-xctest --enable-swift-testing`
Expected: PASS (all `CanvasModelTests`, `CaptureCoreTests`, `PinBoardTests`, and `CanvasRenderTests` smoke green).

- [ ] **Step 5: Commit**

```bash
git add -A
git commit -m "feat(pinboard): add PinBoardStore state machine and 2x Retina ClipboardContentRenderer"
```

---

### Task 6: `PinBoard` UI — Snipaste-Grade `PinPanel` & `PinBoardController`

**Files:**
- Create: `Sources/PinBoard/PinPanel.swift`
- Create: `Sources/PinBoard/PinBoardController.swift`

- [ ] **Step 1: Implement `PinPanel.swift` (non-activating floating panel, cross-DPI size stability, zoom, opacity, collapse, click-through, copy/save/close)**

`Sources/PinBoard/PinPanel.swift`:
```swift
import AppKit
import CanvasModel
import CoreGraphics
import Foundation
import UniformTypeIdentifiers

@MainActor
protocol PinPanelDelegate: AnyObject {
    func pinPanelDidMove(_ panel: PinPanel, to frame: CGRect)
    func pinPanel(_ panel: PinPanel, didScrollZoomBy factor: CGFloat, anchorGlobalPoint: CGPoint)
    func pinPanel(_ panel: PinPanel, didAdjustOpacityBy delta: CGFloat)
    func pinPanelDidToggleCollapse(_ panel: PinPanel)
    func pinPanelDidToggleClickThrough(_ panel: PinPanel)
    func pinPanelDidRequestCopy(_ panel: PinPanel)
    func pinPanelDidRequestSave(_ panel: PinPanel)
    func pinPanelDidRequestClose(_ panel: PinPanel)
}

@MainActor
final class PinPanel: NSPanel {
    let pinID: UUID
    weak var pinDelegate: PinPanelDelegate?
    private let pinContentView: PinContentView
    private var backingObserver: NSObjectProtocol?
    private var lastLogicalSize: CGSize

    init(item: PinItem) {
        self.pinID = item.id
        self.lastLogicalSize = item.lastFrameOnScreen.size
        self.pinContentView = PinContentView(item: item)

        super.init(
            contentRect: item.lastFrameOnScreen,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )

        isFloatingPanel = true
        level = .floating
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        isMovableByWindowBackground = false
        hidesOnDeactivate = false
        acceptsMouseMovedEvents = true
        contentView = pinContentView

        pinContentView.panel = self
        apply(item: item)

        // Preserve logical visual size when dragged across 1x / 2x / 3x monitors.
        backingObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didChangeBackingPropertiesNotification,
            object: self,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                var fixedFrame = self.frame
                fixedFrame.size = self.lastLogicalSize
                self.setFrame(fixedFrame, display: true)
                self.pinContentView.needsDisplay = true
            }
        }
    }

    deinit {
        if let backingObserver {
            NotificationCenter.default.removeObserver(backingObserver)
        }
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    func apply(item: PinItem) {
        lastLogicalSize = item.lastFrameOnScreen.size
        setFrame(item.lastFrameOnScreen, display: true)
        alphaValue = item.opacity
        ignoresMouseEvents = item.isClickThrough
        pinContentView.update(item: item)
    }
}

@MainActor
final class PinContentView: NSView {
    weak var panel: PinPanel?
    private var item: PinItem
    private var dragStartMouseLocation: CGPoint?
    private var dragStartWindowOrigin: CGPoint?

    init(item: PinItem) {
        self.item = item
        super.init(frame: CGRect(origin: .zero, size: item.lastFrameOnScreen.size))
        wantsLayer = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var acceptsFirstResponder: Bool { true }

    func update(item: PinItem) {
        self.item = item
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        ctx.saveGState()

        let cornerRadius: CGFloat = item.isCollapsed ? 10.0 : 4.0
        let clipPath = CGPath(roundedRect: bounds, cornerWidth: cornerRadius, cornerHeight: cornerRadius, transform: nil)
        ctx.addPath(clipPath)
        ctx.clip()

        ctx.interpolationQuality = .high
        ctx.draw(item.backingStore.cgImage, in: bounds)

        if item.isClickThrough {
            ctx.setStrokeColor(NSColor.systemOrange.withAlphaComponent(0.85).cgColor)
            ctx.setLineWidth(2.0)
            ctx.setLineDash(phase: 0, lengths: [5, 4])
            ctx.stroke(bounds.insetBy(dx: 1, dy: 1))
        } else {
            ctx.setStrokeColor(NSColor.white.withAlphaComponent(0.28).cgColor)
            ctx.setLineWidth(1.0)
            ctx.stroke(bounds.insetBy(dx: 0.5, dy: 0.5))
        }

        ctx.restoreGState()
    }

    override func mouseDown(with event: NSEvent) {
        guard let panel else { return }
        panel.makeKeyAndOrderFront(nil)
        panel.makeFirstResponder(self)

        if event.clickCount == 2 {
            panel.pinDelegate?.pinPanelDidToggleCollapse(panel)
            return
        }

        dragStartMouseLocation = NSEvent.mouseLocation
        dragStartWindowOrigin = panel.frame.origin
    }

    override func mouseDragged(with event: NSEvent) {
        guard let panel,
              let startMouse = dragStartMouseLocation,
              let startOrigin = dragStartWindowOrigin else {
            return
        }
        let current = NSEvent.mouseLocation
        let nextOrigin = CGPoint(
            x: startOrigin.x + (current.x - startMouse.x),
            y: startOrigin.y + (current.y - startMouse.y)
        )
        panel.setFrameOrigin(nextOrigin)
        panel.pinDelegate?.pinPanelDidMove(panel, to: panel.frame)
    }

    override func mouseUp(with event: NSEvent) {
        dragStartMouseLocation = nil
        dragStartWindowOrigin = nil
    }

    override func scrollWheel(with event: NSEvent) {
        guard let panel else { return }
        let delta = event.scrollingDeltaY
        guard abs(delta) > 0.01 else { return }

        let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if modifiers.contains(.command) || modifiers.contains(.shift) {
            let opacityStep = (delta > 0 ? 0.05 : -0.05)
            panel.pinDelegate?.pinPanel(panel, didAdjustOpacityBy: opacityStep)
        } else {
            let zoomFactor: CGFloat = delta > 0 ? 1.08 : (1.0 / 1.08)
            panel.pinDelegate?.pinPanel(panel, didScrollZoomBy: zoomFactor, anchorGlobalPoint: NSEvent.mouseLocation)
        }
    }

    override func keyDown(with event: NSEvent) {
        guard let panel else { return }
        let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let chars = event.charactersIgnoringModifiers?.lowercased() ?? ""

        if event.keyCode == 53 { // Esc
            panel.pinDelegate?.pinPanelDidRequestClose(panel)
            return
        }
        if mods.contains(.command), chars == "c" {
            panel.pinDelegate?.pinPanelDidRequestCopy(panel)
            return
        }
        if mods.contains(.command), chars == "s" {
            panel.pinDelegate?.pinPanelDidRequestSave(panel)
            return
        }
        if mods.isEmpty, chars == "x" {
            panel.pinDelegate?.pinPanelDidToggleClickThrough(panel)
            return
        }
        super.keyDown(with: event)
    }

    override func rightMouseDown(with event: NSEvent) {
        guard let panel else { return }
        let menu = NSMenu()
        menu.addItem(withTitle: "Copy Image (⌘C)", action: #selector(menuCopy), keyEquivalent: "").target = self
        menu.addItem(withTitle: "Save PNG… (⌘S)", action: #selector(menuSave), keyEquivalent: "").target = self
        menu.addItem(.separator())
        menu.addItem(withTitle: item.isCollapsed ? "Expand" : "Collapse to Thumbnail", action: #selector(menuToggleCollapse), keyEquivalent: "").target = self
        menu.addItem(withTitle: "Enable Click-Through (X)", action: #selector(menuToggleClickThrough), keyEquivalent: "").target = self
        menu.addItem(.separator())
        menu.addItem(withTitle: "Close Pin (Esc)", action: #selector(menuClose), keyEquivalent: "").target = self
        NSMenu.popUpContextMenu(menu, with: event, for: self)
        _ = panel
    }

    @objc private func menuCopy() {
        guard let panel else { return }
        panel.pinDelegate?.pinPanelDidRequestCopy(panel)
    }

    @objc private func menuSave() {
        guard let panel else { return }
        panel.pinDelegate?.pinPanelDidRequestSave(panel)
    }

    @objc private func menuToggleCollapse() {
        guard let panel else { return }
        panel.pinDelegate?.pinPanelDidToggleCollapse(panel)
    }

    @objc private func menuToggleClickThrough() {
        guard let panel else { return }
        panel.pinDelegate?.pinPanelDidToggleClickThrough(panel)
    }

    @objc private func menuClose() {
        guard let panel else { return }
        panel.pinDelegate?.pinPanelDidRequestClose(panel)
    }
}
```

- [ ] **Step 2: Implement `PinBoardController.swift` (clipboard pinning, selection pinning, copy/save PNG, reopen closed, restore click-through)**

`Sources/PinBoard/PinBoardController.swift`:
```swift
import AppKit
import CanvasModel
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

@MainActor
public final class PinBoardController: NSObject, PinPanelDelegate {
    private var store = PinBoardStore(maxClosedHistory: 10)
    private var panelsByID: [UUID: PinPanel] = [:]

    public override init() {
        super.init()
    }

    public var activePinCount: Int { store.activePins.count }
    public var canReopenClosedPin: Bool { store.closedHistoryCount > 0 }
    public var clickThroughPinCount: Int { store.activePins.filter(\.isClickThrough).count }

    @discardableResult
    public func pin(
        backingStore: ImageBackingStore,
        document: CanvasDocument? = nil,
        atGlobalFrame globalFrame: CGRect? = nil
    ) -> UUID {
        let size = document?.logicalSize ?? backingStore.logicalSize
        let origin: CGPoint
        if let globalFrame {
            origin = globalFrame.origin
        } else {
            let mouse = NSEvent.mouseLocation
            origin = CGPoint(x: round(mouse.x - size.width / 2), y: round(mouse.y - size.height / 2))
        }

        let item = store.addPin(backingStore: backingStore, document: document, initialOrigin: origin)
        presentPanel(for: item)
        return item.id
    }

    @discardableResult
    public func pinFromPasteboard(_ pasteboard: NSPasteboard = .general) -> Bool {
        if let backing = extractImageBacking(from: pasteboard) {
            pin(backingStore: backing)
            return true
        }
        if let text = pasteboard.string(forType: .string) {
            let isDark = NSApp?.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            if let backing = ClipboardContentRenderer.renderTextOrColorCard(text, darkMode: isDark) {
                pin(backingStore: backing)
                return true
            }
        }
        return false
    }

    @discardableResult
    public func reopenLastClosed() -> Bool {
        guard let item = store.reopenLastClosed() else { return false }
        presentPanel(for: item)
        return true
    }

    public func restoreAllClickThrough() {
        let restoredIDs = store.restoreAllClickThrough()
        for id in restoredIDs {
            if let item = store.pin(for: id), let panel = panelsByID[id] {
                panel.apply(item: item)
            }
        }
    }

    private func presentPanel(for item: PinItem) {
        let panel = PinPanel(item: item)
        panel.pinDelegate = self
        panelsByID[item.id] = panel
        panel.orderFrontRegardless()
    }

    private func extractImageBacking(from pasteboard: NSPasteboard) -> ImageBackingStore? {
        if let pngData = pasteboard.data(forType: .png),
           let image = NSImage(data: pngData),
           let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil) {
            let scale = max(1.0, CGFloat(cgImage.width) / max(1.0, image.size.width))
            return ImageBackingStore(cgImage: cgImage, scaleFactor: scale)
        }
        if let tiffData = pasteboard.data(forType: .tiff),
           let rep = NSBitmapImageRep(data: tiffData),
           let cgImage = rep.cgImage {
            let scale = max(1.0, CGFloat(cgImage.width) / max(1.0, rep.size.width))
            return ImageBackingStore(cgImage: cgImage, scaleFactor: scale)
        }
        return nil
    }

    public static func copyImageToPasteboard(_ backing: ImageBackingStore, pasteboard: NSPasteboard = .general) {
        guard let pngData = encodePNG(backing.cgImage) else { return }
        pasteboard.clearContents()
        pasteboard.setData(pngData, forType: .png)
    }

    @discardableResult
    public static func saveImageToDesktopPNG(_ backing: ImageBackingStore) -> URL? {
        guard let pngData = encodePNG(backing.cgImage),
              let desktopURL = FileManager.default.urls(for: .desktopDirectory, in: .userDomainMask).first else {
            return nil
        }
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd_HHmmss"
        let filename = "SnapSeal_\(formatter.string(from: Date())).png"
        let targetURL = desktopURL.appendingPathComponent(filename)
        do {
            try pngData.write(to: targetURL, options: .atomic)
            return targetURL
        } catch {
            return nil
        }
    }

    public static func encodePNG(_ cgImage: CGImage) -> Data? {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            data as CFMutableData,
            UTType.png.identifier as CFString,
            1,
            nil
        ) else {
            return nil
        }
        CGImageDestinationAddImage(destination, cgImage, nil)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return data as Data
    }

    // MARK: - PinPanelDelegate

    func pinPanelDidMove(_ panel: PinPanel, to frame: CGRect) {
        store.updateFrame(id: panel.pinID, frame: frame)
    }

    func pinPanel(_ panel: PinPanel, didScrollZoomBy factor: CGFloat, anchorGlobalPoint: CGPoint) {
        guard let updated = store.adjustZoom(id: panel.pinID, factor: factor, anchorGlobalPoint: anchorGlobalPoint) else { return }
        panel.apply(item: updated)
    }

    func pinPanel(_ panel: PinPanel, didAdjustOpacityBy delta: CGFloat) {
        guard let updated = store.adjustOpacity(id: panel.pinID, delta: delta) else { return }
        panel.apply(item: updated)
    }

    func pinPanelDidToggleCollapse(_ panel: PinPanel) {
        guard let updated = store.toggleCollapse(id: panel.pinID) else { return }
        panel.apply(item: updated)
    }

    func pinPanelDidToggleClickThrough(_ panel: PinPanel) {
        guard let updated = store.toggleClickThrough(id: panel.pinID) else { return }
        panel.apply(item: updated)
    }

    func pinPanelDidRequestCopy(_ panel: PinPanel) {
        guard let item = store.pin(for: panel.pinID) else { return }
        Self.copyImageToPasteboard(item.backingStore)
    }

    func pinPanelDidRequestSave(_ panel: PinPanel) {
        guard let item = store.pin(for: panel.pinID) else { return }
        Self.saveImageToDesktopPNG(item.backingStore)
    }

    func pinPanelDidRequestClose(_ panel: PinPanel) {
        store.closePin(id: panel.pinID)
        panelsByID.removeValue(forKey: panel.pinID)
        panel.orderOut(nil)
        panel.close()
    }
}
```

- [ ] **Step 3: Verify build and all tests pass**

Run: `swift build && swift test --disable-xctest --enable-swift-testing`
Expected: PASS, exit code 0.

- [ ] **Step 4: Commit**

```bash
git add Sources/PinBoard
git commit -m "feat(pinboard): add non-activating floating PinPanel and PinBoardController"
```

---

### Task 7: `CanvasRender` Core — `OverlaySelectionState` & `LoupePixelSampler`

**Files:**
- Delete: `Sources/CanvasRender/CanvasRenderMarker.swift`
- Delete: `Tests/CanvasRenderTests/SmokeTests.swift`
- Create: `Sources/CanvasRender/OverlaySelectionState.swift`
- Create: `Sources/CanvasRender/LoupePixelSampler.swift`
- Create: `Tests/CanvasRenderTests/OverlaySelectionStateTests.swift`
- Create: `Tests/CanvasRenderTests/LoupePixelSamplerTests.swift`

- [ ] **Step 1: Write failing tests for `OverlaySelectionState` and `LoupePixelSampler`**

`Tests/CanvasRenderTests/OverlaySelectionStateTests.swift`:
```swift
import CoreGraphics
import Testing
@testable import CanvasRender
@testable import CaptureCore

@Test func clickOnHoveredWindowLocksSelectionWhileDragSwitchesToFreeform() {
    let bounds = CGRect(x: 0, y: 0, width: 1000, height: 600)
    var state = OverlaySelectionState(displayBounds: bounds)
    let hovered = CGRect(x: 100, y: 100, width: 400, height: 300)

    state.updateHover(point: CGPoint(x: 200, y: 200), snappedRect: hovered)
    state.beginPointerDown(at: CGPoint(x: 200, y: 200))
    state.endPointerUp(at: CGPoint(x: 201, y: 201))

    #expect(state.phase == .selected)
    #expect(state.selectionRect == hovered)

    // Starting over from hovering and dragging > 4pt switches to freeform box
    var dragState = OverlaySelectionState(displayBounds: bounds)
    dragState.updateHover(point: CGPoint(x: 200, y: 200), snappedRect: hovered)
    dragState.beginPointerDown(at: CGPoint(x: 200, y: 200))
    dragState.continuePointerDrag(to: CGPoint(x: 350, y: 280))
    dragState.endPointerUp(at: CGPoint(x: 350, y: 280))

    #expect(dragState.phase == .selected)
    #expect(dragState.selectionRect == CGRect(x: 200, y: 200, width: 150, height: 80))
}

@Test func arrowNudgeMovesSelectionBy1Or10PointsClampedToDisplay() {
    let bounds = CGRect(x: 0, y: 0, width: 500, height: 400)
    var state = OverlaySelectionState(displayBounds: bounds)
    state.setSelectedRect(CGRect(x: 450, y: 10, width: 40, height: 40))

    state.nudgeSelection(dx: 10, dy: -20)
    #expect(state.selectionRect == CGRect(x: 460, y: 0, width: 40, height: 40))

    state.nudgeSelection(dx: -1, dy: 1)
    #expect(state.selectionRect == CGRect(x: 459, y: 1, width: 40, height: 40))
}

@Test func handleResizeUpdatesSelectionWithoutInvertingBelowMinimum() {
    let bounds = CGRect(x: 0, y: 0, width: 1000, height: 600)
    var state = OverlaySelectionState(displayBounds: bounds)
    state.setSelectedRect(CGRect(x: 100, y: 100, width: 200, height: 150))

    let hitHandle = state.hitTestHandle(at: CGPoint(x: 300, y: 250))
    #expect(hitHandle == .topRight)

    state.beginPointerDown(at: CGPoint(x: 300, y: 250))
    state.continuePointerDrag(to: CGPoint(x: 420, y: 310))
    state.endPointerUp(at: CGPoint(x: 420, y: 310))

    #expect(state.selectionRect == CGRect(x: 100, y: 100, width: 320, height: 210))
}
```

`Tests/CanvasRenderTests/LoupePixelSamplerTests.swift`:
```swift
import CoreGraphics
import Testing
@testable import CanvasModel
@testable import CanvasRender

@Test func pixelSamplerReadsExactRGBAndHexFromCGImage() throws {
    let width = 10
    let height = 10
    let ctx = CGContext(
        data: nil,
        width: width,
        height: height,
        bitsPerComponent: 8,
        bytesPerRow: width * 4,
        space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    )!
    ctx.setFillColor(CGColor(red: 0x3B / 255.0, green: 0x82 / 255.0, blue: 0xF6 / 255.0, alpha: 1.0))
    ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))

    let backing = ImageBackingStore(cgImage: ctx.makeImage()!, scaleFactor: 2.0)
    let sample = try #require(LoupePixelSampler.sample(in: backing, atPixel: CGPoint(x: 5, y: 5)))
    #expect(sample.hexString == "#3B82F6")
    #expect(sample.red == 0x3B)
    #expect(sample.green == 0x82)
    #expect(sample.blue == 0xF6)
}
```

- [ ] **Step 2: Run tests to verify they fail**

Run: `swift test --disable-xctest --enable-swift-testing --filter CanvasRenderTests`
Expected: FAIL with missing types `OverlaySelectionState`, `LoupePixelSampler`.

- [ ] **Step 3: Implement `OverlaySelectionState.swift` and `LoupePixelSampler.swift`**

`Sources/CanvasRender/OverlaySelectionState.swift`:
```swift
import CaptureCore
import CoreGraphics
import Foundation

public enum SelectionHandle: CaseIterable, Sendable, Equatable {
    case topLeft, topCenter, topRight
    case middleLeft, middleRight
    case bottomLeft, bottomCenter, bottomRight
}

public enum SelectionPhase: Sendable, Equatable {
    case hovering
    case draggingFreeform
    case selected
    case movingSelection
    case resizingHandle(SelectionHandle)
}

public struct OverlaySelectionState: Sendable, Equatable {
    public let displayBounds: CGRect
    public var phase: SelectionPhase = .hovering
    public var granularity: SnapGranularity = .window
    public var cursorLocalPoint: CGPoint = .zero
    public var hoveredRect: CGRect = .zero
    public var selectionRect: CGRect?

    private var dragOriginPoint: CGPoint = .zero
    private var initialRectBeforeDrag: CGRect = .zero
    private var didExceedClickThreshold: Bool = false

    public init(displayBounds: CGRect) {
        self.displayBounds = displayBounds
    }

    public var activeHighlightRect: CGRect? {
        switch phase {
        case .hovering:
            return hoveredRect.isEmpty ? nil : hoveredRect
        case .draggingFreeform, .selected, .movingSelection, .resizingHandle:
            return selectionRect
        }
    }

    public mutating func setSelectedRect(_ rect: CGRect) {
        selectionRect = clampRect(rect.standardized)
        phase = .selected
    }

    public mutating func updateHover(point: CGPoint, snappedRect: CGRect) {
        cursorLocalPoint = point
        if phase == .hovering {
            hoveredRect = clampRect(snappedRect)
        }
    }

    public mutating func cycleGranularity(accessibilityEnabled: Bool) {
        granularity = granularity.next(accessibilityEnabled: accessibilityEnabled)
    }

    public func hitTestHandle(at point: CGPoint, tolerance: CGFloat = 8.0) -> SelectionHandle? {
        guard let rect = selectionRect else { return nil }
        for handle in SelectionHandle.allCases {
            let center = handleCenter(for: handle, in: rect)
            if hypot(point.x - center.x, point.y - center.y) <= tolerance {
                return handle
            }
        }
        return nil
    }

    public func handleCenter(for handle: SelectionHandle, in rect: CGRect) -> CGPoint {
        switch handle {
        case .topLeft: return CGPoint(x: rect.minX, y: rect.maxY)
        case .topCenter: return CGPoint(x: rect.midX, y: rect.maxY)
        case .topRight: return CGPoint(x: rect.maxX, y: rect.maxY)
        case .middleLeft: return CGPoint(x: rect.minX, y: rect.midY)
        case .middleRight: return CGPoint(x: rect.maxX, y: rect.midY)
        case .bottomLeft: return CGPoint(x: rect.minX, y: rect.minY)
        case .bottomCenter: return CGPoint(x: rect.midX, y: rect.minY)
        case .bottomRight: return CGPoint(x: rect.maxX, y: rect.minY)
        }
    }

    public mutating func beginPointerDown(at point: CGPoint) {
        cursorLocalPoint = point
        dragOriginPoint = point
        didExceedClickThreshold = false

        if phase == .selected, let rect = selectionRect {
            if let handle = hitTestHandle(at: point) {
                initialRectBeforeDrag = rect
                phase = .resizingHandle(handle)
                return
            }
            if rect.contains(point) {
                initialRectBeforeDrag = rect
                phase = .movingSelection
                return
            }
        }

        initialRectBeforeDrag = hoveredRect
        phase = .draggingFreeform
        selectionRect = CGRect(origin: point, size: .zero)
    }

    public mutating func continuePointerDrag(to point: CGPoint) {
        cursorLocalPoint = point
        switch phase {
        case .draggingFreeform:
            if hypot(point.x - dragOriginPoint.x, point.y - dragOriginPoint.y) >= 4.0 {
                didExceedClickThreshold = true
            }
            let raw = CGRect(
                x: min(dragOriginPoint.x, point.x),
                y: min(dragOriginPoint.y, point.y),
                width: abs(point.x - dragOriginPoint.x),
                height: abs(point.y - dragOriginPoint.y)
            )
            selectionRect = clampRect(raw)

        case .movingSelection:
            let dx = point.x - dragOriginPoint.x
            let dy = point.y - dragOriginPoint.y
            var moved = initialRectBeforeDrag.offsetBy(dx: dx, dy: dy)
            moved.origin.x = max(displayBounds.minX, min(displayBounds.maxX - moved.width, moved.origin.x))
            moved.origin.y = max(displayBounds.minY, min(displayBounds.maxY - moved.height, moved.origin.y))
            selectionRect = moved

        case .resizingHandle(let handle):
            selectionRect = resizedRect(from: initialRectBeforeDrag, handle: handle, to: point)

        case .hovering, .selected:
            break
        }
    }

    public mutating func endPointerUp(at point: CGPoint) {
        cursorLocalPoint = point
        switch phase {
        case .draggingFreeform:
            if !didExceedClickThreshold, !initialRectBeforeDrag.isEmpty {
                selectionRect = clampRect(initialRectBeforeDrag)
                phase = .selected
            } else if let rect = selectionRect, rect.width >= 4, rect.height >= 4 {
                selectionRect = clampRect(rect)
                phase = .selected
            } else {
                selectionRect = nil
                phase = .hovering
            }
        case .movingSelection, .resizingHandle:
            phase = .selected
        case .hovering, .selected:
            break
        }
    }

    public mutating func nudgeSelection(dx: CGFloat, dy: CGFloat) {
        guard phase == .selected, var rect = selectionRect else { return }
        rect.origin.x = max(displayBounds.minX, min(displayBounds.maxX - rect.width, rect.origin.x + dx))
        rect.origin.y = max(displayBounds.minY, min(displayBounds.maxY - rect.height, rect.origin.y + dy))
        selectionRect = rect
    }

    private func clampRect(_ rect: CGRect) -> CGRect {
        let clamped = rect.standardized.intersection(displayBounds)
        return clamped.isNull ? .zero : clamped
    }

    private func resizedRect(from base: CGRect, handle: SelectionHandle, to point: CGPoint) -> CGRect {
        let minDim: CGFloat = 4
        var minX = base.minX
        var maxX = base.maxX
        var minY = base.minY
        var maxY = base.maxY

        let cx = max(displayBounds.minX, min(displayBounds.maxX, point.x))
        let cy = max(displayBounds.minY, min(displayBounds.maxY, point.y))

        switch handle {
        case .topLeft:
            minX = min(cx, maxX - minDim)
            maxY = max(cy, minY + minDim)
        case .topCenter:
            maxY = max(cy, minY + minDim)
        case .topRight:
            maxX = max(cx, minX + minDim)
            maxY = max(cy, minY + minDim)
        case .middleLeft:
            minX = min(cx, maxX - minDim)
        case .middleRight:
            maxX = max(cx, minX + minDim)
        case .bottomLeft:
            minX = min(cx, maxX - minDim)
            minY = min(cy, maxY - minDim)
        case .bottomCenter:
            minY = min(cy, maxY - minDim)
        case .bottomRight:
            maxX = max(cx, minX + minDim)
            minY = min(cy, maxY - minDim)
        }

        return CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
    }
}
```

`Sources/CanvasRender/LoupePixelSampler.swift`:
```swift
import CanvasModel
import CoreGraphics
import Foundation

public struct SampledPixelColor: Sendable, Equatable {
    public let red: UInt8
    public let green: UInt8
    public let blue: UInt8

    public var hexString: String {
        String(format: "#%02X%02X%02X", red, green, blue)
    }
}

public enum LoupePixelSampler {
    /// Samples a single pixel from `backingStore` in top-left Image Pixel Space.
    public static func sample(in backingStore: ImageBackingStore, atPixel pixelPoint: CGPoint) -> SampledPixelColor? {
        let maxW = backingStore.cgImage.width
        let maxH = backingStore.cgImage.height
        guard maxW > 0, maxH > 0 else { return nil }

        let x = max(0, min(maxW - 1, Int(floor(pixelPoint.x))))
        let y = max(0, min(maxH - 1, Int(floor(pixelPoint.y))))

        guard let onePx = backingStore.cgImage.cropping(to: CGRect(x: x, y: y, width: 1, height: 1)) else {
            return nil
        }

        var rgba: [UInt8] = [0, 0, 0, 0]
        guard let ctx = CGContext(
            data: &rgba,
            width: 1,
            height: 1,
            bitsPerComponent: 8,
            bytesPerRow: 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return nil
        }
        ctx.draw(onePx, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        return SampledPixelColor(red: rgba[0], green: rgba[1], blue: rgba[2])
    }
}
```

- [ ] **Step 4: Update `Sources/SnapSealApp/main.swift` and run all tests**

`Sources/SnapSealApp/main.swift`:
```swift
import CanvasRender
import CoreGraphics
import PinBoard

_ = OverlaySelectionState(displayBounds: CGRect(x: 0, y: 0, width: 100, height: 100))
_ = PinBoardStore()
```

Run: `swift test --disable-xctest --enable-swift-testing`
Expected: PASS (all 4 test suites passing!).

- [ ] **Step 5: Commit**

```bash
git add -A
git commit -m "feat(render): add OverlaySelectionState and LoupePixelSampler"
```

---

### Task 8: `CanvasRender` UI — Frozen Multi-Display `CaptureOverlayWindow`, Pixel Loupe & `CaptureSessionCoordinator`

**Files:**
- Create: `Sources/CanvasRender/CaptureOverlayView.swift`
- Create: `Sources/CanvasRender/CaptureOverlayWindow.swift`
- Create: `Sources/CanvasRender/CaptureSessionCoordinator.swift`

- [ ] **Step 1: Implement `CaptureOverlayView.swift`**

`Sources/CanvasRender/CaptureOverlayView.swift`:
```swift
import AppKit
import CanvasModel
import CaptureCore
import CoreGraphics
import Foundation

@MainActor
protocol CaptureOverlayViewDelegate: AnyObject {
    func overlayViewDidBecomeActive(_ view: CaptureOverlayView)
    func overlayView(_ view: CaptureOverlayView, didCompleteCopy backing: ImageBackingStore)
    func overlayView(_ view: CaptureOverlayView, didCompleteSave backing: ImageBackingStore)
    func overlayView(_ view: CaptureOverlayView, didCompletePin backing: ImageBackingStore, globalFrame: CGRect)
    func overlayView(_ view: CaptureOverlayView, didCopyHex hex: String)
    func overlayViewDidCancel(_ view: CaptureOverlayView)
}

@MainActor
final class CaptureOverlayView: NSView {
    let frameData: CapturedDisplayFrame
    private let snapEngine: WindowSnapEngine
    private let accessibilityEnabled: Bool
    private(set) var state: OverlaySelectionState
    private var currentSampledColor: SampledPixelColor?
    private var trackingAreaRef: NSTrackingArea?
    weak var delegate: CaptureOverlayViewDelegate?

    init(
        frameData: CapturedDisplayFrame,
        snapEngine: WindowSnapEngine,
        accessibilityEnabled: Bool
    ) {
        self.frameData = frameData
        self.snapEngine = snapEngine
        self.accessibilityEnabled = accessibilityEnabled
        let localBounds = CGRect(origin: .zero, size: frameData.geometry.appKitFrame.size)
        self.state = OverlaySelectionState(displayBounds: localBounds)
        super.init(frame: localBounds)
        wantsLayer = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var acceptsFirstResponder: Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingAreaRef {
            removeTrackingArea(existing)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseMoved, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingAreaRef = area
    }

    func resetToHovering() {
        state = OverlaySelectionState(displayBounds: bounds)
        needsDisplay = true
    }

    func currentCroppedSelection() -> (ImageBackingStore, CGRect)? {
        guard let localRect = state.selectionRect ?? (state.phase == .hovering ? state.activeHighlightRect : nil),
              localRect.width >= 2, localRect.height >= 2 else {
            return nil
        }
        let pixelRect = frameData.geometry.localAppKitRectToPixelRect(localRect)
        guard let cropped = frameData.backingStore.cropped(to: pixelRect) else {
            return nil
        }
        let globalFrame = frameData.geometry.localAppKitRectToGlobalAppKitRect(localRect)
        return (cropped, globalFrame)
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }

        // 1. Draw frozen native-resolution screen capture
        ctx.interpolationQuality = .none
        ctx.draw(frameData.backingStore.cgImage, in: bounds)

        // 2. Dim outside active highlight / selection rect
        ctx.saveGState()
        ctx.setFillColor(NSColor.black.withAlphaComponent(0.38).cgColor)
        if let activeRect = state.activeHighlightRect, !activeRect.isEmpty {
            let maskPath = CGMutablePath()
            maskPath.addRect(bounds)
            maskPath.addRect(activeRect)
            ctx.addPath(maskPath)
            ctx.fillPath(using: .evenOdd)

            // Crisp selection / window highlight border
            let borderColor = (state.phase == .hovering)
                ? NSColor.systemCyan.withAlphaComponent(0.95)
                : NSColor.systemBlue
            ctx.setStrokeColor(borderColor.cgColor)
            ctx.setLineWidth(state.phase == .hovering ? 2.5 : 1.5)
            ctx.stroke(activeRect.insetBy(dx: 0.75, dy: 0.75))

            if state.phase == .selected || state.phase == .movingSelection || isResizing {
                drawHandles(in: activeRect, ctx: ctx)
            }
            drawDimensionsBadge(for: activeRect)
        } else {
            ctx.fill(bounds)
        }
        ctx.restoreGState()

        // 3. Draw minimal pixel loupe while hovering or dragging
        if state.phase == .hovering || state.phase == .draggingFreeform {
            drawLoupe(near: state.cursorLocalPoint, ctx: ctx)
        }
    }

    private var isResizing: Bool {
        if case .resizingHandle = state.phase { return true }
        return false
    }

    private func drawHandles(in rect: CGRect, ctx: CGContext) {
        let size: CGFloat = 7.0
        for handle in SelectionHandle.allCases {
            let c = state.handleCenter(for: handle, in: rect)
            let box = CGRect(x: c.x - size / 2, y: c.y - size / 2, width: size, height: size)
            ctx.setFillColor(NSColor.white.cgColor)
            ctx.fill(box)
            ctx.setStrokeColor(NSColor.systemBlue.cgColor)
            ctx.setLineWidth(1.2)
            ctx.stroke(box)
        }
    }

    private func drawDimensionsBadge(for rect: CGRect) {
        let pxRect = frameData.geometry.localAppKitRectToPixelRect(rect)
        let label = "\(Int(round(pxRect.width))) × \(Int(round(pxRect.height))) px"
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedSystemFont(ofSize: 11, weight: .medium),
            .foregroundColor: NSColor.white
        ]
        let textSize = (label as NSString).size(withAttributes: attrs)
        let badgeSize = CGSize(width: textSize.width + 14, height: textSize.height + 6)
        let y = rect.maxY + 6 + badgeSize.height <= bounds.maxY ? rect.maxY + 6 : max(6, rect.maxY - badgeSize.height - 6)
        let x = min(max(6, rect.minX), bounds.maxX - badgeSize.width - 6)
        let badgeRect = CGRect(origin: CGPoint(x: x, y: y), size: badgeSize)

        NSColor.black.withAlphaComponent(0.75).setFill()
        NSBezierPath(roundedRect: badgeRect, xRadius: 5, yRadius: 5).fill()
        (label as NSString).draw(at: CGPoint(x: badgeRect.minX + 7, y: badgeRect.minY + 3), withAttributes: attrs)
    }

    private func drawLoupe(near cursor: CGPoint, ctx: CGContext) {
        let loupeW: CGFloat = 136
        let previewH: CGFloat = 92
        let infoH: CGFloat = 40
        let totalH = previewH + infoH

        var originX = cursor.x + 20
        var originY = cursor.y - totalH - 20
        if originX + loupeW > bounds.maxX - 8 { originX = cursor.x - loupeW - 20 }
        if originY < 8 { originY = cursor.y + 20 }
        let box = CGRect(x: originX, y: originY, width: loupeW, height: totalH)

        ctx.saveGState()
        let clipPath = CGPath(roundedRect: box, cornerWidth: 8, cornerHeight: 8, transform: nil)
        ctx.addPath(clipPath)
        ctx.clip()

        let previewRect = CGRect(x: box.minX, y: box.minY + infoH, width: loupeW, height: previewH)
        let pxCenter = frameData.geometry.localAppKitPointToPixelPoint(cursor)
        let sampleSpan: CGFloat = 17
        let cropRect = CGRect(
            x: floor(pxCenter.x - sampleSpan / 2),
            y: floor(pxCenter.y - sampleSpan / 2),
            width: sampleSpan,
            height: sampleSpan
        )
        if let zoomed = frameData.backingStore.cgImage.cropping(to: cropRect) {
            ctx.interpolationQuality = .none
            ctx.draw(zoomed, in: previewRect)
        }

        // Crosshair at preview center
        ctx.setStrokeColor(NSColor.systemCyan.withAlphaComponent(0.9).cgColor)
        ctx.setLineWidth(1.0)
        ctx.move(to: CGPoint(x: previewRect.midX, y: previewRect.minY))
        ctx.addLine(to: CGPoint(x: previewRect.midX, y: previewRect.maxY))
        ctx.move(to: CGPoint(x: previewRect.minX, y: previewRect.midY))
        ctx.addLine(to: CGPoint(x: previewRect.maxX, y: previewRect.midY))
        ctx.strokePath()

        // Info footer
        let infoRect = CGRect(x: box.minX, y: box.minY, width: loupeW, height: infoH)
        ctx.setFillColor(NSColor(calibratedWhite: 0.10, alpha: 0.92).cgColor)
        ctx.fill(infoRect)

        let hex = currentSampledColor?.hexString ?? "#------"
        let line1 = "\(Int(round(pxCenter.x))), \(Int(round(pxCenter.y)))  \(hex)"
        let line2 = "C: Copy HEX  Tab: Snap"
        let attrs1: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedSystemFont(ofSize: 10.5, weight: .semibold),
            .foregroundColor: NSColor.white
        ]
        let attrs2: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 9.5, weight: .regular),
            .foregroundColor: NSColor(calibratedWhite: 0.72, alpha: 1.0)
        ]
        (line1 as NSString).draw(at: CGPoint(x: infoRect.minX + 8, y: infoRect.minY + 21), withAttributes: attrs1)
        (line2 as NSString).draw(at: CGPoint(x: infoRect.minX + 8, y: infoRect.minY + 6), withAttributes: attrs2)

        ctx.restoreGState()

        ctx.setStrokeColor(NSColor.white.withAlphaComponent(0.35).cgColor)
        ctx.setLineWidth(1.0)
        ctx.addPath(clipPath)
        ctx.strokePath()
    }

    private func refreshHover(at localPoint: CGPoint) {
        let snapped = snapEngine.snapRectInLocalAppKit(
            forLocalPoint: localPoint,
            on: frameData.geometry,
            granularity: state.granularity
        )
        state.updateHover(point: localPoint, snappedRect: snapped)
        let pixelPt = frameData.geometry.localAppKitPointToPixelPoint(localPoint)
        currentSampledColor = LoupePixelSampler.sample(in: frameData.backingStore, atPixel: pixelPt)
        needsDisplay = true
    }

    override func mouseMoved(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        if state.phase == .hovering {
            delegate?.overlayViewDidBecomeActive(self)
            refreshHover(at: pt)
        }
    }

    override func mouseDown(with event: NSEvent) {
        delegate?.overlayViewDidBecomeActive(self)
        window?.makeKeyAndOrderFront(nil)
        window?.makeFirstResponder(self)

        let pt = convert(event.locationInWindow, from: nil)
        if event.clickCount == 2, state.phase == .selected, let rect = state.selectionRect, rect.contains(pt) {
            if let (cropped, _) = currentCroppedSelection() {
                delegate?.overlayView(self, didCompleteCopy: cropped)
            }
            return
        }
        if state.phase == .hovering {
            refreshHover(at: pt)
        }
        state.beginPointerDown(at: pt)
        needsDisplay = true
    }

    override func mouseDragged(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        state.continuePointerDrag(to: pt)
        let pixelPt = frameData.geometry.localAppKitPointToPixelPoint(pt)
        currentSampledColor = LoupePixelSampler.sample(in: frameData.backingStore, atPixel: pixelPt)
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        let pt = convert(event.locationInWindow, from: nil)
        state.endPointerUp(at: pt)
        needsDisplay = true
    }

    override func keyDown(with event: NSEvent) {
        let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let chars = event.charactersIgnoringModifiers?.lowercased() ?? ""

        switch event.keyCode {
        case 53: // Esc
            delegate?.overlayViewDidCancel(self)
            return
        case 48: // Tab
            state.cycleGranularity(accessibilityEnabled: accessibilityEnabled)
            refreshHover(at: state.cursorLocalPoint)
            return
        case 36, 76: // Return / Enter
            if let (cropped, _) = currentCroppedSelection() {
                delegate?.overlayView(self, didCompleteCopy: cropped)
            }
            return
        case 123: // Left
            state.nudgeSelection(dx: mods.contains(.shift) ? -10 : -1, dy: 0)
            needsDisplay = true
            return
        case 124: // Right
            state.nudgeSelection(dx: mods.contains(.shift) ? 10 : 1, dy: 0)
            needsDisplay = true
            return
        case 125: // Down
            state.nudgeSelection(dx: 0, dy: mods.contains(.shift) ? -10 : -1)
            needsDisplay = true
            return
        case 126: // Up
            state.nudgeSelection(dx: 0, dy: mods.contains(.shift) ? 10 : 1)
            needsDisplay = true
            return
        default:
            break
        }

        if mods.contains(.command), chars == "c" {
            if let (cropped, _) = currentCroppedSelection() {
                delegate?.overlayView(self, didCompleteCopy: cropped)
            }
            return
        }
        if mods.contains(.command), chars == "s" {
            if let (cropped, _) = currentCroppedSelection() {
                delegate?.overlayView(self, didCompleteSave: cropped)
            }
            return
        }
        if mods.isEmpty, chars == "c" {
            if let hex = currentSampledColor?.hexString {
                delegate?.overlayView(self, didCopyHex: hex)
            }
            return
        }
        if mods.isEmpty, chars == "t" {
            if let (cropped, globalFrame) = currentCroppedSelection() {
                delegate?.overlayView(self, didCompletePin: cropped, globalFrame: globalFrame)
            }
            return
        }

        super.keyDown(with: event)
    }
}
```

- [ ] **Step 2: Implement `CaptureOverlayWindow.swift`**

`Sources/CanvasRender/CaptureOverlayWindow.swift`:
```swift
import AppKit
import CoreGraphics

@MainActor
final class CaptureOverlayWindow: NSWindow {
    let overlayView: CaptureOverlayView

    init(overlayView: CaptureOverlayView, screenFrame: CGRect) {
        self.overlayView = overlayView
        super.init(
            contentRect: screenFrame,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        level = .screenSaver
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        isOpaque = true
        hasShadow = false
        backgroundColor = .clear
        acceptsMouseMovedEvents = true
        contentView = overlayView
        setFrame(screenFrame, display: true)
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}
```

- [ ] **Step 3: Implement `CaptureSessionCoordinator.swift`**

`Sources/CanvasRender/CaptureSessionCoordinator.swift`:
```swift
import AppKit
import CanvasModel
import CaptureCore
import CoreGraphics
import Foundation

@MainActor
public protocol CaptureSessionCoordinatorDelegate: AnyObject {
    func captureCoordinator(_ coordinator: CaptureSessionCoordinator, didCopyImage backing: ImageBackingStore)
    func captureCoordinator(_ coordinator: CaptureSessionCoordinator, didSaveImage backing: ImageBackingStore)
    func captureCoordinator(_ coordinator: CaptureSessionCoordinator, didPinImage backing: ImageBackingStore, globalFrame: CGRect)
    func captureCoordinator(_ coordinator: CaptureSessionCoordinator, didCopyHexColor hex: String)
    func captureCoordinatorDidRequireScreenRecordingPermission(_ coordinator: CaptureSessionCoordinator)
}

@MainActor
public final class CaptureSessionCoordinator: CaptureOverlayViewDelegate {
    private let captureService: DisplayCaptureService
    private var overlayWindows: [CaptureOverlayWindow] = []
    private weak var activeOverlayView: CaptureOverlayView?
    private var isStartingCapture = false
    public weak var delegate: CaptureSessionCoordinatorDelegate?

    public init(captureService: DisplayCaptureService = DisplayCaptureService()) {
        self.captureService = captureService
    }

    public var isCapturing: Bool {
        !overlayWindows.isEmpty
    }

    public func startCaptureSession() {
        guard !isStartingCapture else { return }

        // Spec 4.1: if already capturing, safely dismiss old overlays before capturing fresh frames.
        if isCapturing {
            cancelCaptureSession()
        }

        guard DisplayCaptureService.hasScreenRecordingPermission() else {
            delegate?.captureCoordinatorDidRequireScreenRecordingPermission(self)
            return
        }

        isStartingCapture = true
        let excludedIDs = Set(overlayWindows.map { CGWindowID($0.windowNumber) })

        Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.isStartingCapture = false }

            do {
                let snapshot = try await self.captureService.captureAllDisplays(excludingOverlayWindowIDs: excludedIDs)
                self.presentOverlays(from: snapshot)
            } catch CaptureError.screenRecordingDenied {
                self.delegate?.captureCoordinatorDidRequireScreenRecordingPermission(self)
            } catch {
                NSSound.beep()
            }
        }
    }

    @discardableResult
    public func pinActiveSelectionIfPossible() -> Bool {
        guard isCapturing,
              let view = activeOverlayView ?? overlayWindows.first?.overlayView,
              let (cropped, globalFrame) = view.currentCroppedSelection() else {
            return false
        }
        cancelCaptureSession()
        delegate?.captureCoordinator(self, didPinImage: cropped, globalFrame: globalFrame)
        return true
    }

    public func cancelCaptureSession() {
        for window in overlayWindows {
            window.orderOut(nil)
            window.close()
        }
        overlayWindows.removeAll()
        activeOverlayView = nil
    }

    private func presentOverlays(from snapshot: CaptureSnapshot) {
        let mouseGlobal = NSEvent.mouseLocation
        var targetWindow: CaptureOverlayWindow?

        for frame in snapshot.frames {
            let view = CaptureOverlayView(
                frameData: frame,
                snapEngine: snapshot.snapEngine,
                accessibilityEnabled: snapshot.accessibilityEnabled
            )
            view.delegate = self
            let window = CaptureOverlayWindow(overlayView: view, screenFrame: frame.geometry.appKitFrame)
            overlayWindows.append(window)
            window.orderFrontRegardless()

            if frame.geometry.appKitFrame.contains(mouseGlobal) {
                targetWindow = window
            }
        }

        NSApp.activate(ignoringOtherApps: true)
        if let primaryTarget = targetWindow ?? overlayWindows.first {
            primaryTarget.makeKeyAndOrderFront(nil)
            primaryTarget.makeFirstResponder(primaryTarget.overlayView)
            activeOverlayView = primaryTarget.overlayView
        }
    }

    // MARK: - CaptureOverlayViewDelegate

    func overlayViewDidBecomeActive(_ view: CaptureOverlayView) {
        guard activeOverlayView !== view else { return }
        // Clear selection on inactive display overlays when pointer hovers another monitor
        for window in overlayWindows where window.overlayView !== view {
            if window.overlayView.state.phase == .hovering {
                window.overlayView.resetToHovering()
            }
        }
        activeOverlayView = view
        view.window?.makeKeyAndOrderFront(nil)
        view.window?.makeFirstResponder(view)
    }

    func overlayView(_ view: CaptureOverlayView, didCompleteCopy backing: ImageBackingStore) {
        cancelCaptureSession()
        delegate?.captureCoordinator(self, didCopyImage: backing)
    }

    func overlayView(_ view: CaptureOverlayView, didCompleteSave backing: ImageBackingStore) {
        cancelCaptureSession()
        delegate?.captureCoordinator(self, didSaveImage: backing)
    }

    func overlayView(_ view: CaptureOverlayView, didCompletePin backing: ImageBackingStore, globalFrame: CGRect) {
        cancelCaptureSession()
        delegate?.captureCoordinator(self, didPinImage: backing, globalFrame: globalFrame)
    }

    func overlayView(_ view: CaptureOverlayView, didCopyHex hex: String) {
        cancelCaptureSession()
        delegate?.captureCoordinator(self, didCopyHexColor: hex)
    }

    func overlayViewDidCancel(_ view: CaptureOverlayView) {
        cancelCaptureSession()
    }
}
```

- [ ] **Step 4: Verify compilation and all tests**

Run: `swift build && swift test --disable-xctest --enable-swift-testing`
Expected: PASS, exit code 0.

- [ ] **Step 5: Commit**

```bash
git add Sources/CanvasRender
git commit -m "feat(render): add multi-display CaptureOverlayWindow, pixel loupe, and CaptureSessionCoordinator"
```

---

### Task 9: `AppShell` — Carbon Global Hotkeys (`⌥C` / `⌥V`), Menu Bar & Permission Guide

**Files:**
- Create: `Sources/SnapSealApp/CarbonHotKeyManager.swift`
- Create: `Sources/SnapSealApp/PermissionGuideWindow.swift`
- Create: `Sources/SnapSealApp/StatusBarController.swift`
- Create: `Sources/SnapSealApp/AppDelegate.swift`
- Modify: `Sources/SnapSealApp/main.swift`

- [ ] **Step 1: Implement `CarbonHotKeyManager.swift` (zero Accessibility permission required)**

`Sources/SnapSealApp/CarbonHotKeyManager.swift`:
```swift
import Carbon
import Foundation

public enum GlobalHotKeyAction: UInt32, Sendable {
    case capture = 1   // ⌥C
    case pin = 2       // ⌥V
}

@MainActor
final class CarbonHotKeyManager {
    private var eventHandlerRef: EventHandlerRef?
    private var hotKeyRefs: [EventHotKeyRef] = []
    private let onAction: @MainActor (GlobalHotKeyAction) -> Void

    init(onAction: @escaping @MainActor (GlobalHotKeyAction) -> Void) {
        self.onAction = onAction
    }

    func registerDefaults() {
        unregisterAll()

        var eventType = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )

        let selfPtr = Unmanaged.passUnretained(self).toOpaque()
        InstallEventHandler(
            GetApplicationEventTarget(),
            { _, eventRef, userData in
                guard let eventRef, let userData else { return noErr }
                var hotKeyID = EventHotKeyID()
                let status = GetEventParameter(
                    eventRef,
                    EventParamName(kEventParamDirectObject),
                    EventParamType(typeEventHotKeyID),
                    nil,
                    MemoryLayout<EventHotKeyID>.size,
                    nil,
                    &hotKeyID
                )
                guard status == noErr, let action = GlobalHotKeyAction(rawValue: hotKeyID.id) else {
                    return noErr
                }
                let manager = Unmanaged<CarbonHotKeyManager>.fromOpaque(userData).takeUnretainedValue()
                MainActor.assumeIsolated {
                    manager.onAction(action)
                }
                return noErr
            },
            1,
            &eventType,
            selfPtr,
            &eventHandlerRef
        )

        registerHotKey(keyCode: UInt32(kVK_ANSI_C), modifiers: UInt32(optionKey), action: .capture)
        registerHotKey(keyCode: UInt32(kVK_ANSI_V), modifiers: UInt32(optionKey), action: .pin)
    }

    private func registerHotKey(keyCode: UInt32, modifiers: UInt32, action: GlobalHotKeyAction) {
        let signature: OSType = 0x534E5053 // 'SNPS'
        let hotKeyID = EventHotKeyID(signature: signature, id: action.rawValue)
        var ref: EventHotKeyRef?
        let status = RegisterEventHotKey(keyCode, modifiers, hotKeyID, GetApplicationEventTarget(), 0, &ref)
        if status == noErr, let ref {
            hotKeyRefs.append(ref)
        }
    }

    func unregisterAll() {
        for ref in hotKeyRefs {
            UnregisterEventHotKey(ref)
        }
        hotKeyRefs.removeAll()
        if let handler = eventHandlerRef {
            RemoveEventHandler(handler)
            eventHandlerRef = nil
        }
    }
}
```

- [ ] **Step 2: Implement `PermissionGuideWindow.swift`**

`Sources/SnapSealApp/PermissionGuideWindow.swift`:
```swift
import AppKit
import CaptureCore

@MainActor
final class PermissionGuideWindow: NSWindow {
    init() {
        super.init(
            contentRect: CGRect(x: 0, y: 0, width: 420, height: 190),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        title = "SnapSeal — Screen Recording Permission"
        isReleasedWhenClosed = false
        level = .floating
        center()
        setupContent()
    }

    private func setupContent() {
        let root = NSView(frame: CGRect(x: 0, y: 0, width: 420, height: 190))

        let heading = NSTextField(labelWithString: "Screen Recording Access Required")
        heading.font = .systemFont(ofSize: 15, weight: .semibold)
        heading.frame = CGRect(x: 24, y: 140, width: 372, height: 22)

        let body = NSTextField(wrappingLabelWithString:
            "SnapSeal only requests Screen Recording permission to capture frozen frames across your displays. No network access or telemetry is used.\n\nEnable SnapSeal in System Settings → Privacy & Security → Screen Recording, then press ⌥C again."
        )
        body.font = .systemFont(ofSize: 12.5)
        body.textColor = .secondaryLabelColor
        body.frame = CGRect(x: 24, y: 58, width: 372, height: 76)

        let openBtn = NSButton(title: "Open System Settings", target: self, action: #selector(openSettings))
        openBtn.bezelStyle = .rounded
        openBtn.keyEquivalent = "\r"
        openBtn.frame = CGRect(x: 226, y: 16, width: 170, height: 32)

        let requestBtn = NSButton(title: "Prompt Permission", target: self, action: #selector(promptSystem))
        requestBtn.bezelStyle = .rounded
        requestBtn.frame = CGRect(x: 74, y: 16, width: 144, height: 32)

        root.addSubview(heading)
        root.addSubview(body)
        root.addSubview(requestBtn)
        root.addSubview(openBtn)
        contentView = root
    }

    @objc private func promptSystem() {
        DisplayCaptureService.requestScreenRecordingPermission()
    }

    @objc private func openSettings() {
        DisplayCaptureService.openScreenRecordingSettings()
    }
}
```

- [ ] **Step 3: Implement `StatusBarController.swift`, `AppDelegate.swift`, and `main.swift`**

`Sources/SnapSealApp/StatusBarController.swift`:
```swift
import AppKit
import CaptureCore

@MainActor
protocol StatusBarControllerDelegate: AnyObject {
    func statusBarDidRequestCapture()
    func statusBarDidRequestPinClipboard()
    func statusBarDidRequestReopenLastClosedPin()
    func statusBarDidRequestRestoreAllClickThrough()
    func statusBarDidRequestOpenPermissionGuide()
    func statusBarCanReopenClosedPin() -> Bool
    func statusBarClickThroughCount() -> Int
}

@MainActor
final class StatusBarController: NSObject, NSMenuDelegate {
    private let statusItem: NSStatusItem
    private let menu = NSMenu()
    weak var delegate: StatusBarControllerDelegate?

    private let reopenItem = NSMenuItem(title: "Reopen Last Closed Pin", action: #selector(reopenLastClosed), keyEquivalent: "T")
    private let restoreClickThroughItem = NSMenuItem(title: "Restore All Click-Through Pins", action: #selector(restoreClickThrough), keyEquivalent: "")
    private let permissionItem = NSMenuItem(title: "Screen Recording Permission…", action: #selector(openPermissionGuide), keyEquivalent: "")

    override init() {
        self.statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        super.init()

        if let button = statusItem.button {
            button.image = NSImage(systemSymbolName: "viewfinder.circle", accessibilityDescription: "SnapSeal")
            button.image?.isTemplate = true
        }

        menu.delegate = self

        let captureItem = NSMenuItem(title: "Capture Screen (⌥C)", action: #selector(capture), keyEquivalent: "")
        captureItem.target = self
        menu.addItem(captureItem)

        let pinClipboardItem = NSMenuItem(title: "Pin Clipboard (⌥V)", action: #selector(pinClipboard), keyEquivalent: "")
        pinClipboardItem.target = self
        menu.addItem(pinClipboardItem)

        menu.addItem(.separator())

        reopenItem.keyEquivalentModifierMask = [.command, .shift]
        reopenItem.target = self
        menu.addItem(reopenItem)

        restoreClickThroughItem.target = self
        menu.addItem(restoreClickThroughItem)

        menu.addItem(.separator())

        permissionItem.target = self
        menu.addItem(permissionItem)

        menu.addItem(.separator())

        let quitItem = NSMenuItem(title: "Quit SnapSeal", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        menu.addItem(quitItem)

        statusItem.menu = menu
    }

    func menuWillOpen(_ menu: NSMenu) {
        reopenItem.isEnabled = delegate?.statusBarCanReopenClosedPin() ?? false
        let clickThroughCount = delegate?.statusBarClickThroughCount() ?? 0
        restoreClickThroughItem.title = clickThroughCount > 0
            ? "Restore Click-Through Pins (\(clickThroughCount))"
            : "Restore All Click-Through Pins"
        restoreClickThroughItem.isEnabled = clickThroughCount > 0

        let granted = DisplayCaptureService.hasScreenRecordingPermission()
        permissionItem.title = granted
            ? "Screen Recording: Granted ✓"
            : "Grant Screen Recording Permission…"
    }

    @objc private func capture() { delegate?.statusBarDidRequestCapture() }
    @objc private func pinClipboard() { delegate?.statusBarDidRequestPinClipboard() }
    @objc private func reopenLastClosed() { delegate?.statusBarDidRequestReopenLastClosedPin() }
    @objc private func restoreClickThrough() { delegate?.statusBarDidRequestRestoreAllClickThrough() }
    @objc private func openPermissionGuide() { delegate?.statusBarDidRequestOpenPermissionGuide() }
}
```

`Sources/SnapSealApp/AppDelegate.swift`:
```swift
import AppKit
import CanvasModel
import CanvasRender
import CaptureCore
import PinBoard

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, StatusBarControllerDelegate, CaptureSessionCoordinatorDelegate {
    private var statusBar: StatusBarController?
    private var hotKeyManager: CarbonHotKeyManager?
    private let captureCoordinator = CaptureSessionCoordinator()
    private let pinBoardController = PinBoardController()
    private lazy var permissionGuide = PermissionGuideWindow()

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)

        captureCoordinator.delegate = self

        let statusBar = StatusBarController()
        statusBar.delegate = self
        self.statusBar = statusBar

        let hotKeyManager = CarbonHotKeyManager { [weak self] action in
            self?.handleGlobalHotKey(action)
        }
        hotKeyManager.registerDefaults()
        self.hotKeyManager = hotKeyManager
    }

    func applicationWillTerminate(_ notification: Notification) {
        hotKeyManager?.unregisterAll()
    }

    private func handleGlobalHotKey(_ action: GlobalHotKeyAction) {
        switch action {
        case .capture:
            captureCoordinator.startCaptureSession()
        case .pin:
            // Spec 4.1: if currently selecting in capture mode, pin selection directly; else pin clipboard.
            if captureCoordinator.isCapturing {
                _ = captureCoordinator.pinActiveSelectionIfPossible()
            } else {
                _ = pinBoardController.pinFromPasteboard()
            }
        }
    }

    // MARK: - StatusBarControllerDelegate

    func statusBarDidRequestCapture() {
        captureCoordinator.startCaptureSession()
    }

    func statusBarDidRequestPinClipboard() {
        _ = pinBoardController.pinFromPasteboard()
    }

    func statusBarDidRequestReopenLastClosedPin() {
        _ = pinBoardController.reopenLastClosed()
    }

    func statusBarDidRequestRestoreAllClickThrough() {
        pinBoardController.restoreAllClickThrough()
    }

    func statusBarDidRequestOpenPermissionGuide() {
        NSApp.activate(ignoringOtherApps: true)
        permissionGuide.makeKeyAndOrderFront(nil)
    }

    func statusBarCanReopenClosedPin() -> Bool {
        pinBoardController.canReopenClosedPin
    }

    func statusBarClickThroughCount() -> Int {
        pinBoardController.clickThroughPinCount
    }

    // MARK: - CaptureSessionCoordinatorDelegate

    func captureCoordinator(_ coordinator: CaptureSessionCoordinator, didCopyImage backing: ImageBackingStore) {
        PinBoardController.copyImageToPasteboard(backing)
    }

    func captureCoordinator(_ coordinator: CaptureSessionCoordinator, didSaveImage backing: ImageBackingStore) {
        _ = PinBoardController.saveImageToDesktopPNG(backing)
    }

    func captureCoordinator(_ coordinator: CaptureSessionCoordinator, didPinImage backing: ImageBackingStore, globalFrame: CGRect) {
        let doc = CanvasDocument(baseImageSize: backing.pixelSize, baseScaleFactor: backing.scaleFactor)
        pinBoardController.pin(backingStore: backing, document: doc, atGlobalFrame: globalFrame)
    }

    func captureCoordinator(_ coordinator: CaptureSessionCoordinator, didCopyHexColor hex: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(hex, forType: .string)
    }

    func captureCoordinatorDidRequireScreenRecordingPermission(_ coordinator: CaptureSessionCoordinator) {
        statusBarDidRequestOpenPermissionGuide()
    }
}
```

`Sources/SnapSealApp/main.swift`:
```swift
import AppKit

MainActor.assumeIsolated {
    let app = NSApplication.shared
    let delegate = AppDelegate()
    app.delegate = delegate
    app.run()
}
```

- [ ] **Step 4: Build debug + release and run full test suite**

Run: `swift build -c release && swift test --disable-xctest --enable-swift-testing`
Expected: Release binary builds cleanly under Swift 6 strict concurrency with zero errors, and all 4 test suites pass.

- [ ] **Step 5: Commit**

```bash
git add Sources/SnapSealApp
git commit -m "feat(app): wire Carbon global hotkeys (⌥C/⌥V), menu bar, and permission guide"
```

---

### Task 10: Stable Signed `.app` Build, Automated Verification & Three-Display Acceptance Checklist

**Files:**
- Verify: `dist/SnapSeal.app` & `/Applications/SnapSeal.app`

- [ ] **Step 1: Run full unit test suite**

Run: `swift test --disable-xctest --enable-swift-testing`
Expected: 100% PASS across `CanvasModelTests`, `CaptureCoreTests`, `PinBoardTests`, and `CanvasRenderTests`.

- [ ] **Step 2: Provision local self-signing certificate (one-time) & build signed `.app`**

Run:
```bash
./scripts/setup-signing.sh && ./scripts/build-app.sh --install
```
Expected:
- Login keychain contains `"SnapSeal Local CodeSign"` valid for code signing.
- `codesign --verify --deep --strict` passes on `dist/SnapSeal.app`.
- Bundle size `< 5 MB`.
- `/Applications/SnapSeal.app` installed atomically.

- [ ] **Step 3: Verify metadata & privacy invariants**

Run:
```bash
codesign -dv --entitlements - /Applications/SnapSeal.app 2>&1 && \
defaults read /Applications/SnapSeal.app/Contents/Info CFBundleIdentifier && \
defaults read /Applications/SnapSeal.app/Contents/Info LSUIElement
```
Expected:
- Identifier is `com.vanxq.SnapSeal`
- Designated requirement binds `com.vanxq.SnapSeal` + `SnapSeal Local CodeSign`
- No network client/server entitlements
- `LSUIElement` is `1`

- [ ] **Step 4: Run three-display real-machine acceptance checklist**

Launch `/Applications/SnapSeal.app`, grant Screen Recording permission once in System Settings, and verify:
1. **Menu bar & zero Dock icon**: Viewfinder icon appears in menu bar; idle RSS `< 35 MB` (`ps -o rss,comm -p $(pgrep SnapSeal)`).
2. **Three-display HiDPI `⌥C` capture & auto window snapping**: Hover across all 3 displays (main 2304×1296@2x, Built-in Liquid Retina XDR, 4K@2x) — window highlight aligns tightly with no offset or ghosting; single-click selects window; click-drag switches cleanly to freeform selection; `Tab` cycles snap granularity; `C` copies `#HEX`.
3. **Selection export & pinning**: `Enter`/`⌘C`/double-click copies crisp native-resolution PNG; `⌘S` saves to Desktop; `⌥V` or `T` during capture pins selection at exact screen position; existing pins remain visible when starting a new `⌥C` capture.
4. **Snipaste-grade `⌥V` pinning**: Copy image / plain text / `#3B82F6` → `⌥V` pins crisp 2x card; drag across displays keeps visual size constant; scroll wheel zooms around cursor (`5%`–`500%`); `⌘/⇧+scroll` adjusts opacity (`15%`–`100%`); double-click collapses to `48×48 pt` and restores; `X` enables click-through and menu bar restores it; stays floating over fullscreen Spaces; `Esc` closes and menu bar reopens last closed pin.
5. **Memory stability**: Perform 20 capture-and-cancel / pin-and-close cycles and confirm RSS returns near baseline without unbounded `CGImage` growth.

---

## Self-Review Check

- **Spec coverage**:
  - SwiftPM DAG (`CanvasModel`, `CaptureCore`, `PinBoard`, `CanvasRender`, `SnapSealApp`) → Tasks 1, 2, 4, 5, 6, 7, 8, 9.
  - Local stable self-signing + TCC-preserving DR + `<5MB` `.app` packaging → Task 3, Task 10.
  - `⌥C` / `⌥V` Carbon hotkeys (no Accessibility required) + `⌥V` state routing + `⌥C` safe re-entry → Tasks 8, 9.
  - Three-display HiDPI `ScreenCaptureKit` capture (excluding only SnapSeal overlays, keeping pins capturable) + `<1ms` `CGWindowList` auto window snapping + optional AX + pixel loupe `#HEX` → Tasks 4, 7, 8.
  - Snipaste-grade `NSPanel` pinning (clipboard image/text/`#HEX`, cross-DPI size stability, zoom, opacity, click-through, collapse, fullscreen Space floating, `⇧⌘T` reopen last 10) → Tasks 5, 6, 9.
  - Unit tests (`CanvasModelTests`, `CaptureCoreTests`, `PinBoardTests`, `CanvasRenderTests`) using Swift Testing (`Testing.framework`) → Tasks 1, 2, 4, 5, 7, 10.
- **Placeholder scan**: Zero `TODO`/`TBD`/stubbed logic; every code step has complete Swift 6 / Bash code.
- **Type consistency**: Verified `DisplayGeometry`, `PixelRect`, `ImageBackingStore`, `CanvasDocument`, `WindowCandidate`, `WindowSnapEngine`, `SnapGranularity`, `CapturedDisplayFrame`, `CaptureSnapshot`, `PinItem`, `PinBoardStore`, `ClipboardContentRenderer`, `PinPanel`, `PinBoardController`, `OverlaySelectionState`, `LoupePixelSampler`, `CaptureOverlayView`, `CaptureOverlayWindow`, `CaptureSessionCoordinator`, `CarbonHotKeyManager` signatures match across all tasks.
