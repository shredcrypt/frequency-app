import SwiftUI
import WebKit

/// Sign in on the service's real website in a throwaway, private browser window. When you're in,
/// Frequency keeps only the session cookies (in its encrypted database) and the window is destroyed.
struct CookieLoginSheet: View {
    @Environment(AppModel.self) private var model
    let network: String
    @Binding var isPresented: Bool
    @State private var status = "Sign in as you normally would. Frequency never sees your password."
    @State private var busy = false
    @State private var work = false

    private var start: URL {
        switch network {
        case "linkedin": return URL(string: "https://www.linkedin.com/login")!
        default: return URL(string: "https://www.facebook.com/login")!
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                NetworkBadge(network: network, size: 22)
                Text("Sign in to \(Networks.name(network))").font(.app(15, weight: .semibold))
                Spacer()
                Toggle("Work account", isOn: $work).toggleStyle(.checkbox)
                Button("Cancel") { isPresented = false }
            }
            .padding(12)
            Divider()
            LoginWebView(start: start, network: network) { cookies in finish(cookies) }
            Divider()
            HStack {
                if busy { ProgressView().controlSize(.small) }
                Text(status).font(.app(11)).foregroundStyle(.secondary)
                Spacer()
            }
            .padding(10)
        }
        .frame(width: 520, height: 680)
    }

    private func finish(_ cookies: String) {
        guard !busy else { return }
        busy = true
        status = "Signed in — connecting…"
        Task {
            do {
                try await model.core.call("cookie.login", ["network": network, "cookies": cookies, "user_agent": SafariIdentity.userAgent,
                                                           "space": work ? "work" : "personal"])
                model.reloadAll()
                isPresented = false
            } catch {
                busy = false
                status = error.localizedDescription
            }
        }
    }
}

struct LoginWebView: NSViewRepresentable {
    let start: URL
    let network: String
    let onSignedIn: (String) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(network: network, onSignedIn: onSignedIn) }

    func makeNSView(context: Context) -> WKWebView {
        let cfg = WKWebViewConfiguration()
        cfg.websiteDataStore = .nonPersistent() // nothing left behind after the window closes
        let wv = FrequencyWebView(frame: .zero, configuration: cfg)
        WebZoom.configure(wv, key: nil) // a sign-in page can be pinched while it is open
        wv.customUserAgent = SafariIdentity.userAgent
        wv.navigationDelegate = context.coordinator
        wv.uiDelegate = PopupWindows.shared // "Sign in with Google/Apple" pop-ups
        wv.load(URLRequest(url: start))
        return wv
    }

    func updateNSView(_ nsView: WKWebView, context: Context) {}

    final class Coordinator: NSObject, WKNavigationDelegate {
        let network: String
        let onSignedIn: (String) -> Void
        var done = false
        init(network: String, onSignedIn: @escaping (String) -> Void) { self.network = network; self.onSignedIn = onSignedIn }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            guard !done, let url = webView.url else { return }
            let path = url.path
            let signedIn: Bool
            switch network {
            case "linkedin": signedIn = path.hasPrefix("/feed") || path.hasPrefix("/messaging") || path.hasPrefix("/in/")
            default: signedIn = !path.contains("login") && !path.contains("checkpoint") && !path.contains("two_step") && !path.contains("recover")
            }
            guard signedIn else { return }
            webView.configuration.websiteDataStore.httpCookieStore.getAllCookies { [weak self] cookies in
                guard let self, !self.done else { return }
                let domain = self.network == "linkedin" ? "linkedin.com" : "facebook.com"
                let header = cookies.filter { $0.domain.hasSuffix(domain) }.map { "\($0.name)=\($0.value)" }.joined(separator: "; ")
                guard header.contains(self.network == "linkedin" ? "li_at=" : "c_user=") else { return }
                self.done = true
                DispatchQueue.main.async { self.onSignedIn(header) }
            }
        }
    }
}
