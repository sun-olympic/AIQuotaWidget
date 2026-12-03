import AppKit
import WebKit

@MainActor
final class CursorDashboardWindow: NSObject, WKNavigationDelegate, WKUIDelegate {
    private let browser = WKWebView()
    private let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 860, height: 660),
                                  styleMask: [.titled, .closable, .resizable, .miniaturizable],
                                  backing: .buffered, defer: false)
    var onDashboard: (() -> Void)?

    override init() {
        super.init()
        browser.navigationDelegate = self
        browser.uiDelegate = self
        window.contentView = browser
        window.isReleasedWhenClosed = false
        window.center()
    }

    func show() {
        guard let url = ProductTab.cursor.dashboardURL else { return }
        window.title = "Cursor · cursor.com"
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        browser.load(URLRequest(url: url))
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        window.title = "Cursor · " + (webView.url?.host ?? "")
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard let url = webView.url, url.scheme == "https", url.host == "cursor.com",
              ["dashboard", "settings"].contains(url.pathComponents.dropFirst().first ?? "") else { return }
        onDashboard?()
    }

    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for action: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        if action.targetFrame == nil, action.request.url?.scheme == "https" {
            webView.load(action.request)
        }
        return nil
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        guard (error as NSError).code != NSURLErrorCancelled, window.isVisible else { return }
        let alert = NSAlert(error: error)
        alert.beginSheetModal(for: window)
    }
}
