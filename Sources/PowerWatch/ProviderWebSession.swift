import AppKit
import WebKit
#if SWIFT_PACKAGE
import PowerWatchCore
#endif

@MainActor final class ProviderWebSession: NSObject, WKNavigationDelegate, NSWindowDelegate {
    enum Provider {
        case claude, cursor

        var enabledKey: String { self == .claude ? "ai.powerwatch.claudeWebEnabled" : "ai.powerwatch.cursorWebEnabled" }
        var name: String { self == .claude ? "Claude" : "Cursor" }
        var usageURL: URL { URL(string: self == .claude ? "https://claude.ai/settings/usage" : "https://cursor.com/dashboard/usage")! }
        var storeID: UUID {
            UUID(uuidString: self == .claude ? "656BD286-1CAC-4E7E-A833-2554133F0C02" : "A22390C8-45A1-4F42-AD56-D030A6E97010")!
        }
        var signInHosts: Set<String> {
            switch self {
            case .claude: ["claude.ai", "accounts.google.com"]
            case .cursor: [
                "cursor.com", "www.cursor.com", "api.workos.com", "authenticate.cursor.sh", "authenticator.cursor.sh",
                "accounts.google.com", "github.com", "login.microsoftonline.com", "x.com", "twitter.com"
            ]
            }
        }
    }

    private let provider: Provider
    private var webView: WKWebView?
    private var window: NSWindow?
    private var disconnecting = false
    var onUsagePage: (() -> Void)?

    init(_ provider: Provider) { self.provider = provider }

