import AppKit
import XCTest
@testable import Marked

/// Commands as the menus and toolbar run them, including the panels they open, and
/// reopening windows at launch.
@MainActor
final class CommandTests: XCTestCase {
    private var tempDir: URL!
    private var opened: [NSDocument] = []
    private var app: AppDelegate { NSApp.delegate as! AppDelegate }

    override func setUp() async throws {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("MarkedCommandTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        for doc in opened { doc.close() }
        opened.removeAll()
        try? FileManager.default.removeItem(at: tempDir)
    }

    private func open(_ name: String, _ text: String) async throws -> (MarkdownDocument, DocumentWindowController) {
        let url = tempDir.appendingPathComponent(name)
        try Data(text.utf8).write(to: url)
        let (doc, _) = try await NSDocumentController.shared.openDocument(withContentsOf: url, display: true)
        opened.append(doc)
        return (try XCTUnwrap(doc as? MarkdownDocument), try XCTUnwrap(doc.windowControllers.first as? DocumentWindowController))
    }

    private func wait(_ what: String, timeout: TimeInterval = 8, file: StaticString = #filePath, line: UInt = #line,
                      until condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            guard Date() < deadline else { XCTFail("Timed out waiting for \(what)", file: file, line: line); return }
            try await Task.sleep(nanoseconds: 30_000_000)
        }
    }

    // MARK: - Save, print and PDF

    func testSavePanelShowsExtensionsAndKeepsThem() async throws {
        let (doc, _) = try await open("save.md", "x")
        let panel = NSSavePanel()
        XCTAssertTrue(doc.prepareSavePanel(panel))
        XCTAssertFalse(panel.isExtensionHidden)
        XCTAssertFalse(panel.allowsOtherFileTypes)
    }

    func testExportAsPDFAsksWhereThenWritesTheFile() async throws {
        let (doc, controller) = try await open("Trip notes.md", "# Trip")
        let window = try XCTUnwrap(controller.window)
        doc.saveToPDF(nil)
        try await wait("the save panel") { window.attachedSheet is NSSavePanel }
        let panel = try XCTUnwrap(window.attachedSheet as? NSSavePanel)
        XCTAssertEqual(panel.nameFieldStringValue, "Trip notes.pdf")
        XCTAssertEqual(panel.allowedContentTypes, [.pdf])
        XCTAssertEqual(panel.directoryURL?.standardizedFileURL.path, tempDir.standardizedFileURL.path)

        window.endSheet(panel, returnCode: .OK)
        let pdf = tempDir.appendingPathComponent("Trip notes.pdf")
        try await wait("the PDF") { ((try? Data(contentsOf: pdf))?.count ?? 0) > 0 }
        XCTAssertEqual(try Data(contentsOf: pdf).prefix(4), Data("%PDF".utf8))
        try await wait("the sheets to close") { window.attachedSheet == nil }
        // Marked looks for the file every 50 ms. Deleting it (in tearDown) before it has
        // looked would make it report a failed export.
        try await Task.sleep(nanoseconds: 300_000_000)
    }

