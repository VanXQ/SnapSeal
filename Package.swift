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
        .library(name: "RedactionCore", targets: ["RedactionCore"]),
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
            name: "RedactionCore",
            dependencies: ["CanvasModel"],
            path: "Sources/RedactionCore"
        ),
        .target(
            name: "PinBoard",
            dependencies: ["CanvasModel", "CanvasRender", "RedactionCore"],
            path: "Sources/PinBoard"
        ),
        .target(
            name: "CanvasRender",
            dependencies: ["CanvasModel", "CaptureCore", "RedactionCore"],
            path: "Sources/CanvasRender"
        ),
        .executableTarget(
            name: "SnapSealApp",
            dependencies: ["CanvasModel", "CaptureCore", "PinBoard", "CanvasRender", "RedactionCore"],
            path: "Sources/SnapSealApp",
            linkerSettings: [
                .linkedFramework("Carbon"),
                .linkedFramework("AppKit"),
                .linkedFramework("ScreenCaptureKit"),
                .linkedFramework("ServiceManagement")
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
            dependencies: ["PinBoard", "CanvasModel", "CanvasRender", "RedactionCore"],
            path: "Tests/PinBoardTests"
        ),
        .testTarget(
            name: "CanvasRenderTests",
            dependencies: ["CanvasRender", "CaptureCore", "CanvasModel", "RedactionCore"],
            path: "Tests/CanvasRenderTests"
        ),
        .testTarget(
            name: "RedactionCoreTests",
            dependencies: ["RedactionCore", "CanvasModel", "CanvasRender"],
            path: "Tests/RedactionCoreTests"
        )
    ],
    swiftLanguageModes: [.v6]
)
