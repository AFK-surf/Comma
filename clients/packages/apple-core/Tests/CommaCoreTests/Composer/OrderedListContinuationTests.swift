import XCTest
@testable import CommaCore

final class OrderedListContinuationTests: XCTestCase {
    private func index(_ offset: Int, in text: String) -> String.Index {
        text.index(text.startIndex, offsetBy: offset)
    }

    private func caretOffset(of edit: ComposerEdit) -> Int {
        edit.text.distance(from: edit.text.startIndex, to: edit.caret)
    }

    func testContinuesNumberedItemsAndPreservesIndentation() throws {
        let basic = try XCTUnwrap(OrderedListContinuation.applyNewline(
            in: "1. first",
            replacing: index(8, in: "1. first")..<index(8, in: "1. first")
        ))
        XCTAssertEqual(basic.text, "1. first\n2. ")
        XCTAssertEqual(caretOffset(of: basic), 12)

        let indented = try XCTUnwrap(OrderedListContinuation.applyNewline(
            in: "  9. item",
            replacing: index(9, in: "  9. item")..<index(9, in: "  9. item")
        ))
        XCTAssertEqual(indented.text, "  9. item\n  10. ")
        XCTAssertEqual(caretOffset(of: indented), 16)

        let maxDigits = try XCTUnwrap(OrderedListContinuation.applyNewline(
            in: "999999999. max",
            replacing: index(14, in: "999999999. max")..<index(14, in: "999999999. max")
        ))
        XCTAssertEqual(maxDigits.text, "999999999. max\n1000000000. ")
    }

    func testSplitsMidLineAndReplacesSelection() throws {
        let mid = try XCTUnwrap(OrderedListContinuation.applyNewline(
            in: "1. foobar",
            replacing: index(6, in: "1. foobar")..<index(6, in: "1. foobar")
        ))
        XCTAssertEqual(mid.text, "1. foo\n2. bar")
        XCTAssertEqual(caretOffset(of: mid), 10)

        let startContent = try XCTUnwrap(OrderedListContinuation.applyNewline(
            in: "1. foo",
            replacing: index(3, in: "1. foo")..<index(3, in: "1. foo")
        ))
        XCTAssertEqual(startContent.text, "1. \n2. foo")
        XCTAssertEqual(caretOffset(of: startContent), 7)

        let selection = try XCTUnwrap(OrderedListContinuation.applyNewline(
            in: "1. foo",
            replacing: index(3, in: "1. foo")..<index(6, in: "1. foo")
        ))
        XCTAssertEqual(selection.text, "1. \n2. ")
        XCTAssertEqual(caretOffset(of: selection), 7)
    }

    func testExitsEmptyItem() throws {
        let second = try XCTUnwrap(OrderedListContinuation.applyNewline(
            in: "1. a\n2. ",
            replacing: index(8, in: "1. a\n2. ")..<index(8, in: "1. a\n2. ")
        ))
        XCTAssertEqual(second.text, "1. a\n")
        XCTAssertEqual(caretOffset(of: second), 5)

        let first = try XCTUnwrap(OrderedListContinuation.applyNewline(
            in: "1. ",
            replacing: index(3, in: "1. ")..<index(3, in: "1. ")
        ))
        XCTAssertEqual(first.text, "")
        XCTAssertEqual(caretOffset(of: first), 0)

        let middle = try XCTUnwrap(OrderedListContinuation.applyNewline(
            in: "1. a\n2. \nmore",
            replacing: index(8, in: "1. a\n2. \nmore")..<index(8, in: "1. a\n2. \nmore")
        ))
        XCTAssertEqual(middle.text, "1. a\n\nmore")
        XCTAssertEqual(caretOffset(of: middle), 5)
    }

    func testIgnoresNonListLinesAndInvalidCarets() {
        for text in ["plain", "1.0", "v1.2", "1.foo", "1234567890. too long"] {
            XCTAssertNil(OrderedListContinuation.applyNewline(in: text, replacing: text.endIndex..<text.endIndex))
        }
        let sample = "1. foo"
        XCTAssertNil(OrderedListContinuation.applyNewline(in: sample, replacing: index(1, in: sample)..<index(1, in: sample)))
        XCTAssertNil(OrderedListContinuation.applyNewline(in: sample, replacing: index(2, in: sample)..<index(2, in: sample)))
    }

    func testContinueAfterSingleNewline() throws {
        let continued = try XCTUnwrap(OrderedListContinuation.continueAfterSingleNewline(from: "1. first", to: "1. first\n"))
        XCTAssertEqual(continued.text, "1. first\n2. ")
        XCTAssertEqual(caretOffset(of: continued), 12)

        let exited = try XCTUnwrap(OrderedListContinuation.continueAfterSingleNewline(from: "1. a\n2. ", to: "1. a\n2. \n"))
        XCTAssertEqual(exited.text, "1. a\n")
        XCTAssertEqual(caretOffset(of: exited), 5)

        XCTAssertNil(OrderedListContinuation.continueAfterSingleNewline(from: "1. first", to: "1. first\n2. "))
        XCTAssertNil(OrderedListContinuation.continueAfterSingleNewline(from: "1. first", to: "1. first\n\n"))
        XCTAssertNil(OrderedListContinuation.continueAfterSingleNewline(from: "1. first\n", to: "1. first"))

        // Non-final line end with exact caret resolves ambiguity with existing '\n'.
        let multiOld = "1. first\n2. second"
        let multiNew = "1. first\n\n2. second"
        let nonFinal = try XCTUnwrap(OrderedListContinuation.continueAfterSingleNewline(
            from: multiOld,
            to: multiNew,
            caretAfter: index(9, in: multiNew)
        ))
        XCTAssertEqual(nonFinal.text, "1. first\n2. \n2. second")
        XCTAssertEqual(caretOffset(of: nonFinal), 12)

        // Blank line after an item must not falsely continue.
        let blankNew = "1. a\n\n"
        XCTAssertNil(OrderedListContinuation.continueAfterSingleNewline(
            from: "1. a\n",
            to: blankNew,
            caretAfter: index(6, in: blankNew)
        ))

        // Backspace deleting a character after an existing newline must not trigger continuation.
        let afterBackspace = "1. a\n"
        XCTAssertNil(OrderedListContinuation.continueAfterSingleNewline(
            from: "1. a\nb",
            to: afterBackspace,
            caretAfter: index(5, in: afterBackspace)
        ))
    }
}
