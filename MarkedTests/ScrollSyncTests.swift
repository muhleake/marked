import AppKit
import WebKit
import XCTest
@testable import Marked

/// Scroll matching between the panes: whatever you're looking at in one pane should
/// be on screen in the other, all the way to both ends.
@MainActor
final class ScrollSyncTests: XCTestCase {
    private var tempDir: URL!
    private var opened: [NSDocument] = []

    override func setUp() async throws {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("MarkedScrollTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        for doc in opened { doc.close() }
        opened.removeAll()
        try? FileManager.default.removeItem(at: tempDir)
    }

    // MARK: - Helpers

    /// Front matter, headings, long wrapped paragraphs, lists, a table, code, a footnote
    /// defined mid-file (it renders at the end) and trailing blank lines.
    private static let mixed: String = {
        var parts = ["---\ntitle: Mixed\n---", "# Mixed", "A note.[^1]", "[^1]: Defined near the top, shown at the end."]
        for i in 1...30 {
            parts.append("## Section \(i)")
            parts.append(String(repeating: "Long paragraph \(i) that wraps differently in each pane. ", count: 12))
            parts.append((1...5).map { "- item \($0)\n  - nested \($0)" }.joined(separator: "\n"))
            if i % 3 == 0 { parts.append("| a | b |\n|---|---|\n" + (1...8).map { "| \($0) | x |" }.joined(separator: "\n")) }
            if i % 4 == 0 { parts.append("```\n" + (1...12).map { "code \($0)" }.joined(separator: "\n") + "\n```") }
        }
        return parts.joined(separator: "\n\n") + "\n\n\n"
    }()

    private func open(_ name: String, _ text: String) async throws -> (SplitViewController, MarkdownDocument) {
        let url = tempDir.appendingPathComponent(name)
        try Data(text.utf8).write(to: url)
        let (doc, _) = try await NSDocumentController.shared.openDocument(withContentsOf: url, display: true)
        opened.append(doc)
        let controller = try XCTUnwrap(doc.windowControllers.first as? DocumentWindowController)
        controller.window?.setContentSize(NSSize(width: 1000, height: 600))
        controller.layout = .split
        let split = controller.splitController
        try await wait("render") { (try await self.number(split, "return document.querySelectorAll('#content > *').length")) > 0 }
        // Lay the whole file out so positions are exact, and let the first render settle.
        split.editorController.textView.layoutManager?.ensureLayout(for: split.editorController.textView.textContainer!)
        try await Task.sleep(nanoseconds: 400_000_000)
        return (split, try XCTUnwrap(doc as? MarkdownDocument))
    }

    private func wait(_ what: String, timeout: TimeInterval = 4, file: StaticString = #filePath, line: UInt = #line,
                      until condition: () async throws -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if try await condition() { return }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTFail("Timed out waiting for \(what)", file: file, line: line)
    }

    private func number(_ split: SplitViewController, _ script: String) async throws -> Double {
        (try await split.previewController.evaluate(script) as? NSNumber)?.doubleValue ?? .nan
    }

    private func previewY(_ split: SplitViewController) async throws -> Double {
        try await number(split, "return window.scrollY")
    }

    private func previewMax(_ split: SplitViewController) async throws -> Double {
        try await number(split, "return document.documentElement.scrollHeight - document.documentElement.clientHeight")
    }

    private func editorMax(_ split: SplitViewController) -> CGFloat {
        split.editorController.textView.frame.height - split.editorController.scrollView.contentView.bounds.height
    }

    private func editorY(_ split: SplitViewController) -> CGFloat { split.editorController.scrollView.contentView.bounds.minY }

    private func scrollEditor(_ split: SplitViewController, to y: CGFloat) {
        let scrollView = split.editorController.scrollView!
        scrollView.contentView.scroll(to: NSPoint(x: 0, y: y))
        scrollView.reflectScrolledClipView(scrollView.contentView)
    }

    /// 1-based source lines on screen in the editor.
    private func editorLines(_ split: SplitViewController) -> ClosedRange<Double> {
        let editor = split.editorController, text = editor.textView!
        let visible = editor.scrollView.contentView.bounds.offsetBy(dx: 0, dy: -text.textContainerOrigin.y)
        let glyphs = text.layoutManager!.glyphRange(forBoundingRect: visible, in: text.textContainer!)
        let chars = text.layoutManager!.characterRange(forGlyphRange: glyphs, actualGlyphRange: nil)
        return Double(editor.lineIndex(ofCharacterAt: chars.location) + 1)...Double(editor.lineIndex(ofCharacterAt: max(chars.location, NSMaxRange(chars) - 1)) + 1)
    }

    /// Source lines of the blocks on screen in the preview, footnotes aside.
    private func previewLines(_ split: SplitViewController) async throws -> ClosedRange<Double> {
        let value = try await split.previewController.evaluate("""
            const lines = [];
            for (const el of document.querySelectorAll('#content > [data-sourcepos], #content li[data-sourcepos], #content tr[data-sourcepos]')) {
              if (el.closest('.footnotes')) continue;
              const r = el.getBoundingClientRect();
              if (r.bottom <= 0 || r.top >= window.innerHeight) continue;
              const [a, b] = el.getAttribute('data-sourcepos').split('-').map(p => parseInt(p, 10));
              lines.push(a, b);
            }
            return [Math.min(...lines), Math.max(...lines)];
            """) as? [NSNumber]
        let pair = try XCTUnwrap(value)
        return pair[0].doubleValue...max(pair[0].doubleValue, pair[1].doubleValue)
    }

    /// Both panes at the same place: the lines they show overlap by at least half the
    /// smaller range. Waits briefly, because WebKit delays scroll events in windows
    /// that are behind others, as test windows usually are.
    private func assertSameText(_ split: SplitViewController, _ note: String, file: StaticString = #filePath, line: UInt = #line) async throws {
        let deadline = Date().addingTimeInterval(1)
        var editor = editorLines(split), preview = try await previewLines(split)
        while true {
            let shared = min(editor.upperBound, preview.upperBound) - max(editor.lowerBound, preview.lowerBound)
            let smaller = min(editor.upperBound - editor.lowerBound, preview.upperBound - preview.lowerBound)
            if shared >= smaller * 0.5 { return }
            guard Date() < deadline else { break }
            try await Task.sleep(nanoseconds: 30_000_000)
            editor = editorLines(split)
            preview = try await previewLines(split)
        }
        XCTFail("\(note): editor shows \(editor), preview shows \(preview)", file: file, line: line)
    }

    // MARK: - Editor → preview

    func testSameTextShowsWhileScrollingTheEditor() async throws {
        let (split, _) = try await open("editor.md", Self.mixed)
        let bottom = editorMax(split)
        var last = -1.0
        for step in 0...20 {
            scrollEditor(split, to: bottom * CGFloat(step) / 20)
            try await Task.sleep(nanoseconds: 120_000_000)
            try await assertSameText(split, "editor at \(step * 5)%")
            let y = try await previewY(split)
            XCTAssertGreaterThan(y, last, "the preview never stalls or goes back")
            last = y
        }
        let end = try await previewMax(split)
        XCTAssertEqual(last, end, accuracy: 1.5, "both reach the bottom together")
    }

    /// The last stretch used to jump: near the bottom the preview was still a screen away.
    func testNoJumpAtTheEndOfTheEditor() async throws {
        let (split, _) = try await open("jump.md", Self.mixed)
        let bottom = editorMax(split)
        scrollEditor(split, to: bottom - 12)
        try await Task.sleep(nanoseconds: 200_000_000)
        let before = try await previewY(split)
        scrollEditor(split, to: bottom)
        try await Task.sleep(nanoseconds: 200_000_000)
        let after = try await previewY(split)
        XCTAssertLessThan(after - before, 120, "a 12-point scroll moved the preview \(after - before)")
    }

    // MARK: - Preview → editor

    func testSameTextShowsWhileScrollingThePreview() async throws {
        let (split, _) = try await open("preview.md", Self.mixed)
        let bottom = try await previewMax(split)
        var last: CGFloat = -1
        for step in 0...20 {
            _ = try await split.previewController.evaluate("window.scrollTo(0, \(bottom * Double(step) / 20)); return 1")
            try await Task.sleep(nanoseconds: 60_000_000)
            try await assertSameText(split, "preview at \(step * 5)%")
            let previous = last
            try await wait("the editor to move on") { self.editorY(split) > previous }
            XCTAssertGreaterThan(editorY(split), last, "the editor never stalls or goes back")
            last = editorY(split)
        }
        try await wait("the end") { self.editorY(split) >= self.editorMax(split) - 1.5 }
        XCTAssertEqual(editorY(split), editorMax(split), accuracy: 1.5, "both reach the bottom together")
    }

    // MARK: - Taking turns

    /// Scrolling one pane right after the other used to be ignored for a moment.
    func testPanesCanTakeTurnsQuickly() async throws {
        let (split, _) = try await open("turns.md", Self.mixed)
        let bottom = editorMax(split)
        scrollEditor(split, to: bottom / 2)
        try await Task.sleep(nanoseconds: 100_000_000)
        _ = try await split.previewController.evaluate("window.scrollTo(0, 0); return 1")
        try await wait("the editor to follow at once") { self.editorY(split) < 2 }
        scrollEditor(split, to: bottom)
        let end = try await previewMax(split)
        try await wait("the preview to follow at once") { try await self.previewY(split) >= end - 1.5 }
    }

    // MARK: - Editing

    func testTypingAtTheEndKeepsThePreviewAtTheEnd() async throws {
        let (split, _) = try await open("append.md", Self.mixed)
        let textView = split.editorController.textView!
        textView.setSelectedRange(NSRange(location: textView.string.utf16.count, length: 0))
        textView.scrollRangeToVisible(textView.selectedRange())
        textView.insertText("\n" + (1...12).map { "### Added \($0)\n" }.joined(separator: "\n"), replacementRange: textView.selectedRange())
        textView.scrollRangeToVisible(textView.selectedRange())
        try await wait("render") { try await self.number(split, "return document.querySelectorAll('#content h3').length") == 12 }
        try await Task.sleep(nanoseconds: 200_000_000)
        let y = try await previewY(split), end = try await previewMax(split)
        XCTAssertEqual(y, end, accuracy: 1.5)
    }

    /// The whole file fits in the editor, but the preview is longer than its pane.
    func testPreviewFollowsTheCaretWhenTheEditorCannotScroll() async throws {
        let (split, _) = try await open("short.md", (1...12).map { "# Heading \($0)" }.joined(separator: "\n\n"))
        XCTAssertLessThanOrEqual(editorMax(split), 0)
        let end = try await previewMax(split)
        XCTAssertGreaterThan(end, 100)
        let textView = split.editorController.textView!
        textView.setSelectedRange(NSRange(location: textView.string.utf16.count, length: 0))
        try await wait("the end to show") { try await self.previewY(split) >= end - 1.5 }
        textView.insertText("\n\n# More", replacementRange: textView.selectedRange())
        try await wait("the added heading to show") {
            try await self.number(split, "const h = [...document.querySelectorAll('#content h1')].pop(); return h.textContent === 'More' && h.getBoundingClientRect().bottom <= window.innerHeight ? 1 : 0") == 1
        }
        textView.setSelectedRange(NSRange(location: 0, length: 0))
        try await wait("the top to show") { try await self.previewY(split) < 2 }
    }

    // MARK: - Resizing

    func testPanesStayMatchedWhenTheWindowIsResized() async throws {
        let (split, _) = try await open("resize.md", Self.mixed)
        scrollEditor(split, to: editorMax(split) * 0.6)
        try await Task.sleep(nanoseconds: 200_000_000)
        split.view.window?.setContentSize(NSSize(width: 700, height: 560))
        try await Task.sleep(nanoseconds: 500_000_000)
        try await assertSameText(split, "after resizing")
    }

    func testPanesStayMatchedWhenZooming() async throws {
        let (split, _) = try await open("zoom.md", Self.mixed)
        defer { Preferences.previewZoom = 1 }
        scrollEditor(split, to: editorMax(split) * 0.6)
        try await assertSameText(split, "before zooming")
        Preferences.previewZoom = 1.5
        try await Task.sleep(nanoseconds: 400_000_000)
        try await assertSameText(split, "after zooming the preview")
    }

    /// After reading in Preview Only, switching back to Split moves the editor to match.
    func testEditorCatchesUpAfterPreviewOnly() async throws {
        let (split, document) = try await open("layout.md", Self.mixed)
        let controller = try XCTUnwrap(document.windowControllers.first as? DocumentWindowController)
        controller.layout = .previewOnly
        try await Task.sleep(nanoseconds: 200_000_000)
        let bottom = try await previewMax(split)
        _ = try await split.previewController.evaluate("window.scrollTo(0, \(bottom * 0.7)); return 1")
        try await Task.sleep(nanoseconds: 200_000_000)
        let before = try await previewLines(split)
        controller.layout = .split
        try await Task.sleep(nanoseconds: 400_000_000)
        try await assertSameText(split, "back in Split")
        let after = try await previewLines(split)
        XCTAssertLessThan(abs(after.lowerBound - before.lowerBound), 25, "the preview stays where it was being read")
    }

    // MARK: - Positions

    /// Without laying the file out first: the first scroll makes the editor taller.
    func testEditorPositionRoundTripsBeforeLayoutFinishes() async throws {
        let url = tempDir.appendingPathComponent("trip.md")
        try Data((1...400).map { "## Heading \($0)\n\nParagraph \($0)." }.joined(separator: "\n\n").utf8).write(to: url)
        let (doc, _) = try await NSDocumentController.shared.openDocument(withContentsOf: url, display: true)
        opened.append(doc)
        let controller = try XCTUnwrap(doc.windowControllers.first as? DocumentWindowController)
        let editor = controller.splitController.editorController
        for line in [601.0, 900.5, 12.25, 1, 1600] {
            editor.scroll(toPosition: line)
            XCTAssertEqual(try XCTUnwrap(editor.scrollPosition()), line, accuracy: 0.1)
        }
    }

    /// Reloading a file from disk moves the caret, but nobody asked to go there.
    func testReloadDoesNotScrollAShortFile() async throws {
        let text = (1...12).map { "# Heading \($0)" }.joined(separator: "\n\n")
        let (split, document) = try await open("reload.md", text)
        document.replaceText(with: text + "\n\n# Reloaded")
        try await wait("render") { try await self.number(split, "return document.querySelectorAll('#content h1').length") == 13 }
        try await Task.sleep(nanoseconds: 200_000_000)
        let y = try await previewY(split)
        XCTAssertEqual(y, 0, accuracy: 1)
    }
}
