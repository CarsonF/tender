import SwiftUI
import WebKit

/// Frigate's own web interface inside the app. The app's login cookie is copied into the web
/// view first, so a server with a password opens already signed in (Safari keeps its own cookies).
struct WebInterfaceView: View {
    let url: URL
    let title: String
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL

    var body: some View {
        NavigationStack {
            WebView(url: url)
                .ignoresSafeArea(edges: .bottom)
                .navigationTitle(title)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Done") { closePresented(dismiss) }.confirmingBarButton()
                    }
                    ToolbarItem(placement: .primaryAction) {
                        Button { openURL(url) } label: { Image(systemName: "safari") }
                            .accessibilityLabel("Open in Safari")
                            .plainBarButton()
                    }
                }
        }
    }
}

private struct WebView: UIViewRepresentable {
    let url: URL

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.allowsInlineMediaPlayback = true
        config.mediaTypesRequiringUserActionForPlayback = []
        let web = WKWebView(frame: .zero, configuration: config)
        web.navigationDelegate = context.coordinator
        web.isOpaque = false
        web.backgroundColor = UIColor(Theme.background)
        web.allowsBackForwardNavigationGestures = true
        let cookies = (HTTPCookieStorage.shared.cookies ?? []).filter { cookie in
            guard let host = url.host else { return false }
            let domain = cookie.domain.hasPrefix(".") ? String(cookie.domain.dropFirst()) : cookie.domain
            return host == domain || host.hasSuffix("." + domain)
        }
        let store = config.websiteDataStore.httpCookieStore
        Task { @MainActor in
            for cookie in cookies { await store.setCookie(cookie) }
            // Extra headers and OAuth Bearer token for a proxy in front of the server go with the
            // page itself; a web view cannot add them to what the page loads afterwards.
            var req = ProxyHeaders.applied(URLRequest(url: url))
            if let token = try? await OAuthAuth.validToken(for: url) {
                req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            }
            web.load(req)
        }
        return web
    }

    func updateUIView(_ web: WKWebView, context: Context) {}

    func makeCoordinator() -> Coordinator { Coordinator() }

    final class Coordinator: NSObject, WKNavigationDelegate {
        /// A proxy in front of the server that asks for a client certificate.
        func webView(_ webView: WKWebView, respondTo challenge: URLAuthenticationChallenge) async -> (URLSession.AuthChallengeDisposition, URLCredential?) {
            ClientCertificate.answer(challenge)
        }
    }
}
