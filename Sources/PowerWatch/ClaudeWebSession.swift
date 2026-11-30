import AppKit
import WebKit
#if SWIFT_PACKAGE
import PowerWatchCore
#endif

@MainActor final class ClaudeWebSession: NSObject, WKNavigationDelegate, NSWindowDelegate {
    static let enabledKey = "ai.powerwatch.claudeWebEnabled"
    static let usageURL = URL(string: "https://claude.ai/settings/usage")!
    private static let storeID = UUID(uuidString: "656BD286-1CAC-4E7E-A833-2554133F0C02")!
    private var webView: WKWebView?
    private var window: NSWindow?
    private var disconnecting = false
    var onUsagePage: (() -> Void)?

    func open() {
        guard !disconnecting else { return }
        let view = usageView()
        if window == nil {
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 720),
                                  styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
            window.title = "Claude · claude.ai"
            window.contentView = view
            window.isReleasedWhenClosed = false
            window.delegate = self
            window.center()
            self.window = window
        }
        if !view.isLoading && !isUsagePage(view.url) { view.load(URLRequest(url: Self.usageURL)) }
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
        let store = WKWebsiteDataStore(forIdentifier: Self.storeID)
        await store.removeData(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(), modifiedSince: .distantPast)
    }

    func usage() async -> Result<Data, ProviderFetchError>? {
        guard !disconnecting, UserDefaults.standard.bool(forKey: Self.enabledKey) else { return nil }
        let view = usageView()
        // Allow a restored session to load its usage page on the first refresh after launch.
        for _ in 0..<30 {
            guard view.isLoading, !Task.isCancelled else { break }
            try? await Task.sleep(for: .milliseconds(250))
        }
        guard webView === view, !disconnecting else { return nil }
        guard isUsagePage(view.url) else { return .failure(Self.signInError) }
        do {
            let result = try await view.callAsyncJavaScript(Self.readUsage, arguments: [:], in: nil, contentWorld: .defaultClient)
            guard webView === view, !disconnecting else { return nil }
            guard let payload = result as? [String: Any] else { return .failure(Self.serviceError) }
            if let body = payload["body"] as? String { return .success(Data(body.utf8)) }
            switch payload["issue"] as? String {
            case "signin": return .failure(Self.signInError)
            case "organization":
                return .failure(ProviderFetchError(status: 0, message: "Select your Claude account in the Claude window and refresh."))
            default: return .failure(Self.serviceError)
            }
        } catch {
            return .failure(Self.serviceError)
        }
    }

    private func usageView() -> WKWebView {
        if let webView { return webView }
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = WKWebsiteDataStore(forIdentifier: Self.storeID)
        let view = WKWebView(frame: .zero, configuration: configuration)
        view.navigationDelegate = self
        view.load(URLRequest(url: Self.usageURL))
        webView = view
        return view
    }

    private func isUsagePage(_ url: URL?) -> Bool {
        url?.scheme == "https" && url?.host == Self.usageURL.host && url?.path == Self.usageURL.path
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        if isUsagePage(webView.url) {
            onUsagePage?()
        } else if webView.url?.host == Self.usageURL.host, webView.url?.path == "/new" {
            webView.load(URLRequest(url: Self.usageURL))
        }
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        guard action.targetFrame?.isMainFrame != false else { decisionHandler(.allow); return }
        guard let url = action.request.url, url.scheme == "https",
              ["claude.ai", "accounts.google.com"].contains(url.host ?? "") else {
            decisionHandler(.cancel)
            if action.navigationType == .linkActivated, let url = action.request.url, url.scheme == "https" {
                NSWorkspace.shared.open(url)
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

    private static let signInError = ProviderFetchError(status: 401, message: "Sign in in the Claude window to see your subscription usage.")
    private static let serviceError = ProviderFetchError(status: 0, message: "Could not load Claude usage. Open the Claude window to check your session, then refresh.")

    // Run in Claude’s origin. The isolated WebKit store supplies its own cookies.
    private static let readUsage = #"""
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
