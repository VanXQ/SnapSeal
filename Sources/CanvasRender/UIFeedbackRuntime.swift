import AppKit
import Foundation
import MachO

/// Centralized runtime seam for desktop window presentation, app activation, and system alert
/// sound feedback.
///
/// - In production app/helper bundles, defaults to `liveHandlers` (standard AppKit ordering,
///   app activation, and `NSSound.beep()`).
/// - Under verified XCTest / Swift Testing host processes (`isRunningUnderTestHarness == true`,
///   backed by loaded test-framework runtime evidence rather than bare inherited env vars),
///   defaults to `silentHeadlessHandlers` so `swift test` never flashes windows onto the user's
///   desktop or emits real speaker alert beeps while remaining observable via monotonic counters
///   and injectable handlers.
@MainActor
public enum UIFeedbackRuntime {
    public struct Handlers: Sendable {
        public var beep: @MainActor @Sendable () -> Void
        public var orderFrontRegardless: @MainActor @Sendable (NSWindow) -> Void
        public var makeKeyAndOrderFront: @MainActor @Sendable (NSWindow) -> Void
        public var activateApp: @MainActor @Sendable () -> Void

        public init(
            beep: @escaping @MainActor @Sendable () -> Void,
            orderFrontRegardless: @escaping @MainActor @Sendable (NSWindow) -> Void,
            makeKeyAndOrderFront: @escaping @MainActor @Sendable (NSWindow) -> Void,
            activateApp: @escaping @MainActor @Sendable () -> Void
        ) {
            self.beep = beep
            self.orderFrontRegardless = orderFrontRegardless
            self.makeKeyAndOrderFront = makeKeyAndOrderFront
            self.activateApp = activateApp
        }
    }

    /// Evaluates whether a process has genuine in-process test-host evidence (test-runner process
    /// name, loaded `XCTestCase` class, loaded `.xctest` bundle, or mapped Swift Testing / XCTest
    /// dyld image). Bare inherited environment variables (such as `XCTestConfigurationFilePath`)
    /// are intentionally ignored so production binaries launched from a test-tainted shell never
    /// silently hide UI or mute alerts.
    internal nonisolated static func shouldUseSilentHeadlessByDefault(
        processName: String,
        hasXCTestCaseClass: Bool,
        loadedBundlePaths: [String],
        loadedImagePaths: [String]
    ) -> Bool {
        if hasXCTestCaseClass {
            return true
        }
        let loweredName = processName.lowercased()
        if loweredName == "xctest" || loweredName == "swiftpm-testing-helper" {
            return true
        }
        if loadedBundlePaths.contains(where: { $0.hasSuffix(".xctest") }) {
            return true
        }
        return loadedImagePaths.contains { imagePath in
            imagePath.contains("/XCTest.framework/")
                || imagePath.contains("/Testing.framework/")
                || imagePath.contains(".xctest/")
                || imagePath.hasSuffix("/libTestingMacros.dylib")
        }
    }

    /// True only when the current process contains loaded XCTest or Swift Testing host evidence.
    public nonisolated static let isRunningUnderTestHarness: Bool = {
        let imageCount = _dyld_image_count()
        var loadedImages: [String] = []
        loadedImages.reserveCapacity(Int(imageCount))
        for index in 0..<imageCount {
            if let cName = _dyld_get_image_name(index) {
                loadedImages.append(String(cString: cName))
            }
        }
        return shouldUseSilentHeadlessByDefault(
            processName: ProcessInfo.processInfo.processName,
            hasXCTestCaseClass: NSClassFromString("XCTestCase") != nil,
            loadedBundlePaths: Bundle.allBundles.map(\.bundlePath),
            loadedImagePaths: loadedImages
        )
    }()

    public static let liveHandlers = Handlers(
        beep: { NSSound.beep() },
        orderFrontRegardless: { $0.orderFrontRegardless() },
        makeKeyAndOrderFront: { $0.makeKeyAndOrderFront(nil) },
        activateApp: { NSApp?.activate(ignoringOtherApps: true) }
    )

    public static let silentHeadlessHandlers = Handlers(
        beep: {},
        orderFrontRegardless: { _ in },
        makeKeyAndOrderFront: { _ in },
        activateApp: {}
    )

    public static var handlers: Handlers = isRunningUnderTestHarness
        ? silentHeadlessHandlers
        : liveHandlers

    public private(set) static var totalBeepCount: Int = 0
    public private(set) static var totalWindowPresentationCount: Int = 0

    public static func beep() {
        totalBeepCount &+= 1
        handlers.beep()
    }

    public static func orderFrontRegardless(_ window: NSWindow) {
        totalWindowPresentationCount &+= 1
        handlers.orderFrontRegardless(window)
    }

    public static func makeKeyAndOrderFront(_ window: NSWindow) {
        totalWindowPresentationCount &+= 1
        handlers.makeKeyAndOrderFront(window)
    }

    public static func activateApp() {
        handlers.activateApp()
    }
}
