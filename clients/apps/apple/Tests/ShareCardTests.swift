@testable import Comma
import CoreImage
import XCTest

/// A selection as its share card: what the card takes of the text around it, how its lines break, and that the
/// rendered picture carries codes a camera reads.
@MainActor final class ShareCardTests: XCTestCase {
    /// A selection inside a paragraph runs into the words beside it; one that ends its block stands apart from the
    /// next. The bubble's markers and tabs are not carried as layout.
    func testASelectionKeepsHowItMeetsTheTextAroundIt() throws {
        let text = "OpenAI or Anthropic may have solved it.\nTerence Tao: ideally they would work together.\n•\tone"
        let source = text as NSString
        let inline = try XCTUnwrap(ShareCardText.selection(in: text, range: source.range(of: "ropic may"), breaks: .blocks))
        XCTAssertEqual(inline.selectedText, "ropic may")
        XCTAssertEqual(inline.beforeContext, "OpenAI or Anth")
        XCTAssertEqual(inline.beforeJoin, .inline)
        XCTAssertEqual(inline.afterJoin, .inlineSpace)
        XCTAssertEqual(inline.afterContext, "have solved it.\n\nTerence Tao: ideally they would work together.\n\n• one")

        let block = try XCTUnwrap(ShareCardText.selection(in: text, range: source.range(of: "have solved it.\nTerence Tao:"), breaks: .blocks))
        XCTAssertEqual(block.selectedText, "have solved it.\n\nTerence Tao:")
        XCTAssertEqual(block.beforeJoin, .inlineSpace)
        let whole = try XCTUnwrap(ShareCardText.selection(in: text, range: source.range(of: "OpenAI or Anthropic may have solved it."), breaks: .blocks))
        XCTAssertEqual(whole.beforeJoin, .paragraph)
        XCTAssertEqual(whole.afterJoin, .paragraph)

        // Lines the writer broke stay lines.
        let code = try XCTUnwrap(ShareCardText.selection(in: "let a = 1\nlet b = 2", range: NSRange(location: 0, length: 19), breaks: .lines))
        XCTAssertEqual(code.selectedText, "let a = 1\nlet b = 2")
        XCTAssertNil(ShareCardText.selection(in: "a  b", range: NSRange(location: 1, length: 2), breaks: .lines))
    }

    /// The card shows about two lines of context on each side, cut at the selection's edge and never inside a word.
    func testContextIsBoundedAndCutCleanly() {
        let card = ShareCardText.plan(SelectionShare(
            selectedText: "ropic 可能已经在内部做出了他们手里的题，却没有公开。\n\n陶哲轩：理想情况下，科技公司应该在让机器自动生成证明之前，就和数学界合作。",
            beforeContext: "这是一段较长的前文背景，用来测试前文上下文会被干净地截取到约两行以内，同时保留紧贴选中起点的部分。OpenAI 或 Anth",
            afterContext: "完全不同。公司是在解数学题，可它们主要想做的是训练自己的模型，这与学界公开验证的激励机制存在根本冲突。",
            beforeJoin: .inline, afterJoin: .inline))
        XCTAssertTrue(card.beforeContext.hasSuffix("OpenAI 或 Anth"))
        XCTAssertLessThanOrEqual(ShareCardText.measureUnits(card.beforeContext), ShareCardText.contextMaxUnits + 1)
        XCTAssertTrue(card.afterContext.hasPrefix("完全不同。"))
        XCTAssertLessThanOrEqual(ShareCardText.measureUnits(card.afterContext), ShareCardText.contextMaxUnits)
        XCTAssertEqual(card.beforeJoin, .inline)

        let source = "International typographic design emphasizes grid discipline and asymmetrical clarity across editorial publications."
        let before = ShareCardText.trimBefore(source, maxUnits: 20)
        XCTAssertTrue(source.contains(" " + before))
        XCTAssertTrue(before.hasSuffix("publications."))
        let after = ShareCardText.trimAfter("Furthermore, disciplined whitespace anchors visual hierarchy across every responsive viewport.", maxUnits: 20)
        XCTAssertTrue(after.hasPrefix("Furthermore"))
        XCTAssertFalse(after.hasSuffix("anch"))
    }

    /// One card holds 600 visible characters; spaces and line breaks do not count.
    func testOneCardHoldsSixHundredVisibleCharacters() {
        let atLimit = String(repeating: "字", count: ShareCardText.maxChars)
        XCTAssertFalse(ShareCardText.exceedsLimit(atLimit + "   \n\n  "))
        XCTAssertTrue(ShareCardText.exceedsLimit(atLimit + "字"))
    }

