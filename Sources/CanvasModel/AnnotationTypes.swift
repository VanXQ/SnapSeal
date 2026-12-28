import CoreGraphics
import Foundation

public struct RGBAColor: Sendable, Equatable, Hashable, Codable {
    public var red: CGFloat {
        didSet { red = Self.clampUnit(red, fallback: 0) }
    }
    public var green: CGFloat {
        didSet { green = Self.clampUnit(green, fallback: 0) }
    }
    public var blue: CGFloat {
        didSet { blue = Self.clampUnit(blue, fallback: 0) }
    }
    public var alpha: CGFloat {
        didSet { alpha = Self.clampUnit(alpha, fallback: 1) }
    }

    public init(red: CGFloat, green: CGFloat, blue: CGFloat, alpha: CGFloat = 1.0) {
        self.red = Self.clampUnit(red, fallback: 0)
        self.green = Self.clampUnit(green, fallback: 0)
        self.blue = Self.clampUnit(blue, fallback: 0)
        self.alpha = Self.clampUnit(alpha, fallback: 1)
    }

    private enum CodingKeys: String, CodingKey {
        case red, green, blue, alpha
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            red: try container.decode(CGFloat.self, forKey: .red),
            green: try container.decode(CGFloat.self, forKey: .green),
            blue: try container.decode(CGFloat.self, forKey: .blue),
            alpha: try container.decode(CGFloat.self, forKey: .alpha)
        )
    }

    private static func clampUnit(_ value: CGFloat, fallback: CGFloat) -> CGFloat {
        min(1, max(0, value.isFinite ? value : fallback))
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

public struct AnnotationStyle: Sendable, Equatable, Hashable, Codable {
    public var strokeColor: RGBAColor
    /// Line width in logical points (scaled by `CanvasDocument.baseScaleFactor` when drawn in pixel space).
    public var lineWidth: CGFloat {
        didSet { lineWidth = Self.clampLineWidth(lineWidth) }
    }
    public var filled: Bool

    public init(strokeColor: RGBAColor, lineWidth: CGFloat = 3.0, filled: Bool = false) {
        self.strokeColor = strokeColor
        self.lineWidth = Self.clampLineWidth(lineWidth)
        self.filled = filled
    }

    private enum CodingKeys: String, CodingKey {
        case strokeColor, lineWidth, filled
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            strokeColor: try container.decode(RGBAColor.self, forKey: .strokeColor),
            lineWidth: try container.decode(CGFloat.self, forKey: .lineWidth),
            filled: try container.decode(Bool.self, forKey: .filled)
        )
    }

    private static func clampLineWidth(_ value: CGFloat) -> CGFloat {
        max(1.0, min(24.0, value.isFinite ? value : 3.0))
    }

    public static let defaultAnnotation = AnnotationStyle(strokeColor: .accentRed, lineWidth: 3.0, filled: false)
    public static let defaultHighlighter = AnnotationStyle(strokeColor: .accentYellow, lineWidth: 16.0, filled: false)
}

public enum RedactionStyle: String, Sendable, Equatable, Hashable, CaseIterable, Codable {
    case smartFill
    case pixelate
    case blur
}

public enum RedactionSeverity: String, Sendable, Equatable, Hashable, Codable {
    case high
    case medium
    case user
}

public enum RedactionSource: Sendable, Equatable, Hashable, Codable {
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
public enum AnnotationPayload: Sendable, Equatable, Codable {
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

public struct AnnotationItem: Sendable, Equatable, Identifiable, Codable {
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
