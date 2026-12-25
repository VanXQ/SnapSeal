import CanvasModel
import CoreGraphics
import CoreText
import Foundation

/// Parsed sRGB hex color components in `[0, 1]`.
public struct ParsedHexColor: Sendable, Equatable {
    public let hexString: String
    public let red: CGFloat
    public let green: CGFloat
    public let blue: CGFloat
    public let alpha: CGFloat
    public let hasExplicitAlpha: Bool

    public init(
        hexString: String,
        red: CGFloat,
        green: CGFloat,
        blue: CGFloat,
        alpha: CGFloat,
        hasExplicitAlpha: Bool = false
    ) {
        self.hexString = hexString
        self.red = red
        self.green = green
        self.blue = blue
        self.alpha = alpha
        self.hasExplicitAlpha = hasExplicitAlpha
    }
}

/// Thread-safe 2x Retina CoreGraphics/CoreText renderer for clipboard `#HEX` swatches and text/code cards.
public enum ClipboardContentRenderer {
    public static let retinaScale: CGFloat = 2.0

    private static let colorCardLogicalSize = CGSize(width: 220, height: 136)
    private static let textCardMinSize = CGSize(width: 140, height: 48)
    private static let textCardMaxContentSize = CGSize(width: 480, height: 640)
    private static let textHorizontalPadding: CGFloat = 16
    private static let textVerticalPadding: CGFloat = 14
    private static let maxTextCharacters = 4000
    private static let maxTextLines = 60

    public static func parseHexColor(_ raw: String) -> ParsedHexColor? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("#") else {
            return nil
        }

        let hexPart = String(trimmed.dropFirst())
        let count = hexPart.count
        guard count == 3 || count == 6 || count == 8 else {
            return nil
        }

        let asciiDigits = Array(hexPart.utf8)
        guard asciiDigits.count == count else {
            return nil
        }

        var nibbles: [UInt8] = []
        nibbles.reserveCapacity(count)
        for byte in asciiDigits {
            guard let value = hexNibble(for: byte) else {
                return nil
            }
            nibbles.append(value)
        }

        let rByte: UInt8
        let gByte: UInt8
        let bByte: UInt8
        let aByte: UInt8
        let hasAlpha: Bool
        let normalized: String

        switch count {
        case 3:
            rByte = nibbles[0] * 17
            gByte = nibbles[1] * 17
            bByte = nibbles[2] * 17
            aByte = 255
            hasAlpha = false
            normalized = String(format: "#%02X%02X%02X", rByte, gByte, bByte)
        case 6:
            rByte = (nibbles[0] << 4) | nibbles[1]
            gByte = (nibbles[2] << 4) | nibbles[3]
            bByte = (nibbles[4] << 4) | nibbles[5]
            aByte = 255
            hasAlpha = false
            normalized = String(format: "#%02X%02X%02X", rByte, gByte, bByte)
        case 8:
            rByte = (nibbles[0] << 4) | nibbles[1]
            gByte = (nibbles[2] << 4) | nibbles[3]
            bByte = (nibbles[4] << 4) | nibbles[5]
            aByte = (nibbles[6] << 4) | nibbles[7]
            hasAlpha = true
            normalized = String(format: "#%02X%02X%02X%02X", rByte, gByte, bByte, aByte)
        default:
            return nil
        }

