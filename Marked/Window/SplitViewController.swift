import AppKit

/// Editor on the left, preview on the right; either side can collapse.
final class SplitViewController: NSSplitViewController {
    let editorController: EditorViewController
    let previewController: PreviewViewController

    private lazy var editorItem = NSSplitViewItem(viewController: editorController)
    private lazy var previewItem = NSSplitViewItem(viewController: previewController)

    var layout: PreviewLayout = .split {
        didSet { applyLayout() }
    }

    init(document: MarkdownDocument) {
        editorController = EditorViewController(textStorage: document.textStorage)
        previewController = PreviewViewController(document: document)
        super.init(nibName: nil, bundle: nil)
        editorController.onScroll = { [weak self] in self?.editorDidScroll() }
        editorController.onReflow = { [weak self] in self?.realign() }
        editorController.onCaretMove = { [weak self] in self?.revealCaret() }
        previewController.onScroll = { [weak self] in self?.syncEditorScroll(toPosition: $0) }
        previewController.scrollAfterRender = { [weak self] in self?.scrollAfterRender() ?? .hold }
        previewController.lineCount = { [weak self] in self?.editorController.lineStartOffsets().count ?? 0 }
    }

    // MARK: - Scroll sync

    /// The pane the user scrolled last. The other one follows it, including after the
    /// window is resized or the text re-wraps.
    private var previewLeads = false
    private var realignPending = false

    private func editorDidScroll() {
        guard layout != .previewOnly else { return }
        previewLeads = false
        syncPreviewScroll()
    }

    /// Editor → preview, only while both are visible.
    func syncPreviewScroll() {
        guard layout == .split, let position = editorController.scrollPosition() else { return }
        previewController.scroll(.to(position))
    }

    /// Preview → editor, the same way round.
    func syncEditorScroll(toPosition position: Double) {
        guard layout != .editorOnly else { return }
        previewLeads = true
        guard layout == .split else { return }
        editorController.scroll(toPosition: position)
    }

    /// When all the text fits in the editor there's no scrolling to follow, but the
    /// preview can still be longer than its pane, so it follows the caret instead.
    private func revealCaret() {
        guard layout == .split, editorController.scrollPosition() == nil else { return }
        previewController.scroll(.reveal(editorController.caretPosition()))
    }

    private func scrollAfterRender() -> PreviewViewController.Scroll {
        let edited = editorController.userEdited
        editorController.userEdited = false
        guard layout == .split else { return .hold }
        if let position = editorController.scrollPosition() { return previewLeads ? .hold : .to(position) }
        return edited ? .reveal(editorController.caretPosition()) : .hold
    }

    /// Lines the panes up again after the text moved without anyone scrolling.
    private func realign() {
        guard layout == .split else { return }
        if previewLeads { previewController.reportScrollPosition() } else { syncPreviewScroll() }
    }

    override func splitViewDidResizeSubviews(_ notification: Notification) {
        super.splitViewDidResizeSubviews(notification)
        guard !realignPending else { return }
        realignPending = true
        // The panes' own contents are laid out after this.
        DispatchQueue.main.async { [weak self] in
            self?.realignPending = false
            self?.realign()
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func viewDidLoad() {
        super.viewDidLoad()
        splitView.isVertical = true
        splitView.dividerStyle = .thin

        editorItem.canCollapse = true
        editorItem.minimumThickness = 220
        editorItem.holdingPriority = .defaultLow
        previewItem.canCollapse = true
        previewItem.minimumThickness = 220
        previewItem.holdingPriority = .defaultLow

        addSplitViewItem(editorItem)
        addSplitViewItem(previewItem)
        applyLayout()
    }

    private func applyLayout() {
        guard isViewLoaded else { return }
        editorItem.isCollapsed = layout == .previewOnly
        previewItem.isCollapsed = layout == .editorOnly
        previewController.isActive = layout != .editorOnly
    }

    var isPreviewVisible: Bool { layout != .editorOnly }
}
