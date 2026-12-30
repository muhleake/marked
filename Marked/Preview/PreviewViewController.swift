import AppKit
import WebKit

/// The right-hand pane: a WKWebView showing the rendered document.
///
/// The web view (and with it WebKit's page, GPU and network processes) is created
/// only once the preview is first shown, so editor-only and `.txt` windows never
/// pay for it, and it is shut down explicitly when the window closes.
///
/// The page (preview.html + preview.css) loads once. Edits re-render off the main
/// thread and swap the article's contents through `update(html, base)`, so the
/// scroll position holds. That function and scroll sync live in an isolated
/// content world; the page itself runs no script (see the CSP in preview.html).
final class PreviewViewController: NSViewController, WKNavigationDelegate, WKScriptMessageHandler {
    static let debounceInterval: TimeInterval = 0.15
    /// At this pane width, Scale to Window shows the page at its normal size.
    static let scaleReferenceWidth: CGFloat = 640
    private static let scrollMessage = "previewScroll"

    private weak var document: MarkdownDocument?
    private(set) var webView: WKWebView!

    private static let renderQueue = DispatchQueue(label: "io.github.muhleake.marked.render", qos: .userInitiated)
    private var pendingRender: DispatchWorkItem?
    private var renderGeneration = 0
    private var pageLoaded = false
    private var rulesInstalled = false
    private var queuedUpdate: (html: String, base: String)?
    private var queuedScroll: Scroll?
    private var needsRenderWhenShown = true

    /// When false (pane collapsed), edits only mark the preview stale. The first
    /// time it turns true, the web view is created.
    var isActive = false {
        didSet {
            guard isActive, !oldValue else { return }
            makeWebViewIfNeeded()
            if needsRenderWhenShown { renderNow() }
        }
    }

    /// Where to scroll the preview. Positions are fractional source lines, as described
    /// at `EditorViewController.scrollPosition`.
    enum Scroll {
        /// Stay put.
        case hold
        /// Match this position.
        case to(Double)
        /// Match this position only if it's off screen.
        case reveal(Double)
    }

    /// The user scrolled the preview to this position.
    var onScroll: ((Double) -> Void)?

    /// Where the page should be once new contents are in.
    var scrollAfterRender: () -> Scroll = { .hold }

    /// Number of source lines, so the end of the file maps to the end of the page.
    var lineCount: () -> Int = { 0 }

    /// Called after each completed render with the time cmark took. Used by tests.
    var onRender: ((TimeInterval) -> Void)?

    /// Opens clicked links. Replaceable so tests don't launch a browser.
    var openExternally: (URL) -> Void = { NSWorkspace.shared.open($0) }

    init(document: MarkdownDocument) {
        self.document = document
        super.init(nibName: nil, bundle: nil)
        NotificationCenter.default.addObserver(
            self, selector: #selector(storageDidProcessEditing(_:)),
            name: NSTextStorage.didProcessEditingNotification, object: document.textStorage)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    deinit {
        NotificationCenter.default.removeObserver(self)
        pendingRender?.cancel()
    }

    static var shellURL: URL? { Bundle.main.url(forResource: "preview", withExtension: "html") }

    /// A web view set up like the preview: no persistent data, Marked's isolated-world script.
    static func makeWebView(frame: NSRect) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
        configuration.userContentController.addUserScript(WKUserScript(
            source: isolatedScript, injectionTime: .atDocumentEnd,
            forMainFrameOnly: true, in: .defaultClient))
        let webView = WKWebView(frame: frame, configuration: configuration)
        webView.allowsBackForwardNavigationGestures = false
        webView.allowsLinkPreview = false
        // Pinch to zoom.
        webView.allowsMagnification = true
        return webView
    }

