@testable import Comma
import CoreImage
import Metal
import UIKit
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

    /// Short and medium cards fit whole above the share sheet; very long cards hold a readable width and scroll in
    /// place rather than shrinking into an unreadable strip. Compact landscape hides the preview cleanly.
    func testPreviewLayoutFitsShortCardsAndScrollsLongCards() {
        let phone = CGSize(width: 402, height: 874)

        let short = ShareCardPreviewLayout.compute(
            containerSize: phone, safeAreaTop: 59, safeAreaBottom: 34,
            isRegularWidth: false, sheetTopY: 446, cardSize: CGSize(width: 440, height: 560)
        )
        XCTAssertTrue(short.showsPreview)
        XCTAssertFalse(short.isScrollable)
        XCTAssertEqual(short.contentHeight, short.cardFrame.height, accuracy: 1)
        XCTAssertEqual(short.slit.edge, .top)
        XCTAssertEqual(short.slit.center, phone.width / 2, "The card comes out of the island's middle")
        XCTAssertGreaterThanOrEqual(short.cardFrame.minY, short.slit.depth + 18)
        XCTAssertLessThanOrEqual(short.cardFrame.maxY, 446 - 16)
        XCTAssertGreaterThanOrEqual(short.cardFrame.width, 228)
        XCTAssertLessThan(short.neckWidth, 95)
        XCTAssertNotNil(short.islandBaseRect, "Dynamic Island iPhones compute a resting pill rect for pulse feedback")

        // Model-specific resting pill widths: iPhone 18 Pro (19,x) uses narrow ~94.7 pt pill; older Dynamic Island phones use 125 pt.
        let i18 = ShareCardPreviewLayout.compute(
            containerSize: phone, safeAreaTop: 62, safeAreaBottom: 34,
            isRegularWidth: false, sheetTopY: 446, cardSize: CGSize(width: 440, height: 560),
            modelIdentifier: "iPhone19,2"
        )
        let i16 = ShareCardPreviewLayout.compute(
            containerSize: phone, safeAreaTop: 62, safeAreaBottom: 34,
            isRegularWidth: false, sheetTopY: 446, cardSize: CGSize(width: 440, height: 560),
            modelIdentifier: "iPhone17,1"
        )
        XCTAssertEqual(i18.islandBaseRect?.width ?? 0, 94.67, accuracy: 0.1)
        XCTAssertEqual(i16.islandBaseRect?.width ?? 0, 125.0, accuracy: 0.1)

        let long = ShareCardPreviewLayout.compute(
            containerSize: phone, safeAreaTop: 59, safeAreaBottom: 34,
            isRegularWidth: false, sheetTopY: 446, cardSize: CGSize(width: 440, height: 1320)
        )
        XCTAssertTrue(long.showsPreview)
        XCTAssertTrue(long.isScrollable, "A 3:1 card must scroll instead of crushing its width")
        XCTAssertGreaterThanOrEqual(long.cardFrame.width, 228)
        XCTAssertLessThanOrEqual(long.cardFrame.maxY, 446 - 16)
        XCTAssertGreaterThan(long.contentHeight, long.cardFrame.height * 1.8)

        let landscape = ShareCardPreviewLayout.compute(
            containerSize: CGSize(width: 874, height: 402), safeAreaTop: 0, safeAreaBottom: 21,
            isRegularWidth: false, sheetTopY: 190, cardSize: CGSize(width: 440, height: 560)
        )
        XCTAssertFalse(landscape.showsPreview)

        let ipad = ShareCardPreviewLayout.compute(
            containerSize: CGSize(width: 1024, height: 1366), safeAreaTop: 24, safeAreaBottom: 20,
            isRegularWidth: true, occlusionRect: CGRect(x: 0, y: 0, width: 1024, height: 24),
            sheetTopY: nil, cardSize: CGSize(width: 440, height: 1200)
        )
        XCTAssertTrue(ipad.showsPreview)
        XCTAssertEqual(ipad.slit, ShareCardGenieSlit(edge: .top, depth: 0, center: ipad.cardFrame.midX), "The status bar is no housing: out of the top edge over the card")
        XCTAssertNil(ipad.islandBaseRect)
        XCTAssertNil(ipad.housingBaseRect)
        XCTAssertGreaterThanOrEqual(ipad.cardFrame.width, 260)
        if case .sideBySide(let anchor) = ipad.popoverPlacement {
            XCTAssertGreaterThan(anchor.x, ipad.cardFrame.maxX)
        } else {
            XCTFail("Wide iPad layout should place card and share popover side by side")
        }

        // iPhone Duo Cover Screen Portrait as its simulator measures it (466×678, trailing vertical bar, compact width,
        // no Dynamic Island): the camera's housing is a 37 pt circle at the top of the status column, beside the card.
        let duoHousing = CGRect(x: 399.67, y: 29.33, width: 37, height: 37)
        let duoCoverTrailing = ShareCardPreviewLayout.compute(
            containerSize: CGSize(width: 466, height: 678), safeAreaTop: 0, safeAreaBottom: 34,
            safeAreaLeft: 0, safeAreaRight: 84, isRegularWidth: false, hasVerticalBar: true,
            occlusionRect: duoHousing, sheetTopY: 380, cardSize: CGSize(width: 440, height: 1200)
        )
        XCTAssertTrue(duoCoverTrailing.showsPreview)
        XCTAssertTrue(duoCoverTrailing.isScrollable)
        XCTAssertNil(duoCoverTrailing.islandBaseRect, "iPhone Duo cover screen has no top Dynamic Island pill")
        XCTAssertEqual(duoCoverTrailing.housingBaseRect, duoHousing, "iPhone Duo cover screen pulses the circular camera housing")
        XCTAssertEqual(duoCoverTrailing.slit.edge, .right, "The card comes out of the housing beside it, not the top edge")
        XCTAssertEqual(duoCoverTrailing.slit.depth, 466 - duoHousing.midX, accuracy: 0.5)
        XCTAssertEqual(duoCoverTrailing.slit.center, duoHousing.midY, accuracy: 0.5)
        XCTAssertLessThanOrEqual(duoCoverTrailing.neckWidth, duoHousing.height, "The ribbon is no wider than the housing")
        // Beside a sensor housing, the card uses curved diagonal suction directly between the housing and its resting
        // frame, anchored at its top-center so it never overshoots the top edge.
        let duoPose = duoCoverTrailing.slit.pose(card: duoCoverTrailing.cardFrame, in: CGSize(width: 466, height: 678))
        XCTAssertEqual(duoPose.angle, .pi / 2)
        XCTAssertEqual(duoPose.slitPoint.x, duoHousing.midX, accuracy: 0.5)
        XCTAssertEqual(duoPose.slitPoint.y, duoHousing.midY, accuracy: 0.5)
        XCTAssertEqual(duoPose.pivotAnchor, CGPoint(x: 0.5, y: 0))
        XCTAssertEqual(ShareCardGenieState.hidden.turn, 0, "In the housing the card is retracted")
        XCTAssertEqual(ShareCardGenieState.settled.turn, 1, "At rest it is settled")
        XCTAssertLessThanOrEqual(duoCoverTrailing.cardFrame.maxX, 466 - 84, "Card stays clear of Duo trailing status column")
        XCTAssertEqual(duoCoverTrailing.popoverPlacement, .compactSheet)

        // iPhone Duo Cover Screen Portrait (leading vertical bar, plus aspect-ratio guard even with a tall top inset).
        let duoCoverLeading = ShareCardPreviewLayout.compute(
            containerSize: CGSize(width: 466, height: 678), safeAreaTop: 59, safeAreaBottom: 21,
            safeAreaLeft: 84, safeAreaRight: 0, isRegularWidth: false, hasVerticalBar: false,
            occlusionRect: CGRect(x: 29.33, y: 29.33, width: 37, height: 37),
            sheetTopY: 380, cardSize: CGSize(width: 440, height: 560)
        )
        XCTAssertTrue(duoCoverLeading.showsPreview)
        XCTAssertEqual(duoCoverLeading.slit.edge, .left)
        let duoLeadingPose = duoCoverLeading.slit.pose(card: duoCoverLeading.cardFrame, in: CGSize(width: 466, height: 678))
        XCTAssertEqual(duoLeadingPose.angle, -.pi / 2)
        XCTAssertEqual(duoLeadingPose.pivotAnchor, CGPoint(x: 0.5, y: 0))

        // A housing over the card sends it straight down, from the housing's middle.
        let housingAbove = ShareCardPreviewLayout.compute(
            containerSize: CGSize(width: 466, height: 678), safeAreaTop: 40, safeAreaBottom: 21,
            isRegularWidth: false, occlusionRect: CGRect(x: 200, y: 4, width: 37, height: 37),
            sheetTopY: 380, cardSize: CGSize(width: 440, height: 560)
        )
        XCTAssertEqual(housingAbove.slit, ShareCardGenieSlit(edge: .top, depth: 22.5, center: 218.5))
        XCTAssertGreaterThanOrEqual(duoCoverLeading.cardFrame.minX, 84, "Card stays clear of Duo leading status column")
        XCTAssertNil(duoCoverLeading.islandBaseRect)

        let duoCoverNoBarHighTop = ShareCardPreviewLayout.compute(
            containerSize: CGSize(width: 466, height: 678), safeAreaTop: 59, safeAreaBottom: 21,
            isRegularWidth: false, hasVerticalBar: false, sheetTopY: 380, cardSize: CGSize(width: 440, height: 560)
        )
        XCTAssertNil(duoCoverNoBarHighTop.islandBaseRect, "Cover screen 1.45 aspect must never render a candybar Dynamic Island pill")

        // iPhone Duo Cover Screen Landscape (678×466) & Pro Max Landscape (956×440): compact vertical height
        // (`height < 500`) lets the system sheet stand alone without an occluded floating card behind it.
        let duoCoverLandscape = ShareCardPreviewLayout.compute(
            containerSize: CGSize(width: 678, height: 466), safeAreaTop: 16, safeAreaBottom: 21,
            safeAreaLeft: 0, safeAreaRight: 84, isRegularWidth: false, isRegularHeight: false,
            hasVerticalBar: true, sheetTopY: 230, cardSize: CGSize(width: 440, height: 560)
        )
        XCTAssertFalse(duoCoverLandscape.showsPreview)
        XCTAssertEqual(duoCoverLandscape.popoverPlacement, .compactSheet)
        XCTAssertNil(duoCoverLandscape.islandBaseRect)

        let proMaxLandscape = ShareCardPreviewLayout.compute(
            containerSize: CGSize(width: 956, height: 440), safeAreaTop: 0, safeAreaBottom: 21,
            safeAreaLeft: 62, safeAreaRight: 62, isRegularWidth: true, isRegularHeight: false,
            sheetTopY: nil, cardSize: CGSize(width: 440, height: 1200)
        )
        XCTAssertFalse(proMaxLandscape.showsPreview, "Pro Max landscape has compact vertical height and must not hide a card behind the wide landscape sheet")
        XCTAssertEqual(proMaxLandscape.popoverPlacement, .compactSheet)
        XCTAssertNil(proMaxLandscape.islandBaseRect)

        // iPhone Duo Unfolded Portrait / Laptop (669×951, horizontal hinge across midY): card strictly above hinge,
        // share popover strictly below hinge.
        let duoLaptopDivision = CGRect(x: 0, y: 468, width: 669, height: 16)
        let duoUnfoldedPortrait = ShareCardPreviewLayout.compute(
            containerSize: CGSize(width: 669, height: 951), safeAreaTop: 24, safeAreaBottom: 21,
            isRegularWidth: true, divisionRect: duoLaptopDivision, sheetTopY: nil, cardSize: CGSize(width: 440, height: 1200)
        )
        XCTAssertTrue(duoUnfoldedPortrait.showsPreview)
        XCTAssertTrue(duoUnfoldedPortrait.isScrollable)
        XCTAssertNil(duoUnfoldedPortrait.islandBaseRect)
        XCTAssertLessThan(duoUnfoldedPortrait.cardFrame.maxY, duoLaptopDivision.minY, "Laptop/portrait card stays strictly above horizontal hinge")
        if case .stackedBelow(let anchor) = duoUnfoldedPortrait.popoverPlacement {
            XCTAssertGreaterThan(anchor.y, duoLaptopDivision.maxY, "Laptop/portrait popover anchors strictly below horizontal hinge")
        } else {
            XCTFail("Duo unfolded portrait should stack card cleanly above the popover")
        }

        // iPhone Duo Unfolded Landscape / Half-Fold (951×669, vertical hinge + trailing/leading vertical bar).
        let duoBookDivision = CGRect(x: 468, y: 0, width: 16, height: 669)
        let duoUnfoldedTrailing = ShareCardPreviewLayout.compute(
            containerSize: CGSize(width: 951, height: 669), safeAreaTop: 16, safeAreaBottom: 21,
            safeAreaLeft: 0, safeAreaRight: 84, isRegularWidth: true, hasVerticalBar: true,
            divisionRect: duoBookDivision, sheetTopY: nil, cardSize: CGSize(width: 440, height: 1200)
        )
        XCTAssertTrue(duoUnfoldedTrailing.showsPreview)
        XCTAssertNil(duoUnfoldedTrailing.islandBaseRect)
        XCTAssertLessThan(duoUnfoldedTrailing.cardFrame.maxX, duoBookDivision.minX, "Unfolded Duo landscape card stays strictly left of vertical hinge")
        if case .sideBySide(let anchor) = duoUnfoldedTrailing.popoverPlacement {
            XCTAssertGreaterThan(anchor.x, duoBookDivision.maxX, "Unfolded Duo popover anchors strictly right of vertical hinge")
            XCTAssertGreaterThanOrEqual((951 - 84) - anchor.x, 340, "Trailing panel leaves full room for share popover clear of vertical bar")
        } else {
            XCTFail("Duo unfolded landscape should place card and popover side by side across hinge")
        }

        let duoUnfoldedLeading = ShareCardPreviewLayout.compute(
            containerSize: CGSize(width: 951, height: 669), safeAreaTop: 16, safeAreaBottom: 21,
            safeAreaLeft: 84, safeAreaRight: 0, isRegularWidth: true, hasVerticalBar: true,
            divisionRect: duoBookDivision, sheetTopY: nil, cardSize: CGSize(width: 440, height: 560)
        )
        XCTAssertTrue(duoUnfoldedLeading.showsPreview)
        XCTAssertGreaterThanOrEqual(duoUnfoldedLeading.cardFrame.minX, 84, "Unfolded Duo leading rail stays clear of card")
        XCTAssertLessThan(duoUnfoldedLeading.cardFrame.maxX, duoBookDivision.minX, "Unfolded Duo card stays left of vertical hinge")

        // Regular×regular window with too little vertical room (e.g. heavily inset stage) still supplies a valid popover anchor.
        let tinyRegular = ShareCardPreviewLayout.compute(
            containerSize: CGSize(width: 720, height: 520), safeAreaTop: 320, safeAreaBottom: 60,
            isRegularWidth: true, isRegularHeight: true, sheetTopY: nil, cardSize: CGSize(width: 440, height: 560)
        )
        XCTAssertFalse(tinyRegular.showsPreview)
        if case .fallbackPopover(let anchor) = tinyRegular.popoverPlacement {
            XCTAssertGreaterThan(anchor.x, 0)
            XCTAssertGreaterThan(anchor.y, 0)
        } else {
            XCTFail("Regular-width fallback without preview must still provide a valid popover anchor")
        }
    }

    /// The analytic genie curves satisfy motion invariants: exact endpoints, smooth 120 Hz continuity, backdrop leading
    /// emergence and trailing retraction, narrow-ribbon emergence before widening, full-width hold before suction on
    /// close, monotonic backdrop curves, interruptible mid-open close, and static geometry under Reduce Motion.
    func testGenieMotionCurvesAndReduceMotion() {
        XCTAssertEqual(ShareCardGenieMotion.open(elapsed: 0, reducedMotion: false), .hidden)
        XCTAssertEqual(ShareCardGenieMotion.open(elapsed: ShareCardGenieMotion.openDuration, reducedMotion: false), .settled)
        XCTAssertEqual(ShareCardGenieMotion.close(elapsed: 0, reducedMotion: false), .settled)
        XCTAssertEqual(ShareCardGenieMotion.close(elapsed: ShareCardGenieMotion.closeDuration, reducedMotion: false), .hidden)

        // 120 Hz sweep on open: backdrop is monotonic, leads the card out, ribbon emerges before widening, and slide
        // never overshoots wildly.
        let step: TimeInterval = 1.0 / 120.0
        var prevOpen = ShareCardGenieMotion.open(elapsed: 0, reducedMotion: false)
        var sawBackdropBeforeCard = false
        var sawRibbonDroppedWhilePinched = false
        var maxOpenSlide: CGFloat = 0
        var maxOpenPulse: CGFloat = 0
        for tick in 1...Int(ceil(ShareCardGenieMotion.openDuration / step)) {
            let t = min(ShareCardGenieMotion.openDuration, Double(tick) * step)
            let cur = ShareCardGenieMotion.open(elapsed: t, reducedMotion: false)
            XCTAssertGreaterThanOrEqual(cur.backdrop, prevOpen.backdrop - 1e-6, "Open backdrop must be non-decreasing")
            XCTAssertLessThan(abs(cur.slide - prevOpen.slide), 0.12, "120 Hz open slide step must remain smooth")
            if cur.backdrop > 0.3 && cur.slide < 0.01 { sawBackdropBeforeCard = true }
            if cur.slide > 0.5 && cur.pinch > 0.9 { sawRibbonDroppedWhilePinched = true }
            maxOpenSlide = max(maxOpenSlide, cur.slide)
            maxOpenPulse = max(maxOpenPulse, cur.islandPulse)
            prevOpen = cur
        }
        XCTAssertTrue(sawBackdropBeforeCard, "Backdrop softens before the card emerges from the Dynamic Island")
        XCTAssertTrue(sawRibbonDroppedWhilePinched, "Card emerges as a narrow ribbon before blooming to full width")
        XCTAssertLessThanOrEqual(maxOpenSlide, 1.01, "Top edge settles without large rigid whole-card bounce")
        XCTAssertGreaterThan(maxOpenPulse, 0.9, "Dynamic Island pulses outward as the card emerges")
        XCTAssertEqual(prevOpen.islandPulse, 0, accuracy: 1e-6, "Dynamic Island returns to resting width when settled")

        // 120 Hz sweep on close: backdrop is monotonic, card holds full width briefly while stretching, and backdrop
        // remains visibly blurred at the moment the card vanishes behind the island.
        var prevClose = ShareCardGenieMotion.close(elapsed: 0, reducedMotion: false)
        var sawInitialHoldWithStretch = false
        var backdropWhenHidden: CGFloat?
        var maxClosePulse: CGFloat = 0
        for tick in 1...Int(ceil(ShareCardGenieMotion.closeDuration / step)) {
            let t = min(ShareCardGenieMotion.closeDuration, Double(tick) * step)
            let cur = ShareCardGenieMotion.close(elapsed: t, reducedMotion: false)
            XCTAssertLessThanOrEqual(cur.backdrop, prevClose.backdrop + 1e-6, "Close backdrop must be non-increasing")
            if cur.pinch == 0 && cur.stretch > 0.1 { sawInitialHoldWithStretch = true }
            if backdropWhenHidden == nil && cur.slide <= 0.001 {
                backdropWhenHidden = cur.backdrop
            }
            maxClosePulse = max(maxClosePulse, cur.islandPulse)
            prevClose = cur
        }
        XCTAssertTrue(sawInitialHoldWithStretch, "Close holds full width briefly while stretching before suction")
        XCTAssertGreaterThan(backdropWhenHidden ?? 0, 0.5, "Backdrop stays blurred until after the card hides")
        XCTAssertGreaterThan(maxClosePulse, 0.9, "Dynamic Island pulses outward as the card retracts into it")
        XCTAssertEqual(prevClose.islandPulse, 0, accuracy: 1e-6, "Dynamic Island returns to resting width after close")

        // Interrupted mid-open close retracts immediately without pausing and carries islandPulse continuously
        // (zero width-jump on the first 120 Hz tick after interruption at peak pulse or late-open pulse).
        for interruptAt in [0.11, 0.25] {
            let fromOpen = ShareCardGenieMotion.open(elapsed: interruptAt, reducedMotion: false)
            let firstClose = ShareCardGenieMotion.close(elapsed: step, from: fromOpen, reducedMotion: false)
            XCTAssertLessThan(abs(firstClose.islandPulse - fromOpen.islandPulse), 0.15,
                              "Interrupted close at \(interruptAt)s must carry islandPulse continuously without snapping")
            let midClose = ShareCardGenieMotion.close(elapsed: 0.05, from: fromOpen, reducedMotion: false)
            XCTAssertLessThan(midClose.slide, fromOpen.slide)
            let endClose = ShareCardGenieMotion.close(elapsed: ShareCardGenieMotion.closeDuration, from: fromOpen, reducedMotion: false)
            XCTAssertEqual(endClose.islandPulse, 0, accuracy: 1e-6)
        }

        // Reduce Motion keeps geometry fixed and fades opacity/backdrop only.
        let reducedMid = ShareCardGenieMotion.open(elapsed: ShareCardGenieMotion.reducedDuration * 0.5, reducedMotion: true)
        XCTAssertEqual(reducedMid.slide, 1)
        XCTAssertEqual(reducedMid.pinch, 0)
        XCTAssertEqual(reducedMid.stretch, 0)
        XCTAssertEqual(reducedMid.islandPulse, 0)
        XCTAssertGreaterThan(reducedMid.opacity, 0.5)
    }

    /// Tall and extreme multi-line selections (140 through 580 paragraphs, including Astra's exact boundary counts
    /// where floating-point rounding could hit 12,001 px) strictly stay `<= maxPixelHeight` AND keep both store QR
    /// codes readable when re-decoded from the exported PNG via Core Image.
    func testExtremeMultiLineCardBoundsPixelHeight() throws {
        let detector = try XCTUnwrap(CIDetector(ofType: CIDetectorTypeQRCode, context: nil, options: [CIDetectorAccuracy: CIDetectorAccuracyHigh]))
        func decodeStoreCodes(of card: ShareCardImage) throws -> (ios: String?, android: String?) {
            let png = try XCTUnwrap(card.image.pngData())
            let decoded = try XCTUnwrap(UIImage(data: png)?.cgImage)
            XCTAssertLessThanOrEqual(CGFloat(decoded.height), ShareCardRenderer.maxPixelHeight,
                                     "Exported PNG height \(decoded.height) must never exceed maxPixelHeight")
            let sx = CGFloat(decoded.width) / card.size.width
            let sy = CGFloat(decoded.height) / card.size.height
            func read(_ rect: CGRect) throws -> String? {
                let expanded = rect.insetBy(dx: -8 / sx, dy: -8 / sy)
                let pxRect = CGRect(
                    x: max(0, floor(expanded.minX * sx)),
                    y: max(0, floor(expanded.minY * sy)),
                    width: ceil(expanded.width * sx),
                    height: ceil(expanded.height * sy)
                ).intersection(CGRect(x: 0, y: 0, width: decoded.width, height: decoded.height))
                let crop = try XCTUnwrap(decoded.cropping(to: pxRect))
                return detector.features(in: CIImage(cgImage: crop))
                    .compactMap { ($0 as? CIQRCodeFeature)?.messageString }
                    .first
            }
            return (try read(card.iosCode), try read(card.androidCode))
        }

        // Check representative counts across every scale regime (2×, 1.5×, 1.3×, 0.8×, 0.66× rounding edges, 0.5×).
        for count in [140, 180, 220, 350, 441, 476, 484, 494, 580] {
            let text = (0..<count).map { "\($0 % 10)" }.joined(separator: "\n\n")
            XCTAssertFalse(ShareCardText.exceedsLimit(text))
            let card = ShareCardRenderer.render(
                ShareCardText.plan(SelectionShare(selectedText: text)),
                title: "Multiline \(count)",
                date: Date(timeIntervalSince1970: 1_795_737_600)
            )
            let cg = try XCTUnwrap(card.image.cgImage)
            XCTAssertLessThanOrEqual(CGFloat(cg.height), ShareCardRenderer.maxPixelHeight,
                                     "Count \(count) produced height \(cg.height) > \(ShareCardRenderer.maxPixelHeight)")
            let codes = try decodeStoreCodes(of: card)
            XCTAssertEqual(codes.ios, ShareCardArt.iosStore, "iOS QR code unreadable at \(count) paragraphs (\(cg.width)x\(cg.height))")
            XCTAssertEqual(codes.android, ShareCardArt.androidStore, "Android QR code unreadable at \(count) paragraphs (\(cg.width)x\(cg.height))")
        }
    }

    /// The runtime-compiled genie Metal shader builds cleanly without a build-time Metal Toolchain, matches its 80-byte
    /// uniform ABI, and uploads a rendered card snapshot into a Metal texture.
    func testGenieMetalShaderCompilesAndUploadsTexture() throws {
        XCTAssertEqual(MemoryLayout<ShareCardGenieRenderer.Uniforms>.stride, 80)
        guard MTLCreateSystemDefaultDevice() != nil else {
            throw XCTSkip("No Metal device available")
        }
        let compiled = try XCTUnwrap(
            ShareCardGenieRenderer.shared(),
            "Runtime genie Metal shader must compile whenever a Metal device is present"
        )
        let card = ShareCardRenderer.render(
            ShareCardText.plan(SelectionShare(selectedText: "Metal runtime shader verification.")),
            title: "Shader test",
            date: Date(timeIntervalSince1970: 1_795_737_600)
        )
        let texture = try XCTUnwrap(ShareCardGenieRenderer.makeTexture(from: card.image, device: compiled.device))
        let cg = try XCTUnwrap(card.image.cgImage)
        XCTAssertEqual(texture.width, cg.width)
        XCTAssertEqual(texture.height, cg.height)
    }

    /// Dismantling the share host while both the full-screen overlay and its child system share sheet are presented
    /// must dismiss the entire presentation chain so the overlay never stays stranded above the next screen.
    func testHostTeardownDismissesOverlayAndChildSheetTogether() async throws {
        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        let window = scene.map { UIWindow(windowScene: $0) } ?? UIWindow(frame: CGRect(x: 0, y: 0, width: 820, height: 1180))
        window.frame = CGRect(x: 0, y: 0, width: 820, height: 1180)
        let root = UIViewController()
        window.rootViewController = root
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }

        let harness = try StoreHarness()
        var cleared = false
        let presenter = ShareImagePresenter(store: harness.store) {
            cleared = true
        }
        root.addChild(presenter)
        presenter.view.frame = root.view.bounds
        root.view.addSubview(presenter.view)
        presenter.didMove(toParent: root)

        let request = try XCTUnwrap(ShareImageRequest(SelectionShare(selectedText: "Teardown test."), title: "Task"))
        presenter.sync(request: request)

        // Wait briefly for the overlay and its child UIActivityViewController to attach to the presentation chain.
        let deadline = Date().addingTimeInterval(5.0)
        while Date() < deadline {
            if let overlay = root.presentedViewController, overlay.presentedViewController != nil {
                break
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        let overlay = try XCTUnwrap(root.presentedViewController, "Overlay should be presented on root")
        XCTAssertNotNil(overlay.presentedViewController, "System share sheet should be presented on overlay")

        // Simulate SwiftUI dismantling the chat host while the share sheet is still open.
        presenter.willMove(toParent: nil)
        presenter.view.removeFromSuperview()
        presenter.removeFromParent()
        presenter.teardown()

        let dismissDeadline = Date().addingTimeInterval(2.0)
        while Date() < dismissDeadline, root.presentedViewController != nil {
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertNil(root.presentedViewController, "Host teardown must dismiss both the share sheet and the full-screen overlay")
        XCTAssertFalse(cleared, "Teardown clears presenter state without firing a stale binding callback")
    }

    /// On compact widths (candybar iPhone, Duo cover screen), the share sheet must present inside a native
    /// `.pageSheet` (`UISheetPresentationController`) that slides smoothly up from and back down to the bottom edge
    /// at full sheet width rather than center-zooming as a Liquid Glass popover.
    func testCompactShareSheetSlidesFromBottomEdge() async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let original = scene.windows.first(where: \.isKeyWindow)
        let window = UIWindow(windowScene: scene)
        guard window.traitCollection.horizontalSizeClass == .compact else {
            throw XCTSkip("Requires a compact-width iPhone window")
        }
        let root = UIViewController()
        window.rootViewController = root
        window.makeKeyAndVisible()
        defer {
            root.dismiss(animated: false)
            window.isHidden = true
            window.rootViewController = nil
            original?.makeKeyAndVisible()
        }

        let harness = try StoreHarness()
        let presenter = ShareImagePresenter(store: harness.store) {}
        root.addChild(presenter)
        presenter.view.frame = root.view.bounds
        root.view.addSubview(presenter.view)
        presenter.didMove(toParent: root)

        let request = try XCTUnwrap(ShareImageRequest(SelectionShare(selectedText: "Slide transition verification."), title: "Task"))
        presenter.sync(request: request)

        let attachDeadline = Date().addingTimeInterval(5.0)
        while Date() < attachDeadline {
            if let overlay = root.presentedViewController, overlay.presentedViewController != nil {
                break
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        let overlay = try XCTUnwrap(root.presentedViewController)
        let sheetVC = try XCTUnwrap(overlay.presentedViewController)
        XCTAssertEqual(sheetVC.modalPresentationStyle, .pageSheet)
        let sheetPC = try XCTUnwrap(sheetVC.sheetPresentationController)
        XCTAssertEqual(sheetPC.detents.count, 2)

        // Sample the sheet's presented layer as it slides in from the bottom edge.
        var openMinYs: [CGFloat] = []
        var openWidths: [CGFloat] = []
        for _ in 0..<24 {
            if let pv = sheetPC.presentedView, let pres = pv.layer.presentation() ?? Optional(pv.layer) {
                let rect = pv.superview?.convert(pres.frame, to: window) ?? pres.frame
                if rect.width > 0 {
                    openMinYs.append(rect.minY)
                    openWidths.append(rect.width)
                }
            }
            try await Task.sleep(for: .milliseconds(25))
        }
        let settledPV = try XCTUnwrap(sheetPC.presentedView.map { $0.convert($0.bounds, to: window) })
        XCTAssertGreaterThanOrEqual(
            openWidths.min() ?? 0,
            window.bounds.width * 0.95,
            "Native pageSheet must enter at full sheet width without center-scale zooming (sampled widths: \(openWidths))"
        )
        XCTAssertGreaterThan(
            openMinYs.max() ?? 0,
            settledPV.minY + 100,
            "Native pageSheet must slide upward from the bottom edge on open (sampled minYs: \(openMinYs))"
        )

        // Dismiss with animation and verify it slides downward at full width back off the bottom edge.
        sheetVC.dismiss(animated: true)
        var closeMinYs: [CGFloat] = []
        var closeWidths: [CGFloat] = []
        for _ in 0..<24 {
            if let pv = sheetPC.presentedView, let pres = pv.layer.presentation() ?? Optional(pv.layer) {
                let rect = pv.superview?.convert(pres.frame, to: window) ?? pres.frame
                if rect.width > 0 {
                    closeMinYs.append(rect.minY)
                    closeWidths.append(rect.width)
                }
            }
            if root.presentedViewController == nil { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertGreaterThanOrEqual(
            closeWidths.min() ?? 0,
            window.bounds.width * 0.95,
            "Native pageSheet must exit at full sheet width without center-scale shrinking (sampled widths: \(closeWidths))"
        )
        XCTAssertGreaterThan(
            closeMinYs.max() ?? 0,
            settledPV.minY + 100,
            "Native pageSheet must slide downward toward the bottom edge on dismiss (sampled minYs: \(closeMinYs))"
        )
    }

    /// Crossing between compact (`.pageSheet`), compact-height landscape (preview hidden), and regular×regular
    /// (`.popover`) while the share overlay is open—as happens when rotating iPhone Pro Max, widening iPad Split View,
    /// or unfolding iPhone Duo—must synchronize the active sheet presentation and preview visibility so a long card
    /// is never occluded behind a stale sheet and remains scrollable whenever shown.
    func testLiveCompactToRegularSwitchKeepsLongCardScrollableAndActionsUsable() async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let original = scene.windows.first(where: \.isKeyWindow)
        let window = UIWindow(windowScene: scene)
        let isPad = UIDevice.current.userInterfaceIdiom == .pad
        if isPad {
            window.frame = CGRect(x: 0, y: 0, width: 834, height: 1210)
        }
        let root = UIViewController()
        root.traitOverrides.horizontalSizeClass = .compact
        root.traitOverrides.verticalSizeClass = .regular
        window.rootViewController = root
        window.makeKeyAndVisible()
        defer {
            root.dismiss(animated: false)
            window.isHidden = true
            window.rootViewController = nil
            original?.makeKeyAndVisible()
        }

        let harness = try StoreHarness()
        let presenter = ShareImagePresenter(store: harness.store) {}
        root.addChild(presenter)
        presenter.view.frame = root.view.bounds
        root.view.addSubview(presenter.view)
        presenter.didMove(toParent: root)

        let longText = (1...24).map { "Paragraph \($0): Verifying live presentation handoff across size classes." }.joined(separator: "\n\n")
        let request = try XCTUnwrap(ShareImageRequest(SelectionShare(selectedText: longText), title: "Task"))
        presenter.sync(request: request)

        func findScrollView(in view: UIView) -> UIScrollView? {
            if let scroll = view as? UIScrollView, scroll.accessibilityIdentifier == "shareImagePreviewScroll" {
                return scroll
            }
            for sub in view.subviews {
                if let hit = findScrollView(in: sub) { return hit }
            }
            return nil
        }

        let attachDeadline = Date().addingTimeInterval(5.0)
        while Date() < attachDeadline {
            if let overlay = root.presentedViewController,
               overlay.presentedViewController != nil,
               findScrollView(in: window) != nil
            {
                break
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        try await Task.sleep(for: .milliseconds(600))

        let overlay = try XCTUnwrap(root.presentedViewController)
        let compactSheet = try XCTUnwrap(overlay.presentedViewController)
        XCTAssertEqual(compactSheet.modalPresentationStyle, .pageSheet)
        let scrollBefore = try XCTUnwrap(findScrollView(in: window))
        let centerBefore = scrollBefore.convert(CGPoint(x: scrollBefore.bounds.midX, y: scrollBefore.bounds.midY), to: window)
        let hitBefore = window.hitTest(centerBefore, with: nil)
        XCTAssertTrue(hitBefore === scrollBefore || hitBefore?.isDescendant(of: scrollBefore) == true,
                      "Compact layout must route card touches to the preview scroll view (hit: \(String(describing: hitBefore)))")

        // Scroll to a non-zero reading offset before temporarily hiding the preview in compact-height landscape.
        let savedOffset = min(240, max(60, scrollBefore.contentSize.height - scrollBefore.bounds.height))
        scrollBefore.setContentOffset(CGPoint(x: 0, y: savedOffset), animated: false)
        try await Task.sleep(for: .milliseconds(120))
        XCTAssertEqual(scrollBefore.contentOffset.y, savedOffset, accuracy: 1)

        // Compact-height landscape (e.g. iPhone 18 Pro / Pro Max rotated to landscape: verticalSizeClass == .compact)
        // must keep `.pageSheet` and hide the preview card rather than leaving an occluded card behind the sheet.
        root.traitOverrides.horizontalSizeClass = .regular
        root.traitOverrides.verticalSizeClass = .compact
        overlay.traitOverrides.horizontalSizeClass = .regular
        overlay.traitOverrides.verticalSizeClass = .compact
        try await Task.sleep(for: .milliseconds(350))
        XCTAssertTrue(overlay.presentedViewController === compactSheet,
                      "Compact-height landscape stays on the compact .pageSheet presentation without unnecessary swap")
        XCTAssertNil(findScrollView(in: window), "Compact-height landscape hides the floating preview card cleanly")

        // Rotating straight back to compact×regular portrait must restore the exact saved reading offset.
        root.traitOverrides.horizontalSizeClass = .compact
        root.traitOverrides.verticalSizeClass = .regular
        overlay.traitOverrides.horizontalSizeClass = .compact
        overlay.traitOverrides.verticalSizeClass = .regular
        try await Task.sleep(for: .milliseconds(350))
        let restoredScroll = try XCTUnwrap(findScrollView(in: window))
        let expectedRestored = min(savedOffset, max(0, restoredScroll.contentSize.height - restoredScroll.bounds.height))
        XCTAssertEqual(
            restoredScroll.contentOffset.y,
            expectedRestored,
            accuracy: 2,
            "Returning from compact-height landscape must restore the member's long-card scroll offset"
        )

        // Switch live to regular×regular (iPad Split View expansion / iPhone Duo unfold): must swap to the native
        // popover and restore the scrollable floating card.
        root.traitOverrides.horizontalSizeClass = .regular
        overlay.traitOverrides.horizontalSizeClass = .regular
        let swapDeadline = Date().addingTimeInterval(4.0)
        while Date() < swapDeadline {
            if let next = overlay.presentedViewController, next !== compactSheet, next.modalPresentationStyle == .popover {
                break
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        try await Task.sleep(for: .milliseconds(450))

        let regularSheet = try XCTUnwrap(overlay.presentedViewController, "Switching live to regular×regular must swap the share sheet")
        XCTAssertEqual(regularSheet.modalPresentationStyle, .popover,
                       "The share sheet is a popover at its anchor beside the card, not the system's own in the middle")
        XCTAssertFalse(regularSheet is UIActivityViewController)
        let scrollAfter = try XCTUnwrap(findScrollView(in: window))
        if isPad {
            let centerAfter = scrollAfter.convert(CGPoint(x: scrollAfter.bounds.midX, y: scrollAfter.bounds.midY), to: window)
            let hitAfter = window.hitTest(centerAfter, with: nil)
            XCTAssertTrue(hitAfter === scrollAfter || hitAfter?.isDescendant(of: scrollAfter) == true,
                          "After compact->regular resize on iPad, card touches must reach the scroll view (hit: \(String(describing: hitAfter)))")
        }
        let targetOffset = min(120, max(20, scrollAfter.contentSize.height - scrollAfter.bounds.height))
        scrollAfter.setContentOffset(CGPoint(x: 0, y: targetOffset), animated: false)
        XCTAssertGreaterThan(scrollAfter.contentOffset.y, 10, "Long card must remain scrollable after switching to regular×regular")
        XCTAssertNotNil(regularSheet.presentingViewController, "Share sheet must remain active while scrolling the card")

        // Switch back to compact×regular (iPad Split View shrink / iPhone Duo fold): swaps cleanly back to `.pageSheet`.
        root.traitOverrides.horizontalSizeClass = .compact
        overlay.traitOverrides.horizontalSizeClass = .compact
        let backDeadline = Date().addingTimeInterval(4.0)
        while Date() < backDeadline {
            if let next = overlay.presentedViewController, next !== regularSheet, next.modalPresentationStyle == .pageSheet {
                break
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        try await Task.sleep(for: .milliseconds(350))
        XCTAssertEqual(overlay.presentedViewController?.modalPresentationStyle, .pageSheet)
        let scrollBack = try XCTUnwrap(findScrollView(in: window))
        let centerBack = scrollBack.convert(CGPoint(x: scrollBack.bounds.midX, y: scrollBack.bounds.midY), to: window)
        let hitBack = window.hitTest(centerBack, with: nil)
        XCTAssertTrue(hitBack === scrollBack || hitBack?.isDescendant(of: scrollBack) == true,
                      "Returning to compact×regular must restore card scrolling above .pageSheet (hit: \(String(describing: hitBack)))")
    }

    /// Resizing across compact ↔ regular while a secondary system modal (e.g. Save to Files, Mail, Print) is presented
    /// above the share sheet must keep the in-progress modal intact and defer any presentation-mode swap until the
    /// share sheet returns to its idle action list.
    func testSecondaryModalDefersPresentationModeSwitchUntilDismissed() async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let original = scene.windows.first(where: \.isKeyWindow)
        let window = UIWindow(windowScene: scene)
        let root = UIViewController()
        root.traitOverrides.horizontalSizeClass = .compact
        root.traitOverrides.verticalSizeClass = .regular
        window.rootViewController = root
        window.makeKeyAndVisible()
        defer {
            root.dismiss(animated: false)
            window.isHidden = true
            window.rootViewController = nil
            original?.makeKeyAndVisible()
        }

        let harness = try StoreHarness()
        let presenter = ShareImagePresenter(store: harness.store) {}
        root.addChild(presenter)
        presenter.view.frame = root.view.bounds
        root.view.addSubview(presenter.view)
        presenter.didMove(toParent: root)

        let request = try XCTUnwrap(ShareImageRequest(SelectionShare(selectedText: "Secondary modal preservation test."), title: "Task"))
        presenter.sync(request: request)

        let attachDeadline = Date().addingTimeInterval(5.0)
        while Date() < attachDeadline {
            if let overlay = root.presentedViewController, overlay.presentedViewController != nil {
                break
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        try await Task.sleep(for: .milliseconds(400))

        let overlay = try XCTUnwrap(root.presentedViewController)
        let compactSheet = try XCTUnwrap(overlay.presentedViewController)
        XCTAssertEqual(compactSheet.modalPresentationStyle, .pageSheet)

        // Present a child modal above the share sheet (matching Save to Files / Mail / Print presenting on top).
        let secondaryModal = UIViewController()
        secondaryModal.modalPresentationStyle = .formSheet
        compactSheet.present(secondaryModal, animated: false)
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertTrue(compactSheet.presentedViewController === secondaryModal)

        // Trigger compact -> regular×regular resize while the secondary modal is open.
        root.traitOverrides.horizontalSizeClass = .regular
        overlay.traitOverrides.horizontalSizeClass = .regular
        try await Task.sleep(for: .milliseconds(500))

        XCTAssertTrue(overlay.presentedViewController === compactSheet,
                      "An active secondary modal must keep its presenting share sheet intact across size-class changes")
        XCTAssertTrue(compactSheet.presentedViewController === secondaryModal,
                      "Resizing while Save to Files or another secondary modal is open must never cancel or dismiss it")

        // Dismiss the secondary modal (simulating Cancel back to the idle share list); the deferred mode swap must now
        // reconcile cleanly to the regular popover presentation.
        secondaryModal.dismiss(animated: false)
        let reconcileDeadline = Date().addingTimeInterval(4.0)
        while Date() < reconcileDeadline {
            if let next = overlay.presentedViewController, next !== compactSheet, next.modalPresentationStyle == .popover {
                break
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertEqual(overlay.presentedViewController?.modalPresentationStyle, .popover,
                      "Once the secondary modal returns to the idle action list, the deferred swap reconciles to popover")
    }
}
