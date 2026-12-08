import AppKit
import SwiftUI
import XCTest
@testable import DBDeepApp

final class SQLSyntaxHighlightingTests: XCTestCase {
    func testOrdinaryEditOnlyAnalyzesOneLineInLargeDocument() throws {
        let text = String(repeating: "SELECT 1;\n", count: 99_999) + "SELECT 'last';"
        let previous = try document(text)
        let location = previous.index.starts[49_000] + 7
        let edited = (text as NSString).replacingCharacters(in: NSRange(location: location, length: 1), with: "42")
        let index = SQLLineIndex(edited)
        let change = SQLSyntaxHighlighter.Edit(range: NSRange(location: location, length: 2), changeInLength: 1)
        var scanned = 0
        let patch = try XCTUnwrap(SQLSyntaxHighlighter.patch(in: edited, index: index, previous: previous, edit: change) {
            scanned += 1
            return false
        })
        XCTAssertEqual(scanned, 2)
        XCTAssertEqual(patch.replacedLines, 49_000..<49_001)
        XCTAssertEqual(patch.affectedRange, NSRange(location: index.starts[49_000], length: 11))
        XCTAssertEqual(patch.lines.map { $0.tokens.map(\.style) }, [[.keyword, .number]])
    }

    func testMultilineEditsStopAtTheFirstUnchangedSyntaxState() throws {
        let text = "SELECT 1;\nSELECT 2;\n*/ SELECT 3;\nSELECT 'it''s\n-- still a string'; -- comment\nSELECT 4;"
        let original = try document(text)
        let edited = "/* " + text
        let index = SQLLineIndex(edited)
        let change = SQLSyntaxHighlighter.Edit(range: NSRange(location: 0, length: 3), changeInLength: 3)
        let patch = try XCTUnwrap(SQLSyntaxHighlighter.patch(in: edited, index: index, previous: original, edit: change) { false })
        XCTAssertEqual(patch.replacedLines, 0..<3)
        XCTAssertEqual(patch.lines.map { $0.tokens.map(\.style) }, [[.comment], [.comment], [.comment, .keyword, .number]])
        XCTAssertEqual(original.lines[3].tokens.map(\.style), [.keyword, .string])
        XCTAssertEqual(original.lines[4].tokens.map(\.style), [.string, .comment])
        XCTAssertNil(SQLSyntaxHighlighter.patch(in: edited, index: index, previous: original, edit: change) { true })
    }

    func testBatchedLineEndingChangesAndDeletionMatchAFullRebuild() throws {
        let text = "SELECT '한글 🌷';\rSELECT 2;\n\nSELECT 3;\nSELECT 4;"
        let original = try document(text)
        let afterCR = original.index.starts[1]
        let withCRLF = (text as NSString).replacingCharacters(in: NSRange(location: afterCR, length: 0), with: "\n")
        let firstChange = SQLSyntaxHighlighter.Edit(range: NSRange(location: afterCR, length: 1), changeInLength: 1)
        let deleted = (withCRLF as NSString).range(of: "\nSELECT 3;")
        let edited = (withCRLF as NSString).replacingCharacters(in: deleted, with: "")
        let secondChange = SQLSyntaxHighlighter.Edit(range: NSRange(location: deleted.location, length: 0), changeInLength: -deleted.length)
        let rebuilt = try document(edited)
        let patch = try XCTUnwrap(SQLSyntaxHighlighter.patch(
            in: edited, index: rebuilt.index, previous: original, edit: firstChange.appending(secondChange)
        ) { false })
        var updated = original.lines
        updated.replaceSubrange(patch.replacedLines, with: patch.lines)
        XCTAssertEqual(updated, rebuilt.lines)
    }

    @MainActor
    func testTypingKeepsOtherLinesColoredWhileTheEditedLineUpdates() async throws {
        let editor = SQLTextEditor(text: .constant("SELECT 1;\nSELECT 2;\nSELECT 3;"), selection: .constant(""))
        let coordinator = editor.makeCoordinator()
        let scroll = editor.makeScrollView(coordinator: coordinator)
        defer { coordinator.stopObserving() }
        scroll.frame = NSRect(x: 0, y: 0, width: 640, height: 280)
        scroll.layoutSubtreeIfNeeded()
        let view = try XCTUnwrap(scroll.documentView as? NSTextView)
        let layout = try XCTUnwrap(view.layoutManager)
        let foreground = NSAttributedString.Key.foregroundColor
        func color(at offset: Int) -> NSColor? {
            layout.temporaryAttribute(foreground, atCharacterIndex: offset, effectiveRange: nil) as? NSColor
        }
        try await waitForColor { color(at: 20) != nil }
        let firstColor = try XCTUnwrap(color(at: 0))
        let thirdColor = try XCTUnwrap(color(at: 20))
        view.insertText("-- ", replacementRange: NSRange(location: 10, length: 0))
        view.insertText("word ", replacementRange: NSRange(location: 13, length: 0))
        XCTAssertEqual(color(at: 0), firstColor)
        XCTAssertEqual(color(at: 28), thirdColor)
        try await waitForColor { color(at: 10) != nil && color(at: 18) != thirdColor }
        XCTAssertEqual(color(at: 10), color(at: 18))
        XCTAssertEqual(color(at: 28), thirdColor)
        view.insertText("", replacementRange: NSRange(location: 10, length: 8))
        try await waitForColor { color(at: 10) == firstColor }
        XCTAssertEqual(color(at: 20), thirdColor)
    }

    private func document(_ text: String) throws -> SQLSyntaxHighlighter.Document {
        let index = SQLLineIndex(text)
        let patch = try XCTUnwrap(SQLSyntaxHighlighter.patch(in: text, index: index, previous: nil, edit: nil) { false })
        return SQLSyntaxHighlighter.Document(index: index, lines: patch.lines)
    }

    @MainActor
    private func waitForColor(_ condition: () -> Bool) async throws {
        for _ in 0..<100 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(condition(), "Timed out waiting for syntax colors")
    }
}
