import SwiftUI
import WebKit

/// WKWebView follows the actual space available after rotation, split view and keyboard insets.
struct AdaptiveBrowserContainer: View {
    let webView: AdaptiveWebView

    var body: some View {
        GeometryReader { viewport in
            HostedWebView(webView: webView)
                .frame(width: viewport.size.width, height: viewport.size.height)
                .clipped()
        }
        .layoutPriority(1)
    }

    private struct HostedWebView: UIViewRepresentable {
        let webView: AdaptiveWebView
        func makeUIView(context: Context) -> WKWebView { webView }
        func updateUIView(_ view: WKWebView, context: Context) {}
    }
}

@MainActor
final class AdaptiveWebView: WKWebView {
    private static let world = WKContentWorld.world(name: "FileDeck.Viewport")
    private static let messageName = "fileDeckViewport"
    private var fitTask: Task<Void, Never>?
    private var pageObserver: NSKeyValueObservation?
    private var lastAvailableWidth: CGFloat = 0
    private var fittedWidth: Double = 0

    init(configuration: WKWebViewConfiguration) {
        configuration.ignoresViewportScaleLimits = true
        let controller = configuration.userContentController
        controller.addUserScript(WKUserScript(source: Self.observeLayout, injectionTime: .atDocumentEnd,
                                               forMainFrameOnly: true, in: Self.world))
        super.init(frame: .zero, configuration: configuration)
        controller.add(ViewportMessages(view: self), contentWorld: Self.world, name: Self.messageName)
        clipsToBounds = true
        scrollView.clipsToBounds = true
        scrollView.contentInsetAdjustmentBehavior = .never

        pageObserver = observe(\.isLoading, options: [.new]) { [weak self] _, change in
            guard let loading = change.newValue else { return }
            Task { @MainActor in self?.scheduleFit(reset: loading) }
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("Use init(configuration:)") }

    override func layoutSubviews() {
        super.layoutSubviews()
        let width = bounds.width
        guard width > 0, abs(lastAvailableWidth - width) > 1 else { return }
        lastAvailableWidth = width
        Task { @MainActor [weak self] in self?.scheduleFit(reset: true) }
    }

    func fitToScreen() {
        scrollView.setZoomScale(scrollView.minimumZoomScale, animated: false)
        scheduleFit(reset: true)
    }

    fileprivate func scheduleFit(reset: Bool = false) {
        fitTask?.cancel()
        if reset {
            fittedWidth = 0
            pageZoom = 1
        }
        fitTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(120))
            guard !Task.isCancelled else { return }
            await self?.fitContent()
        }
    }

    private func fitContent() async {
        guard bounds.width > 0, !isLoading, !scrollView.isZooming, !scrollView.isZoomBouncing else { return }
        let dimensions = try? await evaluateJavaScript("window.fileDeckPageDimensions?.()", in: nil, contentWorld: Self.world)
        guard !Task.isCancelled, !isLoading, let sizes = dimensions as? [String: Double],
              let viewport = sizes["viewport"], let content = sizes["content"],
              viewport.isFinite, content.isFinite, viewport > 0,
              content > viewport + 8, content > fittedWidth + 8 else { return }
        let zoom = max(0.20, pageZoom * viewport / content)
        guard zoom < pageZoom - 0.01 else { return }
        fittedWidth = content
        pageZoom = zoom
    }

    private static let observeLayout = """
    (() => {
      const root = document.documentElement;
      const body = document.body;
      if (!root || !body) return;

      window.fileDeckPageDimensions = () => {
        const viewport = root.clientWidth;
        let content = Math.max(root.scrollWidth, body.scrollWidth, viewport);
        const dialogs = document.querySelectorAll('dialog[open], [role="dialog"], [aria-modal="true"], .tang-pass-login');
        for (const panel of dialogs) {
          const bounds = panel.getBoundingClientRect();
          const style = getComputedStyle(panel);
          if (bounds.height > 0 && style.visibility !== 'hidden' && Number(style.opacity) > 0) {
            content = Math.max(content, bounds.width);
          }
        }
        return { viewport, content };
      };

      let timeout;
      let previous = '';
      const changed = () => {
        if (timeout) return;
        timeout = setTimeout(() => {
          timeout = undefined;
          const size = window.fileDeckPageDimensions();
          const key = size.viewport + ':' + Math.ceil(size.content);
          if (key !== previous) {
            previous = key;
            window.webkit.messageHandlers.fileDeckViewport.postMessage(null);
          }
        }, 110);
      };

      const sizeObserver = new ResizeObserver(changed);
      sizeObserver.observe(root);
      sizeObserver.observe(body);
      new MutationObserver(changed).observe(body, {
        subtree: true,
        childList: true,
        attributes: true,
        attributeFilter: ['class', 'style', 'open', 'hidden', 'aria-hidden']
      });
      changed();
    })();
    """
}

@MainActor
private final class ViewportMessages: NSObject, WKScriptMessageHandler {
    weak var view: AdaptiveWebView?

    init(view: AdaptiveWebView) { self.view = view }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.frameInfo.isMainFrame else { return }
        view?.scheduleFit()
    }
}
