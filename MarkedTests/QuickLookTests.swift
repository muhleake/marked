import QuickLookUI
import UniformTypeIdentifiers
import XCTest
@testable import Marked

/// The Finder preview extension: the page it builds, and a whole request.
final class QuickLookTests: XCTestCase {
    /// Finder makes these; there's no public way to set the file.
    private final class Request: QLFilePreviewRequest {
        var url = URL(fileURLWithPath: "/")
        override var fileURL: URL { url }
    }

    private var file: URL!

    override func setUp() {
        file = FileManager.default.temporaryDirectory.appendingPathComponent("MarkedQL-\(UUID().uuidString).md")
    }

    override func tearDown() { try? FileManager.default.removeItem(at: file) }

    private func preview(_ data: Data) async throws -> QLPreviewReply {
        try data.write(to: file)
        let request = Request()
        request.url = file
        return try await PreviewProvider().providePreview(for: request)
    }

    func testPageHasTheBodyStylesAndTitle() {
        let page = PreviewProvider.page(body: "<h1>Hi</h1>", title: "notes.md")
        XCTAssertTrue(page.contains("<article class=\"markdown-body\"><h1>Hi</h1></article>"))
        XCTAssertTrue(page.contains("<title>notes.md</title>"))
        XCTAssertTrue(page.contains(".markdown-body"), "the preview's stylesheet is inlined")
        XCTAssertTrue(page.contains("content=\"light dark\""), "follows dark mode")
    }

    func testPageBlocksScriptsAndTheNetwork() {
        let page = PreviewProvider.page(body: "", title: "")
        XCTAssertTrue(page.contains("content=\"default-src 'none'; style-src 'unsafe-inline'; img-src data:\""))
        XCTAssertFalse(page.contains("<script"))
    }

    func testTitleIsEscaped() {
        let page = PreviewProvider.page(body: "", title: "</title><b>&.md")
        XCTAssertTrue(page.contains("<title>&lt;/title&gt;&lt;b&gt;&amp;.md</title>"))
    }

    func testPreviewsAMarkdownFile() async throws {
        _ = try await preview(Data("---\ntitle: x\n---\n\n# Hello\n\n- [x] done".utf8))
    }

    func testPreviewsOtherEncodings() async throws {
        _ = try await preview(Data([0x93, 0x48, 0x69, 0x94]))  // “Hi” in Windows-1252
        _ = try await preview(Data())
    }

    func testMissingFileFails() async {
        let request = Request()
        request.url = file
        do {
            _ = try await PreviewProvider().providePreview(for: request)
            XCTFail("expected an error for a file that doesn't exist")
        } catch {}
    }
}
