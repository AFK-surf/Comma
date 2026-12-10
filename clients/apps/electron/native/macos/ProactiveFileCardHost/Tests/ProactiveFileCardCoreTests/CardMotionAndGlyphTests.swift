import CoreGraphics
import Testing
@testable import ProactiveFileCardCore

struct CardMotionTests {
    /// The frames the snapshots draw follow Core Animation's own curve.
    @Test func theTimingCurveRunsFromStartToEndWithoutTurningBack() {
        for curve in [CardMotion.enterCurve, CardMotion.exitCurve, CardMotion.timeoutExitCurve] {
            #expect(CardMotion.progress(at: 0, curve: curve) == 0)
            #expect(abs(CardMotion.progress(at: 1, curve: curve) - 1) < 1e-6)
            var previous = 0.0
            for step in 1...100 {
                let value = CardMotion.progress(at: Double(step) / 100, curve: curve)
                #expect(value >= previous - 1e-9)
                previous = value
            }
        }
        // An ease-out shows most of the change early: the content is there at once.
        #expect(CardMotion.progress(at: 0.25, curve: CardMotion.enterCurve) > 0.6)
    }
}

struct SpringMotionTests {
    @Test func itArrivesWithoutOvershoot() {
        var spring = SpringMotion(position: .zero)
        spring.target = CGPoint(x: 100, y: -40)
        var steps = 0
        while !spring.isSettled && steps < 600 {
            spring.step(1.0 / 120)
            #expect(spring.position.x <= 100 + 1e-9)
            #expect(spring.position.y >= -40 - 1e-9)
            steps += 1
        }
        #expect(spring.position == CGPoint(x: 100, y: -40))
        // Critically damped at a 0.32 s response: settled well within a second.
        #expect(steps < 120)
    }

    @Test func aNewTargetCarriesOnFromWhereItIsAtTheSpeedItHas() {
        var spring = SpringMotion(position: .zero)
        spring.target = CGPoint(x: 100, y: 0)
        for _ in 0..<9 { spring.step(1.0 / 120) }
        let before = spring.position.x
        spring.step(1.0 / 120)
        let position = spring.position
        let velocity = spring.velocity
        let lastStep = position.x - before
        spring.target = CGPoint(x: 160, y: 0)
        #expect(spring.position == position)
        #expect(spring.velocity == velocity)
        spring.step(1.0 / 120)
        // No jump and no stop: the next frame moves about as far as the last one.
        let nextStep = spring.position.x - position.x
        #expect(nextStep > lastStep * 0.7 && nextStep < lastStep * 1.3)
    }
}

struct MiddleTruncationTests {
    /// Every character 6pt wide.
    private func fit(_ name: String, _ width: CGFloat) -> String {
        MiddleTruncation.fit(name, width: width) { CGFloat($0.count) * 6 }
    }

    @Test func aNameThatFitsIsLeftWhole() {
        #expect(fit("Q4 Review.pdf", 200) == "Q4 Review.pdf")
    }

    @Test func aLongNameIsCutBetweenWordsAndKeepsItsType() {
        let name = "Screenshot 2026-12-10 at 14.32.png"
        let shown = fit(name, 22 * 6)
        #expect(shown.count <= 22)
        #expect(shown.hasSuffix(".png"))
        #expect(shown.hasPrefix("Screenshot"))
        // No lone letter beside the "…" (as "…t 14.32.png" was).
        let tail = shown.split(separator: "…").last.map(String.init) ?? ""
        #expect(!tail.hasPrefix("t ") && !tail.hasPrefix(" "))
        #expect(name.hasSuffix(tail))
    }

    @Test func aNameWithNoBreaksIsCutBetweenLetters() {
        let shown = fit("abcdefghijklmnopqrstuvwxyz.pdf", 15 * 6)
        #expect(shown.count <= 15)
        #expect(shown.contains("…"))
        #expect(shown.hasPrefix("a") && shown.hasSuffix("z.pdf"))
    }

    /// Too narrow for any word: cut between letters, still with no lone
    /// letter by the "…" (as "S…t 14.32.png" was).
    @Test func aCutBetweenLettersLeavesNoLoneLetter() {
        let shown = fit("Screenshot 2026-12-10 at 14.32.png", 13 * 6)
        #expect(shown.count <= 13)
        let parts = shown.split(separator: "…").map(String.init)
        #expect(parts.count == 2)
        #expect((parts.first ?? "").count > 1)
        #expect(!(parts.last ?? "").hasPrefix("t "))
        #expect("Screenshot 2026-12-10 at 14.32.png".hasSuffix(parts.last ?? "-"))
    }
}

struct FileGlyphTests {
    @Test func aTypeDrawsWhatItHolds() {
        #expect(FileGlyph(fileExtension: "M4A") == .audio)
        #expect(FileGlyph(fileExtension: "pdf") == .document)
        #expect(FileGlyph(fileExtension: ".md") == .document)
        #expect(FileGlyph(fileExtension: "markdown") == .document)
        #expect(FileGlyph(fileExtension: "XLSX") == .table)
        #expect(FileGlyph(fileExtension: "key") == .slides)
        #expect(FileGlyph(fileExtension: "zip") == .archive)
        #expect(FileGlyph(fileExtension: "mov") == .video)
        #expect(FileGlyph(fileExtension: "heic") == .image)
        #expect(FileGlyph(fileExtension: "fig") == .design)
        #expect(FileGlyph(fileExtension: "swift") == .code)
        #expect(FileGlyph(fileExtension: "woff2") == .font)
    }

    @Test func anUnknownTypeKeepsThePaperBlank() {
        #expect(FileGlyph(fileExtension: "dmg") == .blank)
        #expect(FileGlyph(fileExtension: "") == .blank)
    }

    /// Four letters at most: a long type is written by its short name, or not
    /// at all, never cut off ("MARKDO").
    @Test func theLabelIsTheTypeInFourCapitalsAtMost() {
        #expect(FileGlyph.label(forExtension: ".pdf") == "PDF")
        #expect(FileGlyph.label(forExtension: "xlsx") == "XLSX")
        #expect(FileGlyph.label(forExtension: "markdown") == "MD")
        #expect(FileGlyph.label(forExtension: "jpeg") == "JPG")
        #expect(FileGlyph.label(forExtension: "numbers") == "")
        #expect(FileGlyph.label(forExtension: "swift") == "")
        #expect(FileGlyph.label(forExtension: "") == "")
    }
}