    func open() {
        guard !disconnecting else { return }
        let view = usageView()
        if window == nil {
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 720),
                                  styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
            window.title = provider.name + " · " + (view.url?.host ?? provider.usageURL.host ?? "")
            window.contentView = view
            window.isReleasedWhenClosed = false
            window.delegate = self
            window.center()
            self.window = window
        }
        if !view.isLoading && !isUsagePage(view.url) { view.load(URLRequest(url: provider.usageURL)) }
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }

    func disconnect() async {
        disconnecting = true
        defer { disconnecting = false }
        window?.delegate = nil
        window?.close()
        window = nil
        webView?.stopLoading()
        webView = nil
        let store = WKWebsiteDataStore(forIdentifier: provider.storeID)
        await store.removeData(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(), modifiedSince: .distantPast)
    }

    private func loadedView() async -> WKWebView? {
        guard !disconnecting, UserDefaults.standard.bool(forKey: provider.enabledKey) else { return nil }
        let view = usageView()
        // Allow a restored session to load its usage page on the first refresh after launch.
        for _ in 0..<30 {
            guard view.isLoading, !Task.isCancelled else { break }
            try? await Task.sleep(for: .milliseconds(250))
        }
        guard webView === view, !disconnecting else { return nil }
        return view
    }

    func claudeUsage() async -> Result<Data, ProviderFetchError>? {
        guard let view = await loadedView() else { return nil }
        guard isUsagePage(view.url) else { return .failure(signInError) }
        do {
            let result = try await view.callAsyncJavaScript(Self.readClaudeUsage, arguments: [:], in: nil, contentWorld: .defaultClient)
            guard webView === view, !disconnecting else { return nil }
            guard let payload = result as? [String: Any] else { return .failure(serviceError) }
            if let body = payload["body"] as? String { return .success(Data(body.utf8)) }
            switch payload["issue"] as? String {
            case "signin": return .failure(signInError)
            case "organization":
                return .failure(ProviderFetchError(status: 0, message: "Select your Claude account in the Claude window and refresh."))
            default: return .failure(serviceError)
            }
        } catch {
            return .failure(serviceError)
        }
    }

    func cursorUsage(_ request: URLRequest) async -> Result<Data, ProviderFetchError> {
        guard provider == .cursor, let url = request.url, url.scheme == "https", url.host == "cursor.com",
              let method = request.httpMethod,
              let expectedMethod = Self.cursorPaths[url.path], method == expectedMethod,
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return .failure(serviceError) }
        guard let view = await loadedView(), isUsagePage(view.url) else { return .failure(signInError) }
        let path = components.percentEncodedPath + (components.percentEncodedQuery.map { "?" + $0 } ?? "")
        let body = request.httpBody.map { String(decoding: $0, as: UTF8.self) } ?? "{}"
        do {
            let result = try await view.callAsyncJavaScript(Self.readCursorUsage, arguments: ["path": path, "method": method, "body": body], in: nil, contentWorld: .defaultClient)
            guard webView === view, !disconnecting else { return .failure(signInError) }
            guard let payload = result as? [String: Any], let status = payload["status"] as? Int else { return .failure(serviceError) }
            if status == 401 || status == 403 { return .failure(signInError) }
            if (200..<300).contains(status), let body = payload["body"] as? String { return .success(Data(body.utf8)) }
            return .failure(ProviderFetchError(status: status, message: serviceError.message))
        } catch {
            return .failure(serviceError)
        }
    }

    private func usageView() -> WKWebView {
        if let webView { return webView }
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = WKWebsiteDataStore(forIdentifier: provider.storeID)
        let view = WKWebView(frame: .zero, configuration: configuration)
        view.navigationDelegate = self
        view.load(URLRequest(url: provider.usageURL))
        webView = view
        return view
    }

    private func isUsagePage(_ url: URL?) -> Bool {
        guard let url, url.scheme == "https" else { return false }
        if provider == .cursor {
            return ["cursor.com", "www.cursor.com"].contains(url.host ?? "") && (url.path == "/dashboard" || url.path.hasPrefix("/dashboard/"))
        }
        return url.host == provider.usageURL.host && url.path == provider.usageURL.path
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        window?.title = provider.name + " · " + (webView.url?.host ?? provider.usageURL.host ?? "")
        window?.subtitle = ""
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        guard (error as NSError).code != NSURLErrorCancelled else { return }
        window?.subtitle = "Couldn’t load sign-in. Close this window and try again."
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        if isUsagePage(webView.url) {
            onUsagePage?()
        } else if provider == .claude, webView.url?.host == provider.usageURL.host, webView.url?.path == "/new" {
            webView.load(URLRequest(url: provider.usageURL))
        }
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        guard action.targetFrame?.isMainFrame != false else { decisionHandler(.allow); return }
        guard let url = action.request.url, url.scheme == "https",
              provider.signInHosts.contains(url.host ?? "") else {
            decisionHandler(.cancel)
            if action.navigationType == .linkActivated, let url = action.request.url, url.scheme == "https" {
                NSWorkspace.shared.open(url)
            } else if action.request.url?.scheme == "https" {
                window?.subtitle = "Sign-in redirected to an unexpected website."
            }
            return
        }
        if action.targetFrame == nil {
            decisionHandler(.cancel)
            webView.load(action.request)
        } else {
            decisionHandler(.allow)
        }
    }

    func windowWillClose(_ notification: Notification) { onUsagePage?() }

    private var signInError: ProviderFetchError {
        ProviderFetchError(status: 401, message: "Sign in in the \(provider.name) window to see your usage.")
    }
    private var serviceError: ProviderFetchError {
        ProviderFetchError(status: 0, message: "Could not load \(provider.name) usage. Open its sign-in window to check the session, then refresh.")
    }

    private static let cursorPaths = [
        "/api/dashboard/get-current-period-usage": "POST", "/api/dashboard/get-plan-info": "POST",
        "/api/usage-summary": "GET", "/api/dashboard/get-sand-usage-status": "POST",
        "/api/dashboard/v2/query-billing-items": "GET", "/api/dashboard/get-filtered-usage-events": "POST"
    ]

    // The browser attaches its own session cookies to read-only, same-origin dashboard requests.
    private static let readCursorUsage = #"""
        if (!["https://cursor.com", "https://www.cursor.com"].includes(location.origin)) return { status: 401 };
        const options = {
            method, credentials: "same-origin", redirect: "manual", cache: "no-store",
            headers: { Accept: "application/json" }, signal: AbortSignal.timeout(8000)
        };
        if (method === "POST") {
            options.body = body;
            options.headers["Content-Type"] = "application/json";
        }
        const response = await fetch(path, options);
        if (response.type === "opaqueredirect") return { status: 401 };
        if (!response.ok) return { status: response.status };
        return { status: response.status, body: JSON.stringify(await response.json()) };
        """#

    // Run in Claude’s origin. The isolated WebKit store supplies its own cookies.
    private static let readClaudeUsage = #"""
        if (location.origin !== "https://claude.ai") return { issue: "signin" };
        const options = {
            credentials: "same-origin", redirect: "error", cache: "no-store",
            headers: { Accept: "application/json" }, signal: AbortSignal.timeout(8000)
        };
        const validID = id => typeof id === "string" && /^[a-f0-9-]{36}$/i.test(id);
        let org = document.cookie.match(/(?:^|;\s*)lastActiveOrg=([a-f0-9-]{36})(?:;|$)/i)?.[1];
        if (!validID(org)) {
            const response = await fetch("/api/organizations", options);
            if (response.status === 401) return { issue: "signin" };
            if (!response.ok) return { issue: "service" };
            const organizations = await response.json();
            if (!Array.isArray(organizations) || organizations.length !== 1)
                return { issue: "organization" };
            org = organizations[0]?.uuid;
            if (!validID(org)) return { issue: "organization" };
        }
        const response = await fetch("/api/organizations/" + org + "/usage", options);
        if (response.status === 401) return { issue: "signin" };
        if (response.status === 404) return { issue: "organization" };
        if (!response.ok) return { issue: "service" };
        return { body: JSON.stringify(await response.json()) };
        """#
}
