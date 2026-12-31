import AppKit
import Foundation

/// Centralized runtime seam for desktop window presentation, app activation, and system alert
/// sound feedback.
///
/// - In production app/helper bundles, defaults to `liveHandlers` (standard AppKit ordering,
///   app activation, and `NSSound.beep()`).
/// - Under Swift Testing / XCTest harnesses (`isRunningUnderTestHarness == true`), defaults to
///   `silentHeadlessHandlers` so `swift test` never flashes windows onto the user's desktop or
///   emits real speaker alert beeps while remaining observable via monotonic counters and
///   injectable handlers.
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

    /// True only when running inside an XCTest or Swift Testing host process.
    public nonisolated static let isRunningUnderTestHarness: Bool = {
        let info = ProcessInfo.processInfo
        let env = info.environment
        if env["XCTestConfigurationFilePath"] != nil
            || env["XCTestBundlePath"] != nil
            || env["XCTestSessionIdentifier"] != nil {
            return true
        }
        let processName = info.processName.lowercased()
        if processName == "xctest" || processName == "swiftpm-testing-helper" {
            return true
        }
        if NSClassFromString("XCTestCase") != nil {
            return true
        }
        return Bundle.allBundles.contains { $0.bundlePath.hasSuffix(".xctest") }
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