    /// Lines keep to the measure, closing punctuation never starts one, and a Latin word is not split.
    func testLinesKeepToTheMeasure() {
        let slice = ShareCardSlice(
            beforeContext: "提到，他的一些博士生很焦虑，担心 OpenAI 或 Anth", beforeJoin: .inline,
            selectedText: "ropic 可能已经在内部做出了他们手里的题，却没有公开。可成果一公布，又往往会因为质量受到学界质疑。实验室和数学界应该怎么合作？\n\n陶哲轩：理想情况下，科技公司应该在让机器自动生成证明之前，就和数学界合作。",
            afterContext: "完全不同。公司是在解数学题，可它们主要想做的是训练自己的模型。", afterJoin: .inline)
        let font = UIFont.systemFont(ofSize: 17.5)
        let lines = ShareCardRenderer.lines(slice, font: font, maxWidth: 360)
        XCTAssertGreaterThan(lines.count, 6)
        for line in lines {
            // A closing mark may hang past the measure, into the margin.
            XCTAssertLessThanOrEqual((line.text as NSString).size(withAttributes: [.font: font]).width, 360 + font.pointSize * 1.5)
            XCTAssertFalse("，。！？；：、".contains(line.text.first!), line.text)
        }
        XCTAssertEqual(lines.filter(\.paragraphEnd).count, 1)
        // The context and the selection share the line they meet on.
        XCTAssertTrue(lines.contains { $0.segments.count == 2 && $0.text.contains("Anthropic") })
    }

    /// The picture is 1,320 pixels wide, the selection is darker than the context that fades toward the page's
    /// edges, and both store codes read back as their store's address.
    func testTheRenderedCardCarriesBothStoreCodes() throws {
        let slice = ShareCardText.plan(SelectionShare(
            selectedText: "ropic 可能已经在内部做出了他们手里的题，却没有公开。可成果一公布，又往往会因为质量受到学界质疑。",
            beforeContext: "提到，他的一些博士生很焦虑，担心 OpenAI 或 Anth",
            afterContext: "完全不同。公司是在解数学题，可它们主要想做的是训练自己的模型。", beforeJoin: .inline, afterJoin: .inline))
        let card = ShareCardRenderer.render(slice, title: "整理陶哲轩访谈：AI 证明与数学界合作要点", date: Date(timeIntervalSince1970: 1_795_737_600))
        let image = try XCTUnwrap(card.image.cgImage)
        XCTAssertEqual(image.width, 1320)
        XCTAssertEqual(CGFloat(image.height), card.size.height * 3)
        XCTAssertGreaterThanOrEqual(card.size.height, 560)

        if let path = ProcessInfo.processInfo.environment["SHARE_CARD_SHOT"], !path.isEmpty {
            try card.image.pngData()?.write(to: URL(fileURLWithPath: path))
        }
        let attachment = XCTAttachment(image: card.image)
        attachment.lifetime = .keepAlways
        add(attachment)

        let detector = try XCTUnwrap(CIDetector(ofType: CIDetectorTypeQRCode, context: nil, options: [CIDetectorAccuracy: CIDetectorAccuracyHigh]))
        func read(_ rect: CGRect) throws -> String? {
            let pixels = rect.insetBy(dx: -6, dy: -6).applying(CGAffineTransform(scaleX: 3, y: 3))
            let crop = try XCTUnwrap(image.cropping(to: pixels))
            return detector.features(in: CIImage(cgImage: crop)).compactMap { ($0 as? CIQRCodeFeature)?.messageString }.first
        }
        XCTAssertEqual(try read(card.iosCode), ShareCardArt.iosStore)
        XCTAssertEqual(try read(card.androidCode), ShareCardArt.androidStore)

        // The body in grey, a row of pixels at a time: the darkest pixel of each row.
        let body = try XCTUnwrap(image.cropping(to: CGRect(x: 120, y: 180, width: 1080, height: image.height - 180 - 420)))
        var pixels = [UInt8](repeating: 0, count: body.width * body.height)
        let context = try XCTUnwrap(CGContext(data: &pixels, width: body.width, height: body.height, bitsPerComponent: 8,
                                              bytesPerRow: body.width, space: CGColorSpaceCreateDeviceGray(),
                                              bitmapInfo: CGImageAlphaInfo.none.rawValue))
        context.draw(body, in: CGRect(x: 0, y: 0, width: body.width, height: body.height))
        let darkest = (0..<body.height).map { row in pixels[(row * body.width)..<((row + 1) * body.width)].min() ?? 255 }
        XCTAssertLessThan(try XCTUnwrap(darkest.min()), 80, "The selection is in ink")
        // The context's first line starts all but faded into the paper and darkens toward the selection.
        let firstText = try XCTUnwrap(darkest.firstIndex { $0 < 240 })
        XCTAssertGreaterThan(try XCTUnwrap(darkest[firstText..<(firstText + 12)].min()), 205, "The context fades in from the paper")
    }
}
