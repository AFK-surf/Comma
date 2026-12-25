import SwiftUI
import UIKit
import XCTest
@testable import Comma

/// The composer's field with no text to see shows its prompt, one line high, with the keyboard up and after it goes.
@MainActor
final class ComposerEmptyFieldTests: XCTestCase {
    func testComposerUsesSystemAutocorrection() async throws {
        let composer = try await hostComposer()
        await composer.focus(true)
        XCTAssertEqual(composer.field.autocorrectionType, .default)
    }

    /// A zero-width space laid out in a larger font: the text view hid the prompt for it, and the line grew 5pt.
    func testZeroWidthTextLeavesThePromptOneLineHigh() async throws {
        let composer = try await hostComposer()
        let collapsed = composer.height
        await composer.focus(true)
        let expanded = composer.height

        composer.field.typingAttributes[.font] = UIFont.preferredFont(forTextStyle: .title2)
        composer.field.insertText("\u{200B}")
        await composer.settle()
        XCTAssertEqual(composer.field.text, "")
        XCTAssertEqual(composer.pane.draftText, "")
        XCTAssertTrue(composer.promptShown)
        XCTAssertEqual(composer.height, expanded)

        await composer.focus(false)
        XCTAssertTrue(composer.promptShown)
        XCTAssertEqual(composer.height, collapsed)

        // A space is text the member typed, and stays.
        await composer.focus(true)
        composer.field.insertText(" ")
        await composer.settle()
        XCTAssertEqual(composer.field.text, " ")
        XCTAssertEqual(composer.pane.draftText, " ")
    }

    /// A draft of only a zero-width space from outside the field, as a restored draft, with the keyboard down.
    func testZeroWidthDraftFromOutsideLeavesThePrompt() async throws {
        let composer = try await hostComposer()
        let collapsed = composer.height

        composer.pane.draftText = "\u{200B}"
        await composer.settle()
        XCTAssertEqual(composer.field.text, "")
        XCTAssertEqual(composer.pane.draftText, "")
        XCTAssertTrue(composer.promptShown)
        XCTAssertEqual(composer.height, collapsed)
    }

    /// SwiftUI measured the empty field while its typing font was larger, and kept that height after the font came
    /// back as the keyboard went.
    func testEmptyFieldMeasuredInALargerFontGetsItsHeightBack() async throws {
        let composer = try await hostComposer()
        let collapsed = composer.height
        await composer.focus(true)

        composer.field.typingAttributes[.font] = UIFont.preferredFont(forTextStyle: .title2)
        composer.field.layoutIfNeeded()
        // UIKit's report of an edit, so SwiftUI measures the field again, in that font.
        composer.field.delegate?.textViewDidChange?(composer.field)
        await composer.settle()
        await composer.focus(false)

        XCTAssertTrue(composer.promptShown)
        XCTAssertEqual(composer.height, collapsed)
    }

    private func hostComposer() async throws -> HostedComposer {
        let harness = try StoreHarness()
        await harness.start()
        let composer = try HostedComposer(harness: harness, pane: XCTUnwrap(harness.store.router.pane))
        addTeardownBlock { @MainActor in composer.close() }
        await composer.settle()
        return composer
    }
}

/// The composer alone in a window, at the foot of the screen as in a conversation.
@MainActor
private final class HostedComposer {
    let pane: ConversationPane
    private let harness: StoreHarness
    private let flight = OutgoingFlightController()
    private let window: UIWindow

    init(harness: StoreHarness, pane: ConversationPane) throws {
        self.harness = harness
        self.pane = pane
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(rootView: Host(store: harness.store, pane: pane,
                                                                       flight: flight))
        window.makeKeyAndVisible()
    }

    /// The field's text view: the one editable text view in the window.
    var field: UITextView {
        func editable(in view: UIView) -> UITextView? {
            if let textView = view as? UITextView, textView.isEditable { return textView }
            return view.subviews.lazy.compactMap(editable).first
        }
        guard let field = editable(in: window) else { fatalError("The composer has no field") }
        return field
    }

    /// The height of the composer's glass card.
    var height: CGFloat { flight.composerFrame.height }

    /// Whether the field shows its prompt: the text view's prompt label is not hidden.
    var promptShown: Bool { field.subviews.contains { ($0 as? UILabel)?.isHidden == false } }

    func focus(_ focused: Bool) async {
        if focused { field.becomeFirstResponder() } else { field.resignFirstResponder() }
        await settle()
    }

    /// Lets SwiftUI and UIKit finish the change and its animation.
    func settle() async {
        for _ in 0..<10 {
            try? await Task.sleep(for: .milliseconds(80))
            window.layoutIfNeeded()
        }
    }

    func close() { window.isHidden = true }

    private struct Host: View {
        let store: CommaStore
        let pane: ConversationPane
        let flight: OutgoingFlightController
        @State private var button = AttachmentModel()
        @FocusState private var focused: Bool

        var body: some View {
            VStack(spacing: 0) {
                Spacer()
                ConversationComposer(store: store, pane: pane, focus: $focused, flight: flight, preparing: false,
                                     button: button)
            }
            .coordinateSpace(.chat)
        }
    }
}
