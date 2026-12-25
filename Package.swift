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
            dependencies: ["CanvasModel", "CanvasRender"],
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
            dependencies: ["PinBoard", "CanvasModel", "CanvasRender"],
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
