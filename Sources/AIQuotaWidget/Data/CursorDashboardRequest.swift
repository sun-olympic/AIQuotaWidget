import WebKit

/// A top-level, same-origin GET uses only this app's WebKit session.
/// Authentication pages and redirects are never evaluated as usage data.
@MainActor
final class CursorDashboardRequest: NSObject, WKNavigationDelegate {
    private let endpoint: URL
    private let webView = WKWebView()
    private var continuation: CheckedContinuation<Data, Error>?
    private var timeout: Task<Void, Never>?

    init(endpoint: URL = URL(string: "https://cursor.com/api/usage-summary")!) {
        self.endpoint = endpoint
    }

    func read() async throws -> Data {
        try Task.checkCancellation()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                self.continuation = continuation
                webView.navigationDelegate = self
                var request = URLRequest(url: endpoint, cachePolicy: .reloadIgnoringLocalCacheData)
                request.setValue("application/json", forHTTPHeaderField: "Accept")
                webView.load(request)
                timeout = Task {
                    try? await Task.sleep(nanoseconds: 20_000_000_000)
                    guard !Task.isCancelled else { return }
                    finish(.failure(QuotaError.timeout))
                }
            }
        } onCancel: {
            Task { @MainActor in self.finish(.failure(CancellationError())) }
        }
    }

    /// Perform the dashboard POST from a same-origin page so WebKit owns authentication.
    static func legacyUsageEvents() async throws -> [RecentRequest] {
        let page = CursorDashboardRequest()
        _ = try await page.read()
        try Task.checkCancellation()
        let body = try await page.webView.callAsyncJavaScript("""
            const response = await fetch("/api/dashboard/get-filtered-usage-events", {
                method: "POST", credentials: "same-origin", redirect: "error",
                headers: {"Content-Type": "application/json"},
                body: JSON.stringify({page: 1, pageSize}), signal: AbortSignal.timeout(15000)
            });
            if (!response.ok) throw new Error("History HTTP " + response.status);
            return await response.text();
            """, arguments: ["pageSize": CursorDashboardAPI.recentPageSize], in: nil, contentWorld: .defaultClient)
        guard let text = body as? String else { throw QuotaError.decoding("Invalid dashboard history") }
        return try QuotaService.cursorUsageEvents(Data(text.utf8))
    }

    private func finish(_ result: Result<Data, Error>) {
        guard let pending = continuation else { return }
        continuation = nil
        timeout?.cancel()
        timeout = nil
        webView.navigationDelegate = nil
        webView.stopLoading()
        pending.resume(with: result)
    }

    func webView(_ webView: WKWebView, decidePolicyFor response: WKNavigationResponse,
                 decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void) {
        guard response.isForMainFrame, let http = response.response as? HTTPURLResponse else {
            decisionHandler(.cancel)
            finish(.failure(QuotaError.decoding("Invalid dashboard response")))
            return
        }
        let error = Self.responseError(http, endpoint: endpoint)
        if let error {
            decisionHandler(.cancel)
            finish(.failure(error))
        } else {
            decisionHandler(.allow)
        }
    }

    static func responseError(_ http: HTTPURLResponse, endpoint: URL) -> Error? {
        guard let url = http.url else { return QuotaError.network("Missing dashboard URL") }
        if url != endpoint {
            let login = url.scheme == "https" && (url.port == nil || url.port == 443) && (
                ["authenticator.cursor.sh", "authenticate.cursor.sh"].contains(url.host) ||
                (url.host == "cursor.com" && ["/login", "/api/auth/login"].contains(url.path)))
            return login ? CredentialError.protectedToken : QuotaError.network("Unexpected dashboard redirect")
        }
        if http.statusCode == 401 { return CredentialError.protectedToken }
        guard (200..<300).contains(http.statusCode) else { return QuotaError.network("Cursor dashboard HTTP \(http.statusCode)") }
        guard http.mimeType == "application/json" else { return QuotaError.decoding("Expected dashboard JSON") }
        return nil
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard webView.url == endpoint else { return finish(.failure(QuotaError.network("Unexpected dashboard redirect"))) }
        webView.evaluateJavaScript("document.body.textContent", in: nil, in: .defaultClient) { result in
            switch result {
            case .success(let body as String): self.finish(.success(Data(body.utf8)))
            default: self.finish(.failure(QuotaError.decoding("Could not read Cursor usage summary")))
            }
        }
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        finish(.failure(error))
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        finish(.failure(error))
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        finish(.failure(QuotaError.network("Dashboard connection interrupted")))
    }
}
