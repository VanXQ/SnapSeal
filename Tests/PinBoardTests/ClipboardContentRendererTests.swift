import CoreGraphics
import Testing
@testable import PinBoard

@Test func hexColorParserRecognizes3And6And8DigitHex() {
    let red3 = ClipboardContentRenderer.parseHexColor("#F00")
    #expect(red3 != nil)
    #expect(red3?.hexString == "#FF0000")
    #expect(abs((red3?.red ?? 0) - 1.0) < 0.01)
    #expect(abs((red3?.green ?? 1) - 0.0) < 0.01)

    let accent6 = ClipboardContentRenderer.parseHexColor("  #1E88E5 \n")
    #expect(accent6 != nil)
    #expect(accent6?.hexString == "#1E88E5")
    #expect(abs((accent6?.blue ?? 0) - (0xE5 / 255.0)) < 0.01)

    let alpha8 = ClipboardContentRenderer.parseHexColor("#1E88E580")
    #expect(alpha8 != nil)
    #expect(alpha8?.hexString == "#1E88E580")
    #expect(abs((alpha8?.alpha ?? 0) - (0x80 / 255.0)) < 0.01)

    #expect(ClipboardContentRenderer.parseHexColor("not-a-color") == nil)
    #expect(ClipboardContentRenderer.parseHexColor("#12345") == nil)
    #expect(ClipboardContentRenderer.parseHexColor("#12345G") == nil)
    #expect(ClipboardContentRenderer.parseHexColor("1E88E5") == nil)
    #expect(ClipboardContentRenderer.parseHexColor("#Ｆ００") == nil)
    #expect(ClipboardContentRenderer.parseHexColor("#F0\u{0301}0") == nil)
}

@Test func colorCardRendersAt2xRetinaScale() throws {
    let backing = try #require(ClipboardContentRenderer.renderTextOrColorCard("#3B82F6", darkMode: true))
    #expect(backing.scaleFactor == 2.0)
    #expect(backing.pixelSize.width >= 200)
    #expect(backing.pixelSize.height >= 120)

    let alphaBacking = try #require(ClipboardContentRenderer.renderTextOrColorCard("#1E88E580", darkMode: false))
    #expect(alphaBacking.scaleFactor == 2.0)
    #expect(alphaBacking.pixelSize.width >= 200)
    #expect(alphaBacking.pixelSize.height >= 120)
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

    let darkProse = try #require(ClipboardContentRenderer.renderTextOrColorCard("Remember to check release notes before shipping.", darkMode: true))
    #expect(darkProse.scaleFactor == 2.0)
    #expect(darkProse.pixelSize.width > 100)
    #expect(darkProse.pixelSize.height > 40)
}

@Test func emptyOrWhitespaceTextReturnsNil() {
    #expect(ClipboardContentRenderer.renderTextOrColorCard("", darkMode: false) == nil)
    #expect(ClipboardContentRenderer.renderTextOrColorCard("   \n\t  ", darkMode: true) == nil)
}

