import AppKit

/// The raw-text pane: an NSTextView on the document's text storage.
final class EditorViewController: NSViewController, NSTextViewDelegate {
    let textStorage: NSTextStorage
    private(set) var textView: EditorTextView!
    private(set) var scrollView: NSScrollView!
    private(set) var statusLabel: NSTextField!
    private(set) var lineNumbers: LineNumberRulerView!
    private(set) var highlighter: MarkdownHighlighter!

    /// Tinting and list editing; off for plain .txt unless "Treat as Markdown".
    var isMarkdownEnabled = true {
        didSet { highlighter?.isEnabled = isMarkdownEnabled }
    }

    private static let countQueue = DispatchQueue(label: "io.github.muhleake.marked.counts", qos: .utility)
    private var pendingCount: DispatchWorkItem?
    private var countGeneration = 0
    /// Latest counts shown in the status bar (words, characters, lines).
    private(set) var counts = TextCounts(words: 0, characters: 0, lines: 0)

    /// Called (coalesced) when the visible text scrolls, unless `scroll(toPosition:)` did it.
    var onScroll: (() -> Void)?
    /// Called when a new text size moves the text without scrolling it.
    var onReflow: (() -> Void)?
    /// Called when the caret moves, but not when an edit moves it.
    var onCaretMove: (() -> Void)?
    /// Set when the user edits the text, as opposed to a reload from disk.
    var userEdited = false
    private var isProcessingEdit = false
    /// Where `scroll(toPosition:)` left the view, to tell its scrolling from the user's.
    private var ownScrollY: CGFloat?
    private var scrollNotificationPending = false

    /// UTF-16 offsets where each line starts; rebuilt lazily after edits.
    private var lineStarts: [Int]?