        return ParsedHexColor(
            hexString: normalized,
            red: CGFloat(rByte) / 255.0,
            green: CGFloat(gByte) / 255.0,
            blue: CGFloat(bByte) / 255.0,
            alpha: CGFloat(aByte) / 255.0,
            hasExplicitAlpha: hasAlpha
        )
    }

    public static func renderTextOrColorCard(_ rawText: String, darkMode: Bool) -> ImageBackingStore? {
        let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return nil
        }

        if let hexColor = parseHexColor(trimmed) {
            return renderColorCard(hexColor, darkMode: darkMode)
        }
        return renderTextCard(rawText, darkMode: darkMode)
    }

    static func isLikelyCode(_ text: String) -> Bool {
        let strongCodeTokens = [
            "->", "=>", "===", "!==", "!=", "&&", "||",
            "/*", "*/", "{", "}", ");", "];"
        ]
        if strongCodeTokens.contains(where: { text.contains($0) }) {
            return true
        }
        if containsLineCommentOutsideURL(text) {
            return true
        }

        let alwaysCodeLinePrefixes = [
            "func ", "def ", "class ", "struct ", "enum ", "protocol ",
            "import ", "fn ", "public ", "private ", "internal ",
            "#include", "package "
        ]
        let contextualCodeLinePrefixes = ["let ", "var ", "const ", "return "]
        let contextualPunctuation: [Character] = ["=", ":", ";", "(", "[", "{", "\"", "'"]

        var lineCount = 0
        var hasIndentedLine = false
        for rawLine in text.split(separator: "\n", omittingEmptySubsequences: false) {
            lineCount += 1
            if rawLine.hasPrefix("    ") || rawLine.hasPrefix("\t") {
                hasIndentedLine = true
            }
            let trimmed = rawLine.drop(while: { $0 == " " || $0 == "\t" })
            guard !trimmed.isEmpty else { continue }

            if trimmed.count > 1 && trimmed.hasSuffix(";") {
                return true
            }
            if alwaysCodeLinePrefixes.contains(where: { trimmed.hasPrefix($0) }) {
                return true
            }
            if contextualCodeLinePrefixes.contains(where: { trimmed.hasPrefix($0) }),
               trimmed.contains(where: { contextualPunctuation.contains($0) }) {
                return true
            }
        }

        return lineCount >= 2 && hasIndentedLine
    }

    private static func containsLineCommentOutsideURL(_ text: String) -> Bool {
        var searchStart = text.startIndex
        while let range = text.range(of: "//", range: searchStart..<text.endIndex) {
            if range.lowerBound == text.startIndex {
                return true
            }
            let preceding = text[text.index(before: range.lowerBound)]
            if preceding != ":" {
                return true
            }
            searchStart = range.upperBound
        }
        return false
    }

    // MARK: - Private Rendering

    private static func renderColorCard(_ color: ParsedHexColor, darkMode: Bool) -> ImageBackingStore? {
        let size = colorCardLogicalSize
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        guard let ctx = makeRetinaContext(logicalSize: size, colorSpace: colorSpace) else {
            return nil
        }

        let cardRect = CGRect(origin: .zero, size: size)
        let backgroundColor = darkMode
            ? makeSRGB(colorSpace: colorSpace, r: 0.118, g: 0.125, b: 0.157, a: 1.0)
            : makeSRGB(colorSpace: colorSpace, r: 0.992, g: 0.992, b: 0.996, a: 1.0)
        let borderColor = darkMode
            ? makeSRGB(colorSpace: colorSpace, r: 1.0, g: 1.0, b: 1.0, a: 0.14)
            : makeSRGB(colorSpace: colorSpace, r: 0.0, g: 0.0, b: 0.0, a: 0.12)
        let primaryTextColor = darkMode
            ? makeSRGB(colorSpace: colorSpace, r: 0.95, g: 0.96, b: 0.98, a: 1.0)
            : makeSRGB(colorSpace: colorSpace, r: 0.10, g: 0.11, b: 0.14, a: 1.0)
        let secondaryTextColor = darkMode
            ? makeSRGB(colorSpace: colorSpace, r: 0.65, g: 0.68, b: 0.74, a: 1.0)
            : makeSRGB(colorSpace: colorSpace, r: 0.40, g: 0.43, b: 0.49, a: 1.0)

        drawCardChrome(in: ctx, rect: cardRect, cornerRadius: 12, fill: backgroundColor, stroke: borderColor)

        // Swatch rectangle in top section (CoreGraphics y=0 is bottom).
        let swatchRect = CGRect(x: 10, y: 54, width: size.width - 20, height: 72)
        let swatchPath = CGPath(roundedRect: swatchRect, cornerWidth: 8, cornerHeight: 8, transform: nil)

        ctx.saveGState()
        ctx.addPath(swatchPath)
        ctx.clip()

        if color.alpha < 1.0 {
            drawCheckerboard(in: ctx, rect: swatchRect, tileSize: 8, colorSpace: colorSpace)
        }

        let swatchCGColor = makeSRGB(
            colorSpace: colorSpace,
            r: color.red,
            g: color.green,
            b: color.blue,
            a: color.alpha
        )
        ctx.setFillColor(swatchCGColor)
        ctx.fill(swatchRect)
        ctx.restoreGState()

        ctx.saveGState()
        ctx.addPath(CGPath(roundedRect: swatchRect.insetBy(dx: 0.5, dy: 0.5), cornerWidth: 7.5, cornerHeight: 7.5, transform: nil))
        ctx.setStrokeColor(borderColor)
        ctx.setLineWidth(1.0)
        ctx.strokePath()
        ctx.restoreGState()

        // Hex label + RGB/RGBA subtitle.
        let rInt = Int((color.red * 255.0).rounded())
        let gInt = Int((color.green * 255.0).rounded())
        let bInt = Int((color.blue * 255.0).rounded())
        let subtitle: String
        if color.hasExplicitAlpha {
            let alphaPct = Int((color.alpha * 100.0).rounded())
            subtitle = "RGBA(\(rInt), \(gInt), \(bInt), \(alphaPct)%)"
        } else {
            subtitle = "RGB(\(rInt), \(gInt), \(bInt))"
        }

        let hexFont = makeMonospaceFont(size: 14, bold: true)
        let subtitleFont = makeSystemFont(size: 11)

        drawText(
            color.hexString,
            in: CGRect(x: 12, y: 27, width: size.width - 24, height: 22),
            font: hexFont,
            color: primaryTextColor,
            lineSpacing: 1,
            context: ctx
        )
        drawText(
            subtitle,
            in: CGRect(x: 12, y: 9, width: size.width - 24, height: 18),
            font: subtitleFont,
            color: secondaryTextColor,
            lineSpacing: 1,
            context: ctx
        )

        guard let image = ctx.makeImage() else {
            return nil
        }
        return ImageBackingStore(cgImage: image, scaleFactor: retinaScale)
    }

    private static func renderTextCard(_ rawText: String, darkMode: Bool) -> ImageBackingStore? {
        let preparedText = sanitizeTextForRendering(rawText)
        guard !preparedText.isEmpty else {
            return nil
        }

        let isCode = isLikelyCode(preparedText)
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()

        let backgroundColor = darkMode
            ? makeSRGB(colorSpace: colorSpace, r: 0.110, g: 0.118, b: 0.145, a: 1.0)
            : makeSRGB(colorSpace: colorSpace, r: 0.985, g: 0.988, b: 0.995, a: 1.0)
        let borderColor = darkMode
            ? makeSRGB(colorSpace: colorSpace, r: 1.0, g: 1.0, b: 1.0, a: 0.14)
            : makeSRGB(colorSpace: colorSpace, r: 0.0, g: 0.0, b: 0.0, a: 0.12)
        let textColor = darkMode
            ? makeSRGB(colorSpace: colorSpace, r: 0.93, g: 0.95, b: 0.98, a: 1.0)
            : makeSRGB(colorSpace: colorSpace, r: 0.11, g: 0.12, b: 0.16, a: 1.0)

        let font = isCode ? makeMonospaceFont(size: 13, bold: false) : makeSystemFont(size: 14)
        let lineSpacing: CGFloat = isCode ? 3.5 : 4.0
        let attributed = makeAttributedString(
            preparedText,
            font: font,
            color: textColor,
            lineSpacing: lineSpacing
        )

        let framesetter = CTFramesetterCreateWithAttributedString(attributed)
        var fitRange = CFRange(location: 0, length: 0)
        let suggested = CTFramesetterSuggestFrameSizeWithConstraints(
            framesetter,
            CFRange(location: 0, length: 0),
            nil,
            textCardMaxContentSize,
            &fitRange
        )

        let contentWidth = min(textCardMaxContentSize.width, max(1, ceil(suggested.width) + 2))
        let contentHeight = min(textCardMaxContentSize.height, max(1, ceil(suggested.height) + 2))

        let logicalWidth = max(textCardMinSize.width, contentWidth + textHorizontalPadding * 2)
        let logicalHeight = max(textCardMinSize.height, contentHeight + textVerticalPadding * 2)
        let cardSize = CGSize(width: logicalWidth, height: logicalHeight)

        guard let ctx = makeRetinaContext(logicalSize: cardSize, colorSpace: colorSpace) else {
            return nil
        }

        drawCardChrome(
            in: ctx,
            rect: CGRect(origin: .zero, size: cardSize),
            cornerRadius: 10,
            fill: backgroundColor,
            stroke: borderColor
        )

        let textRect = CGRect(
            x: textHorizontalPadding,
            y: max(textVerticalPadding, (logicalHeight - contentHeight) * 0.5),
            width: logicalWidth - textHorizontalPadding * 2,
            height: contentHeight
        )
        let path = CGPath(rect: textRect, transform: nil)
        let frame = CTFramesetterCreateFrame(framesetter, CFRange(location: 0, length: 0), path, nil)
        ctx.textMatrix = .identity
        CTFrameDraw(frame, ctx)

        guard let image = ctx.makeImage() else {
            return nil
        }
        return ImageBackingStore(cgImage: image, scaleFactor: retinaScale)
    }

    private static func sanitizeTextForRendering(_ raw: String) -> String {
        var keptLines: [Substring] = []
        keptLines.reserveCapacity(min(maxTextLines, 64))

        var usedChars = 0
        var hasStartedContent = false
        var truncatedWithMoreContent = false

        let scalars = raw.unicodeScalars
        var cursor = scalars.startIndex
        let end = scalars.endIndex

        while cursor < end {
            let lineStart = cursor
            while cursor < end && scalars[cursor] != "\n" && scalars[cursor] != "\r" {
                scalars.formIndex(after: &cursor)
            }
            let lineEnd = cursor

            if cursor < end {
                let separator = scalars[cursor]
                scalars.formIndex(after: &cursor)
                if separator == "\r", cursor < end, scalars[cursor] == "\n" {
                    scalars.formIndex(after: &cursor)
                }
            }

            let line = raw[lineStart..<lineEnd]
            let isBlank = isBlankSubstring(line)

            if !hasStartedContent {
                if isBlank {
                    continue
                }
                hasStartedContent = true
            }

            if keptLines.count >= maxTextLines {
                if !isBlank || hasNonWhitespace(in: raw[cursor..<end]) {
                    truncatedWithMoreContent = true
                }
                break
            }

            let newlineCost = keptLines.isEmpty ? 0 : 1
            let remainingBudget = maxTextCharacters - usedChars - newlineCost
            if remainingBudget <= 0 {
                if !isBlank || hasNonWhitespace(in: raw[cursor..<end]) {
                    truncatedWithMoreContent = true
                }
                break
            }

            if let cutoff = line.index(line.startIndex, offsetBy: remainingBudget, limitedBy: line.endIndex),
               cutoff < line.endIndex {
                let clipped = line[..<cutoff]
                let remainder = line[cutoff...]
                keptLines.append(clipped)
                usedChars += newlineCost + remainingBudget
                if !isBlankSubstring(remainder) || hasNonWhitespace(in: raw[cursor..<end]) {
                    truncatedWithMoreContent = true
                }
                break
            } else {
                keptLines.append(line)
                usedChars += newlineCost + line.count
            }
        }

        while let last = keptLines.last, isBlankSubstring(last) {
            keptLines.removeLast()
        }

        guard !keptLines.isEmpty else {
            return ""
        }

        var result = ""
        result.reserveCapacity(usedChars + (truncatedWithMoreContent ? 1 : 0))
        for (index, line) in keptLines.enumerated() {
            if index > 0 {
                result.append("\n")
            }
            result.append(contentsOf: line)
        }
        if truncatedWithMoreContent {
            result.append("…")
        }
        return result
    }

    private static func isBlankSubstring(_ substring: Substring) -> Bool {
        substring.unicodeScalars.allSatisfy { $0.properties.isWhitespace }
    }

    private static func hasNonWhitespace(in substring: Substring) -> Bool {
        substring.unicodeScalars.contains { !$0.properties.isWhitespace }
    }

    private static func makeRetinaContext(logicalSize: CGSize, colorSpace: CGColorSpace) -> CGContext? {
        let pixelWidth = max(1, Int((logicalSize.width * retinaScale).rounded(.up)))
        let pixelHeight = max(1, Int((logicalSize.height * retinaScale).rounded(.up)))

        guard let ctx = CGContext(
            data: nil,
            width: pixelWidth,
            height: pixelHeight,
            bitsPerComponent: 8,
            bytesPerRow: pixelWidth * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return nil
        }

        ctx.scaleBy(x: retinaScale, y: retinaScale)
        ctx.setAllowsAntialiasing(true)
        ctx.setShouldAntialias(true)
        ctx.setAllowsFontSmoothing(true)
        ctx.setShouldSmoothFonts(true)
        ctx.setAllowsFontSubpixelPositioning(true)
        ctx.setShouldSubpixelPositionFonts(true)
        return ctx
    }

    private static func drawCardChrome(
        in ctx: CGContext,
        rect: CGRect,
        cornerRadius: CGFloat,
        fill: CGColor,
        stroke: CGColor
    ) {
        let fillPath = CGPath(roundedRect: rect, cornerWidth: cornerRadius, cornerHeight: cornerRadius, transform: nil)
        ctx.saveGState()
        ctx.addPath(fillPath)
        ctx.setFillColor(fill)
        ctx.fillPath()
        ctx.restoreGState()

        let strokeRect = rect.insetBy(dx: 0.5, dy: 0.5)
        let strokePath = CGPath(
            roundedRect: strokeRect,
            cornerWidth: max(0, cornerRadius - 0.5),
            cornerHeight: max(0, cornerRadius - 0.5),
            transform: nil
        )
        ctx.saveGState()
        ctx.addPath(strokePath)
        ctx.setStrokeColor(stroke)
        ctx.setLineWidth(1.0)
        ctx.strokePath()
        ctx.restoreGState()
    }

    private static func drawCheckerboard(
        in ctx: CGContext,
        rect: CGRect,
        tileSize: CGFloat,
        colorSpace: CGColorSpace
    ) {
        let light = makeSRGB(colorSpace: colorSpace, r: 0.88, g: 0.88, b: 0.90, a: 1.0)
        let dark = makeSRGB(colorSpace: colorSpace, r: 0.72, g: 0.72, b: 0.76, a: 1.0)

        ctx.setFillColor(light)
        ctx.fill(rect)

        ctx.setFillColor(dark)
        let cols = Int(ceil(rect.width / tileSize))
        let rows = Int(ceil(rect.height / tileSize))
        for row in 0..<rows {
            for col in 0..<cols where (row + col).isMultiple(of: 2) {
                let tile = CGRect(
                    x: rect.minX + CGFloat(col) * tileSize,
                    y: rect.minY + CGFloat(row) * tileSize,
                    width: tileSize,
                    height: tileSize
                )
                ctx.fill(tile)
            }
        }
    }

    private static func drawText(
        _ text: String,
        in rect: CGRect,
        font: CTFont,
        color: CGColor,
        lineSpacing: CGFloat,
        context: CGContext
    ) {
        let attributed = makeAttributedString(text, font: font, color: color, lineSpacing: lineSpacing)
        let framesetter = CTFramesetterCreateWithAttributedString(attributed)
        let path = CGPath(rect: rect, transform: nil)
        let frame = CTFramesetterCreateFrame(framesetter, CFRange(location: 0, length: 0), path, nil)
        context.saveGState()
        context.textMatrix = .identity
        CTFrameDraw(frame, context)
        context.restoreGState()
    }

    private static func makeAttributedString(
        _ text: String,
        font: CTFont,
        color: CGColor,
        lineSpacing: CGFloat
    ) -> CFAttributedString {
        var spacing = lineSpacing
        var breakMode = CTLineBreakMode.byWordWrapping
        let paragraphStyle = withUnsafePointer(to: &spacing) { spacingPtr in
            withUnsafePointer(to: &breakMode) { breakModePtr in
                let settings = [
                    CTParagraphStyleSetting(
                        spec: .lineSpacingAdjustment,
                        valueSize: MemoryLayout<CGFloat>.size,
                        value: spacingPtr
                    ),
                    CTParagraphStyleSetting(
                        spec: .lineBreakMode,
                        valueSize: MemoryLayout<CTLineBreakMode>.size,
                        value: breakModePtr
                    )
                ]
                return CTParagraphStyleCreate(settings, settings.count)
            }
        }

        let attributes: [CFString: Any] = [
            kCTFontAttributeName: font,
            kCTForegroundColorAttributeName: color,
            kCTParagraphStyleAttributeName: paragraphStyle
        ]
        return CFAttributedStringCreate(kCFAllocatorDefault, text as CFString, attributes as CFDictionary)
    }

    private static func makeSystemFont(size: CGFloat) -> CTFont {
        CTFontCreateUIFontForLanguage(.system, size, nil)
            ?? CTFontCreateWithName("Helvetica Neue" as CFString, size, nil)
    }

    private static func makeMonospaceFont(size: CGFloat, bold: Bool) -> CTFont {
        let base = CTFontCreateUIFontForLanguage(.userFixedPitch, size, nil)
            ?? CTFontCreateWithName("Menlo" as CFString, size, nil)
        if bold,
           let boldFont = CTFontCreateCopyWithSymbolicTraits(base, size, nil, .boldTrait, .boldTrait) {
            return boldFont
        }
        return base
    }

    private static func makeSRGB(
        colorSpace: CGColorSpace,
        r: CGFloat,
        g: CGFloat,
        b: CGFloat,
        a: CGFloat
    ) -> CGColor {
        CGColor(colorSpace: colorSpace, components: [r, g, b, a])
            ?? CGColor(red: r, green: g, blue: b, alpha: a)
    }

    private static func hexNibble(for asciiByte: UInt8) -> UInt8? {
        switch asciiByte {
        case 48...57: // '0'...'9'
            return asciiByte - 48
        case 65...70: // 'A'...'F'
            return asciiByte - 55
        case 97...102: // 'a'...'f'
            return asciiByte - 87
        default:
            return nil
        }
    }
}