@Test func colorCardPaintsRequestedSwatchColorAndTextCardDrawsInk() throws {
    let colorBacking = try #require(ClipboardContentRenderer.renderTextOrColorCard("#3B82F6", darkMode: true))
    let cgImage = colorBacking.cgImage
    let width = cgImage.width
    let height = cgImage.height

    var pixels = [UInt8](repeating: 0, count: width * height * 4)
    let ctx = try #require(CGContext(
        data: &pixels,
        width: width,
        height: height,
        bitsPerComponent: 8,
        bytesPerRow: width * 4,
        space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ))
    ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))

    // Sample center of top swatch (top-down y ~ 25% of height, x = 50% of width).
    let sampleX = width / 2
    let sampleY = height / 4
    let offset = (sampleY * width + sampleX) * 4
    #expect(abs(Int(pixels[offset]) - 0x3B) <= 4)
    #expect(abs(Int(pixels[offset + 1]) - 0x82) <= 4)
    #expect(abs(Int(pixels[offset + 2]) - 0xF6) <= 4)
    #expect(pixels[offset + 3] == 255)

    // Verify code detection does not misclassify plain prose or URLs.
    #expect(ClipboardContentRenderer.isLikelyCode("func greet() -> String { \"hi\" }"))
    #expect(ClipboardContentRenderer.isLikelyCode("let count = 42"))
    #expect(ClipboardContentRenderer.isLikelyCode("// comment line"))
    #expect(!ClipboardContentRenderer.isLikelyCode("Buy milk and eggs tomorrow"))
    #expect(!ClipboardContentRenderer.isLikelyCode("let me know when you return"))
    #expect(!ClipboardContentRenderer.isLikelyCode("https://example.com/docs/v1"))

    let textBacking = try #require(ClipboardContentRenderer.renderTextOrColorCard("Hello SnapSeal", darkMode: false))
    let textImage = textBacking.cgImage
    var textPixels = [UInt8](repeating: 0, count: textImage.width * textImage.height * 4)
    let textCtx = try #require(CGContext(
        data: &textPixels,
        width: textImage.width,
        height: textImage.height,
        bitsPerComponent: 8,
        bytesPerRow: textImage.width * 4,
        space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ))
    textCtx.draw(textImage, in: CGRect(x: 0, y: 0, width: textImage.width, height: textImage.height))

    var hasDarkTextPixel = false
    for idx in stride(from: 0, to: textPixels.count, by: 4) {
        if textPixels[idx] < 100 && textPixels[idx + 1] < 100 && textPixels[idx + 2] < 100 && textPixels[idx + 3] > 200 {
            hasDarkTextPixel = true
            break
        }
    }
    #expect(hasDarkTextPixel)

    // Verify dark-mode text card draws light ink on dark background.
    let darkBacking = try #require(ClipboardContentRenderer.renderTextOrColorCard("Dark Mode Ink", darkMode: true))
    let darkImage = darkBacking.cgImage
    var darkPixels = [UInt8](repeating: 0, count: darkImage.width * darkImage.height * 4)
    let darkCtx = try #require(CGContext(
        data: &darkPixels,
        width: darkImage.width,
        height: darkImage.height,
        bitsPerComponent: 8,
        bytesPerRow: darkImage.width * 4,
        space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ))
    darkCtx.draw(darkImage, in: CGRect(x: 0, y: 0, width: darkImage.width, height: darkImage.height))

    var hasLightTextPixel = false
    for idx in stride(from: 0, to: darkPixels.count, by: 4) {
        if darkPixels[idx] > 180 && darkPixels[idx + 1] > 180 && darkPixels[idx + 2] > 180 && darkPixels[idx + 3] > 200 {
            hasLightTextPixel = true
            break
        }
    }
    #expect(hasLightTextPixel)
}

@Test func extremeAndUnicodeTextInputsStayBoundedAndFast() throws {
    // 10,000-char unbroken string caps cleanly within max 2x Retina bounds (1024x1336).
    let longUnbroken = String(repeating: "A", count: 10_000)
    let unbrokenBacking = try #require(ClipboardContentRenderer.renderTextOrColorCard(longUnbroken, darkMode: false))
    #expect(unbrokenBacking.scaleFactor == 2.0)
    #expect(unbrokenBacking.pixelSize.width <= 1024)
    #expect(unbrokenBacking.pixelSize.height <= 1336)

    // >60 lines & >4000 chars truncates cleanly within bounds.
    let manyLines = (1...120).map { "Line \($0): " + String(repeating: "x", count: 50) }.joined(separator: "\n")
    let manyLinesBacking = try #require(ClipboardContentRenderer.renderTextOrColorCard(manyLines, darkMode: true))
    #expect(manyLinesBacking.pixelSize.width <= 1024)
    #expect(manyLinesBacking.pixelSize.height <= 1336)

    // 5,000 leading blank lines skip in linear time and render compactly.
    let leadingBlanks = String(repeating: "   \r\n", count: 5_000) + "Compact line after blanks"
    let blanksBacking = try #require(ClipboardContentRenderer.renderTextOrColorCard(leadingBlanks, darkMode: false))
    #expect(blanksBacking.scaleFactor == 2.0)
    #expect(blanksBacking.pixelSize.height < 200)

    // Unicode / CJK / emoji / CRLF input renders cleanly at 2x Retina.
    let unicodeCRLF = "你好，SnapSeal！🚀✨\r\n日本語テスト\r\n한국어 테스트"
    let unicodeBacking = try #require(ClipboardContentRenderer.renderTextOrColorCard(unicodeCRLF, darkMode: true))
    #expect(unicodeBacking.scaleFactor == 2.0)
    #expect(unicodeBacking.pixelSize.width > 100)
    #expect(unicodeBacking.pixelSize.height > 80)
}

@Test func rendererIsSafeUnderConcurrentParallelInvocations() async {
    let inputs = ["#FF3B30", "#34C759", "#007AFF80", "let x = 42", "Plain note for concurrent test"]
    let renderedCount = await withTaskGroup(of: Bool.self) { group in
        for index in 0..<20 {
            let text = inputs[index % inputs.count]
            let dark = index.isMultiple(of: 2)
            group.addTask {
                guard let store = ClipboardContentRenderer.renderTextOrColorCard(text, darkMode: dark) else {
                    return false
                }
                return store.scaleFactor == 2.0 && store.pixelSize.width > 0 && store.pixelSize.height > 0
            }
        }
        var count = 0
        for await ok in group where ok {
            count += 1
        }
        return count
    }
    #expect(renderedCount == 20)
}