    override func loadView() {
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 480, height: 600))
        container.setAccessibilityLabel("Preview")
        view = container
        if isActive { makeWebViewIfNeeded() }
    }

    private func makeWebViewIfNeeded() {
        guard webView == nil, isViewLoaded else { return }
        let webView = Self.makeWebView(frame: view.bounds)
        webView.autoresizingMask = [.width, .height]
        webView.navigationDelegate = self
        webView.configuration.userContentController.add(
            WeakScriptMessageHandler(self), contentWorld: .defaultClient, name: Self.scrollMessage)
        webView.setAccessibilityLabel("Preview")
        view.addSubview(webView)
        self.webView = webView
        applyTheme()
        applyZoom()
        NotificationCenter.default.addObserver(
            self, selector: #selector(themeDidChange(_:)), name: .previewThemeDidChange, object: nil)
        NotificationCenter.default.addObserver(
            self, selector: #selector(zoomDidChange(_:)), name: .previewZoomDidChange, object: nil)

        ContentRules.load { [weak self] rules in
            guard let self, let webView = self.webView else { return }
            if let rules { webView.configuration.userContentController.add(rules) }
            self.rulesInstalled = true
            self.loadShell()
        }
    }

    /// Shuts the preview down when its window closes. WebKit keeps a page alive
    /// through its own pending callbacks until it's torn down, and a live web view
    /// holds its window, so without this every closed window stayed in memory.
    func tearDown() {
        pendingRender?.cancel()
        pendingRender = nil
        renderGeneration += 1
        onScroll = nil
        onRender = nil
        scrollAfterRender = { .hold }
        NotificationCenter.default.removeObserver(self)
        guard let webView else { return }
        webView.navigationDelegate = nil
        webView.stopLoading()
        let content = webView.configuration.userContentController
        content.removeAllScriptMessageHandlers()
        content.removeAllUserScripts()
        content.removeAllContentRuleLists()
        webView.removeFromSuperview()
        self.webView = nil
        pageLoaded = false
    }

    @objc private func themeDidChange(_ note: Notification) { applyTheme() }

    /// Settings ▸ Preview theme: follow the system, or force light/dark.
    private func applyTheme() {
        webView?.appearance = Preferences.previewTheme.appearance
    }

    // MARK: - Zoom

    @objc private func zoomDidChange(_ note: Notification) { applyZoom() }

    override func viewDidLayout() {
        super.viewDidLayout()
        if Preferences.scalePreviewToWindow { applyZoom() }
    }

    /// `pageZoom` rather than magnification: text re-wraps to fit the pane instead of
    /// running off its edge.
    private func applyZoom() {
        guard let webView else { return }
        var zoom = Preferences.previewZoom
        if Preferences.scalePreviewToWindow, view.bounds.width > 0 {
            zoom *= Double(view.bounds.width / Self.scaleReferenceWidth).clamped(to: 0.5...1.5)
        }
        if abs(webView.pageZoom - zoom) > 0.001 { webView.pageZoom = zoom }
        // Back at 100% also clears any pinch.
        if Preferences.previewZoom == 1, webView.magnification != 1 { webView.magnification = 1 }
    }

    private func loadShell() {
        guard let shell = Self.shellURL, let webView else { return }
        // Read access to "/" lets relative images anywhere on disk load (the app is unsandboxed).
        webView.loadFileURL(shell, allowingReadAccessTo: URL(fileURLWithPath: "/"))
    }

    // MARK: - Rendering

    @objc private func storageDidProcessEditing(_ note: Notification) {
        guard let storage = note.object as? NSTextStorage, storage.editedMask.contains(.editedCharacters) else { return }
        scheduleRender()
    }

    func scheduleRender() {
        pendingRender?.cancel()
        guard isActive else { needsRenderWhenShown = true; return }
        let item = DispatchWorkItem { [weak self] in self?.renderNow() }
        pendingRender = item
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.debounceInterval, execute: item)
    }

    func renderNow() {
        pendingRender?.cancel()
        pendingRender = nil
        guard let document else { return }
        needsRenderWhenShown = false
        renderGeneration += 1
        let generation = renderGeneration
        let text = document.text
        let base = (document.fileURL?.deletingLastPathComponent() ?? FileManager.default.homeDirectoryForCurrentUser)
            .absoluteString

        Self.renderQueue.async { [weak self] in
            let start = CFAbsoluteTimeGetCurrent()
            let html = MarkdownRenderer.html(from: text)
            let elapsed = CFAbsoluteTimeGetCurrent() - start
            DispatchQueue.main.async {
                guard let self, generation == self.renderGeneration else { return }
                self.apply(html: html, base: base)
                self.onRender?(elapsed)
            }
        }
    }

    private func apply(html: String, base: String) {
        guard pageLoaded, let webView else { queuedUpdate = (html, base); return }
        let (mode, line) = Self.arguments(for: scrollAfterRender())
        webView.callAsyncJavaScript(
            "marked.update(html, base, lines, mode, line)",
            arguments: ["html": html, "base": base, "lines": lineCount(), "mode": mode, "line": line],
            in: nil, in: .defaultClient, completionHandler: nil)
    }

    /// Runs JavaScript in Marked's isolated world (where `marked.*` is defined).
    func evaluate(_ body: String, arguments: [String: Any] = [:]) async throws -> Any? {
        guard let webView else { throw CocoaError(.featureUnsupported) }
        return try await webView.callAsyncJavaScript(body, arguments: arguments, contentWorld: .defaultClient)
    }

    // MARK: - Scroll sync

    /// Scrolls the page. Doesn't call `onScroll`.
    func scroll(_ scroll: Scroll) {
        guard pageLoaded, let webView else { queuedScroll = scroll; return }
        let (mode, line) = Self.arguments(for: scroll)
        webView.callAsyncJavaScript(
            "marked.scroll(mode, line)", arguments: ["mode": mode, "line": line],
            in: nil, in: .defaultClient, completionHandler: nil)
    }

    private static func arguments(for scroll: Scroll) -> (mode: String, line: Double) {
        switch scroll {
        case .hold: ("hold", 0)
        case .to(let line): ("to", line)
        case .reveal(let line): ("reveal", line)
        }
    }

    /// Asks the page to report its position now (see `onScroll`).
    func reportScrollPosition() {
        guard pageLoaded, let webView else { return }
        webView.callAsyncJavaScript("marked.reportScroll()", arguments: [:], in: nil, in: .defaultClient, completionHandler: nil)
    }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.name == Self.scrollMessage, let line = message.body as? NSNumber else { return }
        onScroll?(line.doubleValue)
    }

    // MARK: - WKNavigationDelegate

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        pageLoaded = true
        if let queuedUpdate {
            self.queuedUpdate = nil
            apply(html: queuedUpdate.html, base: queuedUpdate.base)
        } else if isActive && needsRenderWhenShown {
            renderNow()
        }
        if let queuedScroll {
            self.queuedScroll = nil
            scroll(queuedScroll)
        }
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        decisionHandler(policy(for: navigationAction.request.url, type: navigationAction.navigationType,
                               isMainFrame: navigationAction.targetFrame?.isMainFrame ?? true))
    }

    /// The preview never navigates: only the initial shell load is allowed; clicked
    /// links open in the default browser (or app, for local files).
    func policy(for url: URL?, type: WKNavigationType, isMainFrame: Bool) -> WKNavigationActionPolicy {
        guard let url else { return .cancel }
        let shell = Self.shellURL

        if type == .linkActivated {
            // In-page anchors (#heading) scroll within the preview.
            if let shell, url.fragment != nil, url.withoutFragment == shell.withoutFragment { return .allow }
            openExternally(url)
            return .cancel
        }
        if !pageLoaded, isMainFrame, let shell, url.withoutFragment == shell.withoutFragment { return .allow }
        return .cancel
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        pageLoaded = false
        needsRenderWhenShown = true
        loadShell()
    }

    // MARK: - Isolated-world script

    static let isolatedScript = #"""
    (() => {
      const article = () => document.getElementById('content');
      const sourceStart = el => parseInt(el.getAttribute('data-sourcepos'), 10);

      // Resolve relative src/href against the document's folder. Parsing into a
      // <template> first keeps images from loading against the wrong base.
      function resolve(root, base) {
        for (const el of root.querySelectorAll('img[src], video[src], audio[src], source[src]')) {
          const src = el.getAttribute('src');
          try { el.setAttribute('src', new URL(src, base).href); } catch (e) {}
        }
        for (const a of root.querySelectorAll('a[href]')) {
          const href = a.getAttribute('href');
          if (href.startsWith('#')) continue;
          try { a.setAttribute('href', new URL(href, base).href); } catch (e) {}
        }
      }

      // Scrolling is matched by source line; see EditorViewController.scrollPosition.
      let lineCount = 0;
      let position = null;   // the source line the page was last scrolled to
      let ownScrollY = 0;    // where Marked last scrolled to, to tell that from the user
      let cachedAnchors = null;

      // Blocks whose source line and place on the page are both known, in order. Blocks
      // shown out of source order, such as footnotes, are left out.
      function anchors() {
        if (cachedAnchors) return cachedAnchors;
        const list = [{ line: 1, el: null }];
        for (const el of article().querySelectorAll('[data-sourcepos]')) {
          if (el.parentElement !== article() && !el.matches('li, tr')) continue;
          const line = sourceStart(el);
          if (line > list[list.length - 1].line) list.push({ line, el });
        }
        return cachedAnchors = list;
      }

      const pageHeight = () => document.documentElement.scrollHeight;
      const viewHeight = () => document.documentElement.clientHeight;
      const clamp = (value, low, high) => Math.min(high, Math.max(low, value));
      const anchorY = i => i >= anchors().length ? pageHeight()
        : anchors()[i].el ? anchors()[i].el.getBoundingClientRect().top + window.scrollY : 0;
      const anchorLine = i => i < anchors().length ? anchors()[i].line
        : Math.max(lineCount, anchors()[i - 1].line) + 1;

      // The last anchor at or before `value`.
      function lastAnchor(value, of) {
        let low = 0, high = anchors().length - 1;
        while (low < high) {
          const mid = (low + high + 1) >> 1;
          if (of(mid) <= value) low = mid; else high = mid - 1;
        }
        return low;
      }
      const between = (value, i, from, to) =>
        to(i) + (to(i + 1) - to(i)) * clamp((value - from(i)) / Math.max(0.001, from(i + 1) - from(i)), 0, 1);
      const yOf = line => between(line, lastAnchor(line, anchorLine), anchorLine, anchorY);
      const lineAt = y => between(y, lastAnchor(y, anchorY), anchorY, anchorLine);

      function currentPosition() {
        const max = pageHeight() - viewHeight();
        return max > 0 ? lineAt(clamp(window.scrollY / max, 0, 1) * pageHeight()) : null;
      }

      function scrollTo(line) {
        position = line;
        const max = pageHeight() - viewHeight();
        if (max > 0) window.scrollTo(0, clamp(yOf(line) / pageHeight() * max, 0, max));
        ownScrollY = window.scrollY;
      }

      function scroll(mode, line) {
        if (mode === 'reveal') {
          const y = yOf(line) - window.scrollY, atEnd = window.scrollY >= pageHeight() - viewHeight() - 1;
          if (y >= 0 && (y + 24 <= viewHeight() || atEnd)) mode = 'hold';
        }
        if (mode !== 'hold') { scrollTo(line); return; }
        position = currentPosition();
        ownScrollY = window.scrollY;
      }

      function report() {
        position = currentPosition();
        if (position !== null) window.webkit?.messageHandlers?.previewScroll?.postMessage(position);
      }

      window.addEventListener('scroll', () => {
        if (Math.abs(window.scrollY - ownScrollY) < 1) return;
        ownScrollY = NaN;
        report();
      }, { passive: true });

      // Resizing, zooming and images that finish loading move the text; stay with it.
      const stay = () => { if (position !== null) scrollTo(position); };
      window.addEventListener('resize', stay);
      article().addEventListener('load', stay, true);

      window.marked = {
        update(html, base, lines, mode, line) {
          const template = document.createElement('template');
          template.innerHTML = html;
          resolve(template.content, base);
          cachedAnchors = null;
          lineCount = lines;
          article().replaceChildren(template.content);
          scroll(mode, line);
        },
        scroll,
        reportScroll: report,
      };
    })();
    """#
}

/// WKUserContentController retains its message handlers; this keeps it from
/// retaining the view controller that owns the web view.
private final class WeakScriptMessageHandler: NSObject, WKScriptMessageHandler {
    private weak var target: WKScriptMessageHandler?

    init(_ target: WKScriptMessageHandler) { self.target = target }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        target?.userContentController(controller, didReceive: message)
    }
}

extension URL {
    var withoutFragment: URL {
        guard var components = URLComponents(url: self, resolvingAgainstBaseURL: false) else { return self }
        components.fragment = nil
        return components.url ?? self
    }
}