    init(textStorage: NSTextStorage) {
        self.textStorage = textStorage
        super.init(nibName: nil, bundle: nil)
        NotificationCenter.default.addObserver(
            self, selector: #selector(storageDidProcessEditing(_:)),
            name: NSTextStorage.didProcessEditingNotification, object: textStorage)
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func loadView() {
        // TextKit 1 stack so the view shares the document's NSTextStorage.
        let layoutManager = NSLayoutManager()
        layoutManager.allowsNonContiguousLayout = true
        textStorage.addLayoutManager(layoutManager)

        let container = NSTextContainer(size: NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude))
        container.widthTracksTextView = true
        layoutManager.addTextContainer(container)

        let textView = EditorTextView(frame: NSRect(x: 0, y: 0, width: 480, height: 600), textContainer: container)
        textView.minSize = NSSize(width: 0, height: 0)
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        configure(textView)

        let scrollView = NSScrollView()
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        // Never auto-hide. With always-visible scroll bars, hiding one widens the text,
        // which re-wraps it, which can bring the scroll bar back. For text just taller
        // than the window that loops forever and freezes the app on open.
        scrollView.autohidesScrollers = false
        scrollView.borderType = .noBorder
        scrollView.drawsBackground = true
        scrollView.documentView = textView

        let lineNumbers = LineNumberRulerView(textView: textView, scrollView: scrollView)
        lineNumbers.lineIndex = { [unowned self] in self.lineIndex(ofCharacterAt: $0) }
        scrollView.verticalRulerView = lineNumbers
        scrollView.hasVerticalRuler = true

        self.textView = textView
        self.scrollView = scrollView
        self.lineNumbers = lineNumbers

        // Slim status bar: words · characters · lines.
        let statusLabel = NSTextField(labelWithString: "")
        statusLabel.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        statusLabel.textColor = .secondaryLabelColor
        statusLabel.lineBreakMode = .byTruncatingTail
        statusLabel.setAccessibilityIdentifier("status")
        self.statusLabel = statusLabel
        let separator = NSBox()
        separator.boxType = .separator

        let root = NSView()
        for view in [scrollView, separator, statusLabel] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            root.addSubview(view)
        }
        NSLayoutConstraint.activate([
            scrollView.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            scrollView.topAnchor.constraint(equalTo: root.topAnchor),
            separator.topAnchor.constraint(equalTo: scrollView.bottomAnchor),
            separator.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            separator.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            statusLabel.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 12),
            statusLabel.trailingAnchor.constraint(lessThanOrEqualTo: root.trailingAnchor, constant: -12),
            statusLabel.topAnchor.constraint(equalTo: separator.bottomAnchor, constant: 3),
            statusLabel.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -4),
        ])
        view = root
        textView.delegate = self
        highlighter = MarkdownHighlighter(textStorage: textStorage, enabled: isMarkdownEnabled)
        applyFontSize()
        applyDisplayOptions()
        updateCounts(immediately: true)

        NotificationCenter.default.addObserver(
            self, selector: #selector(fontSizeDidChange(_:)), name: .editorFontSizeDidChange, object: nil)
        NotificationCenter.default.addObserver(
            self, selector: #selector(displayOptionsDidChange(_:)), name: .editorDisplayDidChange, object: nil)

        scrollView.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(
            self, selector: #selector(visibleRectDidChange(_:)),
            name: NSView.boundsDidChangeNotification, object: scrollView.contentView)
    }

    @objc private func storageDidProcessEditing(_ note: Notification) {
        guard textStorage.editedMask.contains(.editedCharacters) else { return }
        updateLineStarts(editedRange: textStorage.editedRange, changeInLength: textStorage.changeInLength)
        isProcessingEdit = true
        DispatchQueue.main.async { [weak self] in self?.isProcessingEdit = false }
        updateCounts()
    }

    @objc private func fontSizeDidChange(_ note: Notification) {
        applyFontSize()
        DispatchQueue.main.async { [weak self] in self?.onReflow?() }
    }

    @objc private func displayOptionsDidChange(_ note: Notification) {
        applyDisplayOptions()
    }

    /// View ▸ Show Line Numbers and Show Indentation Guides, shared by every window.
    func applyDisplayOptions() {
        scrollView.rulersVisible = Preferences.showLineNumbers
        textView.showsIndentGuides = Preferences.showIndentGuides
    }

    // MARK: - Status bar

    /// Counts off the main thread (word counting a long document isn't free),
    /// coalescing bursts of typing.
    func updateCounts(immediately: Bool = false) {
        pendingCount?.cancel()
        countGeneration += 1
        let generation = countGeneration
        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            let text = self.textStorage.string
            Self.countQueue.async {
                let counts = TextCounts(text)
                DispatchQueue.main.async {
                    guard generation == self.countGeneration else { return }
                    self.counts = counts
                    self.statusLabel.stringValue = counts.description
                    self.lineNumbers.lineCount = counts.lines
                }
            }
        }
        pendingCount = item
        DispatchQueue.main.asyncAfter(deadline: .now() + (immediately ? 0 : 0.12), execute: item)
    }

    // MARK: - NSTextViewDelegate

    func textView(_ textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        guard isMarkdownEnabled else { return false }
        let text = textView.string, selection = textView.selectedRange()
        switch selector {
        case #selector(NSResponder.insertNewline(_:)):
            guard let edit = ListContinuation.newline(in: text, selection: selection) else { return false }
            apply(edit, actionName: "Typing")
            return true
        case #selector(NSResponder.insertTab(_:)):
            guard let edit = ListContinuation.indent(in: text, selection: selection, outdent: false) else { return false }
            apply(edit, actionName: "Indent")
            return true
        case #selector(NSResponder.insertBacktab(_:)):
            // Shift-Tab never moves focus out of the editor.
            if let edit = ListContinuation.indent(in: text, selection: selection, outdent: true) {
                apply(edit, actionName: "Outdent")
            }
            return true
        default:
            return false
        }
    }

    func textDidChange(_ notification: Notification) { userEdited = true }

    func textViewDidChangeSelection(_ notification: Notification) {
        if !isProcessingEdit { onCaretMove?() }
    }

    @objc private func visibleRectDidChange(_ note: Notification) {
        guard !scrollNotificationPending else { return }
        scrollNotificationPending = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.scrollNotificationPending = false
            if let y = self.ownScrollY, abs(self.scrollView.contentView.bounds.minY - y) < 0.5 { return }
            self.ownScrollY = nil
            self.onScroll?()
        }
    }

    // MARK: - Scroll position

    // Both panes describe where they're scrolled to as a fractional, 1-based source
    // line, taken at a point that slides down the pane as it scrolls: its top edge at
    // the top of the document, its middle halfway through, its bottom edge at the end.
    // Matching at that point puts the same text at about the same height in both panes
    // and brings both to the top and the bottom together, whichever one is longer.

    private var maxScrollY: CGFloat { textView.frame.height - scrollView.contentView.bounds.height }

    /// The current position, from 1 to the number of lines + 1, or nil when the whole
    /// text fits and there's nothing to scroll.
    func scrollPosition() -> Double? {
        guard isViewLoaded, textStorage.length > 0, maxScrollY > 0.5 else { return nil }
        let progress = (scrollView.contentView.bounds.minY / maxScrollY).clamped(to: 0...1)
        return sourceLine(atY: progress * textView.frame.height)
    }

    /// Scrolls to a position; the inverse of `scrollPosition`. Doesn't call `onScroll`.
    func scroll(toPosition position: Double) {
        guard isViewLoaded, let layoutManager = textView.layoutManager, textStorage.length > 0, maxScrollY > 0.5 else { return }
        // Exact positions need layout up to this point (layout is non-contiguous).
        let starts = lineStartOffsets()
        let next = Int(position.clamped(to: 1...Double(starts.count + 1)))
        let end = next < starts.count ? starts[next] + 1 : textStorage.length
        layoutManager.ensureLayout(forCharacterRange: NSRange(location: 0, length: min(end, textStorage.length)))

        // The view's height is an estimate until everything is laid out, and scrolling
        // can lay out more of it. Aim again if it changed.
        let clip = scrollView.contentView
        for _ in 0..<3 {
            let height = textView.frame.height
            let y = yPosition(ofSourceLine: position) / height * maxScrollY
            clip.scroll(to: NSPoint(x: 0, y: y.clamped(to: 0...max(0, maxScrollY))))
            if textView.frame.height == height { break }
        }
        scrollView.reflectScrolledClipView(clip)
        ownScrollY = clip.bounds.minY
    }

    /// The caret as a source line, with how far along the line it is as the fraction.
    func caretPosition() -> Double {
        let offset = min(textView.selectedRange().location, textStorage.length)
        let starts = lineStartOffsets(), line = lineIndex(ofCharacterAt: offset)
        if offset == textStorage.length { return Double(starts.count + 1) }
        let end = line + 1 < starts.count ? starts[line + 1] : textStorage.length
        return Double(line + 1) + Double(offset - starts[line]) / Double(max(1, end - starts[line]))
    }

    private func sourceLine(atY y: CGFloat) -> Double {
        guard let layoutManager = textView.layoutManager, let container = textView.textContainer else { return 1 }
        let count = lineStartOffsets().count
        if y <= 0 { return 1 }
        if y >= textView.frame.height { return Double(count + 1) }
        let point = NSPoint(x: 0, y: y - textView.textContainerOrigin.y)
        let glyph = layoutManager.glyphIndex(for: point, in: container)
        var line = lineIndex(ofCharacterAt: layoutManager.characterIndexForGlyph(at: glyph))
        // The empty line after a final line break has no character of its own.
        if line == count - 2, y >= top(ofLine: count - 1) { line = count - 1 }
        let top = top(ofLine: line), height = self.top(ofLine: line + 1) - top
        return Double(line + 1) + (height > 0 ? Double((y - top) / height).clamped(to: 0...0.9999) : 0)
    }

    private func yPosition(ofSourceLine position: Double) -> CGFloat {
        let count = lineStartOffsets().count
        if position <= 1 { return 0 }
        if position >= Double(count + 1) { return textView.frame.height }
        let line = Int(position) - 1
        let top = top(ofLine: line)
        return top + (self.top(ofLine: line + 1) - top) * CGFloat(position - position.rounded(.down))
    }

    /// Where a 0-based line starts in the text view. The first line includes the space
    /// above it, and the end of the last line is the bottom of the view.
    private func top(ofLine line: Int) -> CGFloat {
        let starts = lineStartOffsets()
        guard line > 0 else { return 0 }
        guard line < starts.count, let layoutManager = textView.layoutManager else { return textView.frame.height }
        if starts[line] < textStorage.length {
            let glyph = layoutManager.glyphIndexForCharacter(at: starts[line])
            return layoutManager.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil).minY + textView.textContainerOrigin.y
        }
        let extra = layoutManager.extraLineFragmentRect
        return extra.height > 0 ? extra.minY + textView.textContainerOrigin.y : textView.frame.height
    }

    /// 0-based line containing the UTF-16 offset.
    func lineIndex(ofCharacterAt offset: Int) -> Int {
        let starts = lineStartOffsets()
        var low = 0, high = starts.count - 1
        while low < high {
            let mid = (low + high + 1) / 2
            if starts[mid] <= offset { low = mid } else { high = mid - 1 }
        }
        return low
    }

    func lineStartOffsets() -> [Int] {
        if let lineStarts { return lineStarts }
        let starts = Self.lineStarts(of: textStorage.string as NSString)
        lineStarts = starts
        return starts
    }

    /// Offsets where each line starts: 0, then just after every line break.
    static func lineStarts(of string: NSString) -> [Int] {
        [0] + lineBreakEnds(in: string, range: NSRange(location: 0, length: string.length))
    }

    /// Offsets just after each line break in `range`.
    private static func lineBreakEnds(in string: NSString, range: NSRange) -> [Int] {
        var starts: [Int] = []
        var search = range
        while search.length > 0 {
            let newline = string.range(of: "\n", options: .literal, range: search)
            if newline.location == NSNotFound { break }
            starts.append(newline.location + 1)
            search = NSRange(location: newline.location + 1, length: NSMaxRange(range) - newline.location - 1)
        }
        return starts
    }

    /// Patches the line table for one edit instead of rescanning the file, so line
    /// numbers stay cheap while typing in long files.
    private func updateLineStarts(editedRange: NSRange, changeInLength delta: Int) {
        guard var starts = lineStarts, editedRange.location != NSNotFound else { lineStarts = nil; return }
        let oldEnd = NSMaxRange(editedRange) - delta
        // Starts after a line break inside the edited text are replaced; later ones move.
        func firstIndex(after offset: Int) -> Int {
            var low = 0, high = starts.count
            while low < high {
                let mid = (low + high) / 2
                if starts[mid] <= offset { low = mid + 1 } else { high = mid }
            }
            return low
        }
        let lower = firstIndex(after: editedRange.location), upper = firstIndex(after: oldEnd)
        for index in upper..<starts.count { starts[index] += delta }
        starts.replaceSubrange(lower..<upper, with: Self.lineBreakEnds(in: textStorage.string as NSString, range: editedRange))
        lineStarts = starts
    }

    private func configure(_ textView: NSTextView) {
        textView.isRichText = false
        textView.importsGraphics = false
        textView.allowsUndo = true
        textView.usesFindBar = true
        textView.isIncrementalSearchingEnabled = true
        textView.usesFontPanel = false
        textView.usesRuler = false
        textView.allowsDocumentBackgroundColorChange = false
        textView.textContainerInset = NSSize(width: 12, height: 10)

        textView.isContinuousSpellCheckingEnabled = true
        textView.isGrammarCheckingEnabled = false
        textView.isAutomaticSpellingCorrectionEnabled = false
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.isAutomaticLinkDetectionEnabled = false
        textView.isAutomaticDataDetectionEnabled = false
        textView.smartInsertDeleteEnabled = false
        textView.isAutomaticTextCompletionEnabled = false
    }

    /// Applies a Markdown command as a single undo step, then selects its result.
    func apply(_ edit: MarkdownEdit, actionName: String) {
        textView.breakUndoCoalescing()
        guard textView.shouldChangeText(in: edit.range, replacementString: edit.replacement) else { return }
        textStorage.replaceCharacters(in: edit.range,
                                      with: NSAttributedString(string: edit.replacement, attributes: EditorStyle.baseAttributes()))
        textView.didChangeText()
        textView.undoManager?.setActionName(actionName)
        textView.setSelectedRange(edit.selection)
        textView.scrollRangeToVisible(edit.selection)
        textView.breakUndoCoalescing()
    }

    func applyFontSize() {
        let attributes = EditorStyle.baseAttributes()
        textView.font = attributes[.font] as? NSFont
        textView.defaultParagraphStyle = attributes[.paragraphStyle] as? NSParagraphStyle
        textView.typingAttributes = attributes
        highlighter?.highlightAll()
        lineNumbers?.updateThickness()
        lineNumbers?.needsDisplay = true
    }
}