    func testCancellingExportWritesNothing() async throws {
        let (doc, controller) = try await open("cancel.md", "# No")
        let window = try XCTUnwrap(controller.window)
        doc.saveToPDF(nil)
        try await wait("the save panel") { window.attachedSheet != nil }
        window.endSheet(try XCTUnwrap(window.attachedSheet), returnCode: .cancel)
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: tempDir.path), ["cancel.md"])
    }

    func testPrintOpensThePrintPanel() async throws {
        let (doc, controller) = try await open("print.md", "# Print me")
        let window = try XCTUnwrap(controller.window)
        doc.printDocument(nil)
        try await wait("the print panel") { window.attachedSheet != nil }
        if let sheet = window.attachedSheet { window.endSheet(sheet, returnCode: .cancel) }
        try await wait("the panel to close") { window.attachedSheet == nil }
    }

    // MARK: - Changed by another app

    func testReloadPromptOffersBothChoices() async throws {
        let (doc, controller) = try await open("changed.md", "old")
        let window = try XCTUnwrap(controller.window)
        var answers: [Bool] = []
        for (response, expected) in [(NSApplication.ModalResponse.alertFirstButtonReturn, true), (.alertSecondButtonReturn, false)] {
            doc.askToReload(doc) { answers.append($0) }
            try await wait("the prompt") { window.attachedSheet != nil }
            let sheet = try XCTUnwrap(window.attachedSheet)
            func texts(_ view: NSView) -> [String] {
                [(view as? NSButton)?.title ?? (view as? NSTextField)?.stringValue].compactMap { $0 } + view.subviews.flatMap(texts)
            }
            let shown = texts(try XCTUnwrap(sheet.contentView))
            XCTAssertTrue(shown.contains("Reload") && shown.contains("Keep This Version"), "\(shown)")
            XCTAssertTrue(shown.contains { $0.contains("“changed.md” was changed by another application.") }, "\(shown)")
            window.endSheet(sheet, returnCode: response)
            try await wait("the answer") { answers.last == expected }
            try await wait("the prompt to close") { window.attachedSheet == nil }
        }
        XCTAssertEqual(answers, [true, false])
    }

    func testBecomingActiveChecksForOutsideChanges() async throws {
        let (doc, _) = try await open("active.md", "old")
        var asked = 0
        doc.askToReload = { _, answer in asked += 1; answer(false) }
        // Written without file coordination, so only the check on activation is sure to see it.
        try Data("new".utf8).write(to: try XCTUnwrap(doc.fileURL))
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(5)], ofItemAtPath: doc.fileURL!.path)
        app.applicationDidBecomeActive(Notification(name: NSApplication.didBecomeActiveNotification))
        try await wait("the check") { asked > 0 }
        XCTAssertEqual(doc.text, "old", "kept, as answered")
    }

    // MARK: - Layout controls

    func testToolbarLayoutButtonsSwitchLayouts() async throws {
        let (_, controller) = try await open("layout.md", "# x")
        controller.layout = .split
        let group = try XCTUnwrap(controller.window?.toolbar?.items.first { $0.itemIdentifier == ToolbarController.layoutItem } as? NSToolbarItemGroup)
        for (index, layout) in PreviewLayout.allCases.enumerated().reversed() {
            group.selectedIndex = index
            XCTAssertTrue(NSApp.sendAction(try XCTUnwrap(group.action), to: group.target, from: group))
            XCTAssertEqual(controller.layout, layout)
        }
    }

    func testViewMenuSetsAndChecksTheLayout() async throws {
        let (_, controller) = try await open("menu.md", "# x")
        for (index, layout) in PreviewLayout.allCases.enumerated().reversed() {
            let item = NSMenuItem(title: "", action: #selector(DocumentWindowController.setPreviewLayout(_:)), keyEquivalent: "")
            item.tag = index
            controller.setPreviewLayout(item)
            XCTAssertEqual(controller.layout, layout)
            XCTAssertTrue(controller.validateMenuItem(item))
            XCTAssertEqual(item.state, .on)
        }
        let (_, text) = try await open("menu.txt", "x")
        let item = NSMenuItem(title: "", action: #selector(DocumentWindowController.setPreviewLayout(_:)), keyEquivalent: "")
        text.setPreviewLayout(item)
        XCTAssertEqual(text.layout, .editorOnly, "plain text has no preview to show")
        XCTAssertFalse(text.validateMenuItem(item))
    }

    func testCustomizeToolbarOffersEveryButton() async throws {
        let (_, controller) = try await open("palette.md", "# x")
        let toolbar = try XCTUnwrap(controller.window?.toolbar)
        let allowed = try XCTUnwrap(toolbar.delegate?.toolbarAllowedItemIdentifiers?(toolbar))
        XCTAssertEqual(allowed.count, Set(allowed).count, "no duplicates")
        for identifier in toolbar.items.map(\.itemIdentifier) { XCTAssertTrue(allowed.contains(identifier), identifier.rawValue) }
    }

    // MARK: - App menu commands

    func testZoomOutUndoesZoomInAndStopsAtTheSmallestSize() {
        let size = Preferences.editorFontSize, zoom = Preferences.previewZoom
        defer { Preferences.editorFontSize = size; Preferences.previewZoom = zoom }
        app.zoomToActualSize(nil)
        app.zoomIn(nil)
        app.zoomOut(nil)
        XCTAssertEqual(Preferences.editorFontSize, Preferences.defaultFontSize)
        XCTAssertEqual(Preferences.previewZoom, 1, accuracy: 0.001)

        let item = NSMenuItem(title: "", action: #selector(AppDelegate.zoomOut(_:)), keyEquivalent: "")
        XCTAssertTrue(app.validateMenuItem(item))
        for _ in 0..<60 { app.zoomOut(nil) }
        XCTAssertEqual(Preferences.editorFontSize, Preferences.fontSizeRange.lowerBound)
        XCTAssertEqual(Preferences.previewZoom, Preferences.previewZoomRange.lowerBound, accuracy: 0.001)
        XCTAssertFalse(app.validateMenuItem(item))
    }

    func testSettingsOpens() throws {
        app.showSettings(nil)
        let window = try XCTUnwrap(SettingsWindowController.shared.window)
        XCTAssertTrue(window.isVisible)
        window.close()
    }

    // MARK: - Reopening windows at launch

    /// If nothing from last time can be reopened, such as a file deleted since, start
    /// with an empty document instead of no window. (Runs the event loop itself: as an
    /// async test, restoring a window crashes Swift's test runner.)
    func testFailedRestoreOpensAnEmptyDocument() throws {
        let controller = NSDocumentController.shared
        for other in controller.documents where other.fileURL == nil && !other.isDocumentEdited { other.close() }
        XCTAssertTrue(controller.documents.isEmpty)

        let archiver = NSKeyedArchiver(requiringSecureCoding: true)
        archiver.finishEncoding()
        let state = try NSKeyedUnarchiver(forReadingFrom: archiver.encodedData)
        let done = expectation(description: "restore")
        MarkdownDocumentController.restoreWindow(withIdentifier: .init("document"), state: state) { window, _ in
            XCTAssertNil(window)
            done.fulfill()
        }
        wait(for: [done], timeout: 8)
        let empty = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in controller.documents.count == 1 }, object: nil)
        wait(for: [empty], timeout: 5)
        opened = controller.documents
        XCTAssertNil(opened.first?.fileURL)
    }
}
