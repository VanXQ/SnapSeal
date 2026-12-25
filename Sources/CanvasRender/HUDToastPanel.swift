import AppKit
import CoreGraphics
import Foundation
import SwiftUI

/// Lightweight non-activating auto-dismissing HUD pill toast for OCR, HEX color,
/// and smart-redaction feedback. Safe to invoke in headless test environments.
@MainActor
public final class HUDToastController {
    public static let shared = HUDToastController()

    public nonisolated static let defaultTopInset: CGFloat = 48.0
    public nonisolated static let defaultEdgeMargin: CGFloat = 12.0

    private var panel: HUDToastPanel?
    private var dismissTask: Task<Void, Never>?

    private init() {}

    public func show(
        message: String,
        symbol: String? = nil,
        near globalPoint: CGPoint? = nil,
        duration: TimeInterval = 1.5
    ) {
        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        let app: NSApplication? = NSApp
        guard app != nil else { return }

        dismissTask?.cancel()
        dismissTask = nil

        let toastPanel = panel ?? HUDToastPanel()
        panel = toastPanel

        toastPanel.update(message: trimmed, symbol: symbol)

        let anchorPoint = globalPoint ?? NSEvent.mouseLocation
        let visibleFrame = Self.targetScreenVisibleFrame(for: anchorPoint)
        let fittingSize = toastPanel.computeFittingSize()
        let targetFrame = Self.computeToastFrame(
            panelSize: fittingSize,
            screenVisibleFrame: visibleFrame
        )
        toastPanel.setFrame(targetFrame, display: true)
        toastPanel.updateCornerRadius(targetFrame.height * 0.5)
        toastPanel.invalidateShadow()
        toastPanel.orderFrontRegardless()

        let effectiveDuration = (duration.isFinite && duration > 0) ? duration : 1.5
        let nanoseconds = UInt64(min(effectiveDuration, 30.0) * 1_000_000_000)
        dismissTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(nanoseconds: nanoseconds)
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            self?.dismiss()
        }
    }

    public func dismiss() {
        dismissTask?.cancel()
        dismissTask = nil
        if let existing = panel {
            existing.orderOut(nil)
            existing.close()
            panel = nil
        }
    }

    /// Computes a top-center pill toast frame clamped safely within `screenVisibleFrame`
    /// (including negative-origin secondary monitors).
    public nonisolated static func computeToastFrame(
        panelSize: CGSize,
        screenVisibleFrame: CGRect,
        topInset: CGFloat = defaultTopInset,
        edgeMargin: CGFloat = defaultEdgeMargin
    ) -> CGRect {
        let visible = sanitizeRect(screenVisibleFrame)
        let width = panelSize.width.isFinite ? max(1, panelSize.width) : 1
        let height = panelSize.height.isFinite ? max(1, panelSize.height) : 1
        let safeTopInset = topInset.isFinite ? max(0, topInset) : defaultTopInset
        let safeMargin = edgeMargin.isFinite ? max(0, edgeMargin) : defaultEdgeMargin

        let idealX = visible.midX - (width * 0.5)
        let minAllowedX = visible.minX + safeMargin
        let maxAllowedX = visible.maxX - safeMargin - width
        let clampedX: CGFloat
        if minAllowedX <= maxAllowedX {
            clampedX = min(maxAllowedX, max(minAllowedX, idealX))
        } else {
            clampedX = visible.minX
        }

        let idealY = visible.maxY - safeTopInset - height
        let minAllowedY = visible.minY + safeMargin
        let maxAllowedY = visible.maxY - safeMargin - height
        let clampedY: CGFloat
        if minAllowedY <= maxAllowedY {
            clampedY = min(maxAllowedY, max(minAllowedY, idealY))
        } else {
            clampedY = visible.minY
        }

        return CGRect(x: clampedX.rounded(), y: clampedY.rounded(), width: width, height: height)
    }

    private static func targetScreenVisibleFrame(for globalPoint: CGPoint) -> CGRect {
        if globalPoint.x.isFinite, globalPoint.y.isFinite,
           let containing = NSScreen.screens.first(where: { $0.frame.contains(globalPoint) }) {
            return containing.visibleFrame
        }
        if let main = NSScreen.main {
            return main.visibleFrame
        }
        if let first = NSScreen.screens.first {
            return first.visibleFrame
        }
        return CGRect(x: 0, y: 0, width: 1440, height: 900)
    }

    private nonisolated static func sanitizeRect(_ rect: CGRect) -> CGRect {
        guard !rect.isNull, !rect.isInfinite,
              rect.origin.x.isFinite, rect.origin.y.isFinite,
              rect.size.width.isFinite, rect.size.height.isFinite else {
            return .zero
        }
        return rect.standardized
    }
}

// MARK: - Non-Activating Pill Panel

@MainActor
private final class HUDToastPanel: NSPanel {
    private let viewModel = HUDToastViewModel()
    private let hostingView: NSHostingView<HUDToastContentView>
    private let effectView: NSVisualEffectView

    init() {
        self.hostingView = NSHostingView(rootView: HUDToastContentView(viewModel: viewModel))
        self.effectView = NSVisualEffectView(frame: .zero)

        super.init(
            contentRect: NSRect(x: 0, y: 0, width: 180, height: 34),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )

        isReleasedWhenClosed = false
        animationBehavior = .none
        isFloatingPanel = true
        ignoresMouseEvents = true
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        hidesOnDeactivate = false
        level = NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue + 2)
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]

        effectView.material = .hudWindow
        effectView.blendingMode = .behindWindow
        effectView.state = .active
        effectView.wantsLayer = true
        effectView.layer?.cornerRadius = 17
        effectView.layer?.masksToBounds = true
        effectView.translatesAutoresizingMaskIntoConstraints = true
        effectView.autoresizingMask = [.width, .height]

        hostingView.translatesAutoresizingMaskIntoConstraints = false
        effectView.addSubview(hostingView)

        NSLayoutConstraint.activate([
            hostingView.leadingAnchor.constraint(equalTo: effectView.leadingAnchor),
            hostingView.trailingAnchor.constraint(equalTo: effectView.trailingAnchor),
            hostingView.topAnchor.constraint(equalTo: effectView.topAnchor),
            hostingView.bottomAnchor.constraint(equalTo: effectView.bottomAnchor)
        ])

        contentView = effectView
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    func update(message: String, symbol: String?) {
        viewModel.message = message
        viewModel.symbol = symbol
    }

    func computeFittingSize() -> CGSize {
        hostingView.invalidateIntrinsicContentSize()
        hostingView.layoutSubtreeIfNeeded()
        let size = hostingView.fittingSize
        let width = (size.width.isFinite && size.width > 10) ? ceil(size.width) : 180
        let height = (size.height.isFinite && size.height > 10) ? ceil(size.height) : 34
        return CGSize(width: width, height: height)
    }

    func updateCornerRadius(_ radius: CGFloat) {
        effectView.layer?.cornerRadius = max(8, radius)
    }
}

@MainActor
private final class HUDToastViewModel: ObservableObject {
    @Published var message: String = ""
    @Published var symbol: String?
}

private struct HUDToastContentView: View {
    @ObservedObject var viewModel: HUDToastViewModel

    var body: some View {
        HStack(spacing: 6) {
            if let symbol = viewModel.symbol, !symbol.isEmpty {
                Image(systemName: symbol)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Color.primary)
            }
            Text(viewModel.message)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(Color.primary)
                .lineLimit(1)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .fixedSize()
        .overlay(
            Capsule(style: .continuous)
                .strokeBorder(Color.primary.opacity(0.16), lineWidth: 0.75)
        )
    }
}
