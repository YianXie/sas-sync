// Shows summary pages fetched from the Mac (with the offline cache) in a WKWebView.

import SwiftUI
import WebKit

/// Loads `path` (a `files/...` path on the Mac server) and displays it. Links to other summary pages on the
/// Mac stay in the app; every other link opens in Safari.
struct RemotePage: View {
    @EnvironmentObject var model: AppModel
    let path: String
    /// For archived web pages (Full eNews), resolve relative images/CSS against the real site instead.
    var siteBase: URL? = nil
    @State private var current: String?
    @State private var loaded: (html: String, base: URL?)?
    @State private var failed = false

    var body: some View {
        ZStack {
            if let loaded {
                HTMLView(html: loaded.html, baseURL: siteBase ?? loaded.base, serverBase: model.api?.base,
                         openInternal: { current = $0 })
            } else if failed {
                ContentUnavailableView("Couldn't load this page", systemImage: "wifi.slash",
                                       description: Text("Your Mac isn't reachable and there's no saved copy on this iPhone yet."))
            } else {
                ProgressView()
            }
        }
        .task(id: "\(current ?? path)#\(model.pageVersion)") {
            let p = current ?? path
            if let r = await model.page(p) { loaded = r; failed = false } else { loaded = nil; failed = true }
        }
        .onChange(of: path) { _, _ in current = nil }
    }
}

struct HTMLView: UIViewRepresentable {
    let html: String
    let baseURL: URL?
    let serverBase: String?
    let openInternal: (String) -> Void

    // Summary pages were written for a desktop window: give them a phone viewport and tighter margins.
    static let fitScript = WKUserScript(source: """
        if (!document.querySelector('meta[name=viewport]')) {
          var m = document.createElement('meta'); m.name = 'viewport';
          m.content = 'width=device-width, initial-scale=1'; document.head.appendChild(m);
          var s = document.createElement('style');
          s.textContent = 'body{margin:16px auto!important;padding:0 16px!important;-webkit-text-size-adjust:100%}';
          document.head.appendChild(s);
        }
        """, injectionTime: .atDocumentEnd, forMainFrameOnly: true)

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> WKWebView {
        let cfg = WKWebViewConfiguration()
        cfg.userContentController.addUserScript(Self.fitScript)
        let wv = WKWebView(frame: .zero, configuration: cfg)
        wv.isOpaque = false
        wv.backgroundColor = .clear
        wv.navigationDelegate = context.coordinator
        wv.uiDelegate = context.coordinator
        return wv
    }

    func updateUIView(_ wv: WKWebView, context: Context) {
        context.coordinator.parent = self
        let key = "\(html.hashValue)#\(baseURL?.absoluteString ?? "")"
        guard context.coordinator.loadedKey != key else { return }
        context.coordinator.loadedKey = key
        wv.loadHTMLString(html, baseURL: baseURL)
    }

    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate {
        var parent: HTMLView?
        var loadedKey = ""

        static func sameDocument(_ a: URL?, _ b: URL?) -> Bool {
            guard let a, let b, var ca = URLComponents(url: a, resolvingAgainstBaseURL: false),
                  var cb = URLComponents(url: b, resolvingAgainstBaseURL: false) else { return false }
            ca.fragment = nil; cb.fragment = nil
            return ca.url == cb.url
        }

        /// true if handled (opened elsewhere); false if the web view should navigate normally.
        func route(_ url: URL, from wv: WKWebView) -> Bool {
            if url.fragment != nil && Self.sameDocument(url, wv.url) { return false }   // in-page anchors
            if let base = parent?.serverBase, url.absoluteString.hasPrefix(base + "/files/") {
                parent?.openInternal(String(url.absoluteString.dropFirst(base.count + 1)))   // needs the auth token
                return true
            }
            UIApplication.shared.open(url)
            return true
        }

        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                     decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            if action.navigationType == .linkActivated, let url = action.request.url, route(url, from: webView) {
                decisionHandler(.cancel); return
            }
            decisionHandler(.allow)
        }

        func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                     for action: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
            if let url = action.request.url { _ = route(url, from: webView) }   // target=_blank links
            return nil
        }
    }
}
