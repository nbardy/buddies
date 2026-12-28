import BuddiesCore
import SwiftUI
import WebKit

/// Modal sheet hosting an authenticated `WKWebView` for long-tail desktop/admin surfaces
/// such as the Buddy memory editor, schedules, team permissions, and expeditions.
public struct WebFallbackSheet: View {
    public let title: String
    public let url: URL
    public let authToken: String?
    public let sessionCookie: String?

    @Environment(\.buddiesTheme) private var theme
    @Environment(\.dismiss) private var dismiss
    @StateObject private var controller = WebFallbackController()

    public init(
        title: String,
        url: URL,
        authToken: String? = nil,
        sessionCookie: String? = nil
    ) {
        self.title = title
        self.url = url
        self.authToken = authToken
        self.sessionCookie = sessionCookie
    }

    public var body: some View {
        NavigationStack {
            ZStack(alignment: .top) {
                WebFallbackContainer(
                    url: url,
                    authToken: authToken,
                    sessionCookie: sessionCookie,
                    controller: controller
                )
                .ignoresSafeArea(edges: .bottom)

                if controller.isLoading && controller.progress < 1.0 {
                    ProgressView(value: max(0.05, controller.progress))
                        .progressViewStyle(.linear)
                        .tint(theme.primary)
                }

                if let errorMessage = controller.errorMessage {
                    errorOverlay(message: errorMessage)
                }
            }
            .buddiesPane(.center)
            .navigationTitle(title)
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItemGroup(placement: .topBarLeading) {
                    Button {
                        controller.goBack()
                    } label: {
                        Image(systemName: "chevron.backward")
                    }
                    .disabled(!controller.canGoBack)
                    .accessibilityLabel("Back")

                    Button {
                        controller.reload()
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .accessibilityLabel("Reload")
                }

                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") {
                        dismiss()
                    }
                    .fontWeight(.semibold)
                }
            }
            #else
            .toolbar {
                ToolbarItemGroup(placement: .navigation) {
                    Button {
                        controller.goBack()
                    } label: {
                        Image(systemName: "chevron.backward")
                    }
                    .disabled(!controller.canGoBack)
                    .help("Back")

                    Button {
                        controller.goForward()
                    } label: {
                        Image(systemName: "chevron.forward")
                    }
                    .disabled(!controller.canGoForward)
                    .help("Forward")

                    Button {
                        controller.reload()
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .help("Reload")
                }

                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") {
                        dismiss()
                    }
                }
            }
            .frame(minWidth: 720, minHeight: 560)
            #endif
        }
        .environment(\.buddiesTheme, theme)
        .preferredColorScheme(theme.colorScheme)
        .tint(theme.primary)
    }

    private func errorOverlay(message: String) -> some View {
        VStack(spacing: 14) {
            Image(systemName: "wifi.exclamationmark")
                .font(.system(size: 36))
                .foregroundStyle(theme.textMuted)
            Text("Couldn't Load Page")
                .font(.headline)
                .foregroundStyle(theme.textBright)
            Text(message)
                .font(.subheadline)
                .foregroundStyle(theme.textSecondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 320)
            Button {
                controller.reload()
            } label: {
                Label("Retry", systemImage: "arrow.clockwise")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(theme.textOnAccent)
                    .padding(.horizontal, 18)
                    .padding(.vertical, 10)
                    .background(theme.primary, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            }
            .buttonStyle(.plain)
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(overlayBackground)
    }

    private var overlayBackground: Color {
        theme.paneCenter
    }
}

// MARK: - Controller & Cross-Platform WKWebView Wrapper

@MainActor
private final class WebFallbackController: ObservableObject {
    @Published var isLoading: Bool = true
    @Published var progress: Double = 0
    @Published var canGoBack: Bool = false
    @Published var canGoForward: Bool = false
    @Published var errorMessage: String?

    weak var webView: WKWebView?
    private var initialRequest: URLRequest?

    func configure(initialRequest: URLRequest) {
        self.initialRequest = initialRequest
    }

    func goBack() {
        webView?.goBack()
    }

    func goForward() {
        webView?.goForward()
    }

    func reload() {
        errorMessage = nil
        guard let webView else { return }
        if webView.url == nil, let initialRequest {
            webView.load(initialRequest)
        } else {
            webView.reload()
        }
    }

    func syncNavigationState(from webView: WKWebView) {
        canGoBack = webView.canGoBack
        canGoForward = webView.canGoForward
    }
}

#if os(iOS)
private struct WebFallbackContainer: UIViewRepresentable {
    let url: URL
    let authToken: String?
    let sessionCookie: String?
    let controller: WebFallbackController

    func makeCoordinator() -> WebFallbackCoordinator {
        WebFallbackCoordinator(
            originScheme: url.scheme?.lowercased(),
            originHost: url.host?.lowercased(),
            originPort: url.port,
            authToken: authToken,
            controller: controller
        )
    }

    func makeUIView(context: Context) -> WKWebView {
        let webView = WebFallbackFactory.makeWebView(coordinator: context.coordinator)
        controller.webView = webView
        context.coordinator.observe(webView)
        context.coordinator.loadAuthenticated(
            url: url,
            authToken: authToken,
            sessionCookie: sessionCookie,
            into: webView
        )
        return webView
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {
        // Initial authenticated load runs once in `makeUIView`.
    }
}
#elseif os(macOS)
private struct WebFallbackContainer: NSViewRepresentable {
    let url: URL
    let authToken: String?
    let sessionCookie: String?
    let controller: WebFallbackController

    func makeCoordinator() -> WebFallbackCoordinator {
        WebFallbackCoordinator(
            originScheme: url.scheme?.lowercased(),
            originHost: url.host?.lowercased(),
            originPort: url.port,
            authToken: authToken,
            controller: controller
        )
    }

    func makeNSView(context: Context) -> WKWebView {
        let webView = WebFallbackFactory.makeWebView(coordinator: context.coordinator)
        controller.webView = webView
        context.coordinator.observe(webView)
        context.coordinator.loadAuthenticated(
            url: url,
            authToken: authToken,
            sessionCookie: sessionCookie,
            into: webView
        )
        return webView
    }

    func updateNSView(_ nsView: WKWebView, context: Context) {
        // Initial authenticated load runs once in `makeNSView`.
    }
}
#endif

@MainActor
private enum WebFallbackFactory {
    static func makeWebView(coordinator: WebFallbackCoordinator) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        // Use a non-persistent store so cookies injected for one server never leak to another.
        configuration.websiteDataStore = .nonPersistent()
        configuration.defaultWebpagePreferences.allowsContentJavaScript = true

        let webView = WKWebView(frame: .zero, configuration: configuration)
        webView.navigationDelegate = coordinator
        webView.uiDelegate = coordinator
        webView.allowsBackForwardNavigationGestures = true
        return webView
    }

    static func makeAuthenticatedCookie(
        for url: URL,
        rawCookie: String?,
        fallbackToken: String?
    ) -> HTTPCookie? {
        guard let host = url.host, !host.isEmpty else { return nil }

        let cookieName = PairingClient.sessionCookieName
        let cookieValue: String?

        if let rawCookie = rawCookie?.trimmingCharacters(in: .whitespacesAndNewlines), !rawCookie.isEmpty {
            let prefix = "\(cookieName)="
            if let range = rawCookie.range(of: prefix) {
                let tail = rawCookie[range.upperBound...]
                let firstSegment = tail.split(separator: ";").first.map(String.init) ?? ""
                cookieValue = firstSegment.trimmingCharacters(in: .whitespaces)
            } else if !rawCookie.contains("=") {
                cookieValue = rawCookie
            } else {
                cookieValue = nil
            }
        } else if let token = fallbackToken?.trimmingCharacters(in: .whitespacesAndNewlines), !token.isEmpty {
            let allowed = CharacterSet.urlQueryAllowed.subtracting(CharacterSet(charactersIn: ";,= "))
            cookieValue = token.addingPercentEncoding(withAllowedCharacters: allowed) ?? token
        } else {
            cookieValue = nil
        }

        guard let value = cookieValue, !value.isEmpty else { return nil }

        var properties: [HTTPCookiePropertyKey: Any] = [
            .name: cookieName,
            .value: value,
            .domain: host,
            .path: "/",
        ]
        if url.scheme?.lowercased() == "https" {
            properties[.secure] = "TRUE"
        }
        return HTTPCookie(properties: properties)
    }

    static func makeAuthenticatedRequest(url: URL, authToken: String?) -> URLRequest {
        var request = URLRequest(url: url)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        if let token = authToken?.trimmingCharacters(in: .whitespacesAndNewlines), !token.isEmpty {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        return request
    }
}

@MainActor
private final class WebFallbackCoordinator: NSObject, WKNavigationDelegate, WKUIDelegate {
    private let originScheme: String?
    private let originHost: String?
    private let originPort: Int?
    private let authToken: String?
    private let controller: WebFallbackController
    private var progressObservation: NSKeyValueObservation?
    private var hasStartedLoad = false
    private var hasInjectedCookie = false

    init(
        originScheme: String?,
        originHost: String?,
        originPort: Int?,
        authToken: String?,
        controller: WebFallbackController
    ) {
        self.originScheme = originScheme
        self.originHost = originHost
        self.originPort = originPort
        self.authToken = authToken
        self.controller = controller
    }

    func observe(_ webView: WKWebView) {
        progressObservation = webView.observe(\.estimatedProgress, options: [.new]) { [weak self] _, change in
            guard let progress = change.newValue else { return }
            Task { @MainActor [weak self] in
                self?.controller.progress = progress
            }
        }
    }

    func loadAuthenticated(
        url: URL,
        authToken: String?,
        sessionCookie: String?,
        into webView: WKWebView
    ) {
        guard !hasStartedLoad else { return }
        hasStartedLoad = true

        let request = WebFallbackFactory.makeAuthenticatedRequest(url: url, authToken: authToken)
        controller.configure(initialRequest: request)
        controller.isLoading = true
        controller.errorMessage = nil

        if let cookie = WebFallbackFactory.makeAuthenticatedCookie(
            for: url,
            rawCookie: sessionCookie,
            fallbackToken: authToken
        ) {
            hasInjectedCookie = true
            let cookieStore = webView.configuration.websiteDataStore.httpCookieStore
            Task { @MainActor [weak webView] in
                await cookieStore.setCookie(cookie)
                guard !Task.isCancelled else { return }
                webView?.load(request)
            }
        } else {
            webView.load(request)
        }
    }

    private func isSameOrigin(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(),
              let originScheme,
              scheme == originScheme,
              let host = url.host?.lowercased(),
              let originHost,
              host == originHost else {
            return false
        }
        let targetPort = url.port ?? (scheme == "https" ? 443 : 80)
        let basePort = originPort ?? (originScheme == "https" ? 443 : 80)
        return targetPort == basePort
    }

    private func isAllowedWebScheme(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased() else { return false }
        return scheme == "http" || scheme == "https"
    }

    // MARK: - WKNavigationDelegate

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        controller.isLoading = true
        controller.errorMessage = nil
        controller.syncNavigationState(from: webView)
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        controller.isLoading = false
        controller.progress = 1.0
        controller.syncNavigationState(from: webView)
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: any Error) {
        handleNavigationError(error, in: webView)
    }

    func webView(
        _ webView: WKWebView,
        didFailProvisionalNavigation navigation: WKNavigation!,
        withError error: any Error
    ) {
        handleNavigationError(error, in: webView)
    }

    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction
    ) async -> WKNavigationActionPolicy {
        guard let targetURL = navigationAction.request.url else {
            return .allow
        }

        // When a session cookie is already installed, rely on it for subsequent navigations so
        // cancelling/reloading doesn't wipe WKWebView's forward history. Otherwise inject
        // Authorization on top-level same-origin GET navigations only.
        let method = navigationAction.request.httpMethod?.uppercased()
        if !hasInjectedCookie,
           let token = authToken?.trimmingCharacters(in: .whitespacesAndNewlines),
           !token.isEmpty,
           navigationAction.targetFrame?.isMainFrame == true,
           (method == nil || method == "GET"),
           isSameOrigin(targetURL),
           navigationAction.request.value(forHTTPHeaderField: "Authorization") == nil {
            var authorizedRequest = navigationAction.request
            authorizedRequest.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            webView.load(authorizedRequest)
            return .cancel
        }

        return .allow
    }

    // MARK: - WKUIDelegate

    func webView(
        _ webView: WKWebView,
        createWebViewWith configuration: WKWebViewConfiguration,
        for navigationAction: WKNavigationAction,
        windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
        // Open target="_blank" http/https links in place; reject file:/javascript: schemes.
        if navigationAction.targetFrame == nil,
           let url = navigationAction.request.url,
           isAllowedWebScheme(url) {
            if isSameOrigin(url) {
                let request = WebFallbackFactory.makeAuthenticatedRequest(url: url, authToken: authToken)
                webView.load(request)
            } else {
                webView.load(navigationAction.request)
            }
        }
        return nil
    }

    private func handleNavigationError(_ error: any Error, in webView: WKWebView) {
        let nsError = error as NSError
        // Ignore cancelled navigations triggered by header injection or rapid link taps.
        if nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled {
            return
        }
        controller.isLoading = false
        controller.errorMessage = error.localizedDescription
        controller.syncNavigationState(from: webView)
    }
}
