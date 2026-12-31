// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "SnapSeal",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .executable(name: "SnapSeal", targets: ["SnapSealApp"]),
        .executable(name: "SnapSealSession", targets: ["SnapSealSession"]),
        .executable(name: "SnapSealVisionWorker", targets: ["SnapSealVisionWorker"]),
        .library(name: "SessionIPC", targets: ["SessionIPC"]),
        .library(name: "CanvasModel", targets: ["CanvasModel"]),
        .library(name: "CaptureCore", targets: ["CaptureCore"]),
        .library(name: "ScrollCaptureCore", targets: ["ScrollCaptureCore"]),
        .library(name: "RedactionCore", targets: ["RedactionCore"]),
        .library(name: "VisionEngine", targets: ["VisionEngine"]),
        .library(name: "PinBoard", targets: ["PinBoard"]),
        .library(name: "CanvasRender", targets: ["CanvasRender"])
    ],
    targets: [
        .target(
            name: "SessionIPC",
            path: "Sources/SessionIPC"
        ),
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
            name: "ScrollCaptureCore",
            dependencies: ["CanvasModel"],
            path: "Sources/ScrollCaptureCore"
        ),
        .target(
            name: "RedactionCore",
            dependencies: ["CanvasModel"],
            path: "Sources/RedactionCore"
        ),
        .target(
            name: "VisionEngine",
            dependencies: ["CanvasModel", "RedactionCore"],
            path: "Sources/VisionEngine"
        ),
        .executableTarget(
            name: "SnapSealVisionWorker",
            dependencies: ["VisionEngine", "RedactionCore", "CanvasModel"],
            path: "Sources/SnapSealVisionWorker"
        ),
        .target(
            name: "PinBoard",
            dependencies: ["CanvasModel", "CanvasRender", "RedactionCore"],
            path: "Sources/PinBoard"
        ),
        .target(
            name: "CanvasRender",
            dependencies: ["CanvasModel", "CaptureCore", "ScrollCaptureCore", "RedactionCore"],
            path: "Sources/CanvasRender"
        ),
        .executableTarget(
            name: "SnapSealSession",
            dependencies: ["SessionIPC", "CanvasModel", "CaptureCore", "ScrollCaptureCore", "PinBoard", "CanvasRender", "RedactionCore"],
            path: "Sources/SnapSealSession",
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("ScreenCaptureKit")
            ]
        ),
        .target(
            name: "SnapSealVersion",
            path: "Sources/SnapSealVersion"
        ),
        .executableTarget(
            name: "SnapSealApp",
            dependencies: ["SessionIPC", "SnapSealVersion"],
            path: "Sources/SnapSealApp",
            linkerSettings: [
                .linkedFramework("Carbon"),
                .linkedFramework("AppKit"),
                .linkedFramework("ServiceManagement")
            ]
        ),
        .testTarget(
            name: "SessionIPCTests",
            dependencies: ["SessionIPC"],
            path: "Tests/SessionIPCTests"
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
            name: "ScrollCaptureCoreTests",
            dependencies: ["ScrollCaptureCore", "CanvasModel"],
            path: "Tests/ScrollCaptureCoreTests"
        ),
        .testTarget(
            name: "PinBoardTests",
            dependencies: ["PinBoard", "CanvasModel", "CanvasRender", "RedactionCore", "VisionEngine"],
            path: "Tests/PinBoardTests"
        ),
        .testTarget(
            name: "CanvasRenderTests",
            dependencies: ["CanvasRender", "CaptureCore", "CanvasModel", "RedactionCore", "ScrollCaptureCore"],
            path: "Tests/CanvasRenderTests"
        ),
        .testTarget(
            name: "RedactionCoreTests",
            dependencies: ["RedactionCore", "VisionEngine", "CanvasModel", "CanvasRender"],
            path: "Tests/RedactionCoreTests"
        )
    ],
    swiftLanguageModes: [.v6]
)
