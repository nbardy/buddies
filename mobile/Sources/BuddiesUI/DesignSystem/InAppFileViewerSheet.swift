import BuddiesCore
import BuddiesWire
import SwiftUI

#if canImport(PDFKit)
import PDFKit
#endif

#if canImport(WebKit)
import WebKit
#endif

/// Native in-app viewer for local server files served by `/api/files?path=`:
/// - `.md` rendered natively with `MarkdownContentView`
/// - `.pdf` rendered with `PDFKit` (`PDFView`) when available
/// - `.html` rendered in a sandboxed, opaque-origin `WKWebView` (with source toggle)
/// - Source / text / JSON files in a scrollable monospaced viewer with Copy & ShareLink
public struct InAppFileViewerSheet: View {
    private enum FileKind: Equatable {
        case markdown
        case pdf
        case html
        case codeOrText
    }

    private enum LoadState {
        case loading
        case loaded(Data)
        case failed(String)
    }

    private let path: String
    private let url: URL?
    private let authToken: String?
    private let sessionCookie: String?
    private let connection: AppConnectionStore

    @Environment(\.buddiesTheme) private var theme
    @Environment(\.dismiss) private var dismiss

    @State private var loadState: LoadState = .loading
    @State private var shareFileURL: URL?
    @State private var showHTMLSource = false
    @State private var copiedFeedback = false
    @State private var showWebFallback = false
    @State private var reloadToken = 0

    public init(
        path: String,
        url: URL?,
        authToken: String?,
        sessionCookie: String?,
        connection: AppConnectionStore
    ) {
        self.path = path
        self.url = url
        self.authToken = authToken
        self.sessionCookie = sessionCookie
        self.connection = connection
    }

    private var fileName: String {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        let last = (trimmed as NSString).lastPathComponent
        return last.isEmpty ? "File" : last
    }

    private var fileKind: FileKind {
        let ext = (fileName as NSString).pathExtension.lowercased()
        switch ext {
        case "md", "markdown", "mdx":
            return .markdown
        case "pdf":
            return .pdf
        case "html", "htm":
            return .html
        default:
            return .codeOrText
        }
    }

    private var resolvedRequestURL: URL? {
        if let baseURL = connection.activeProfile?.baseURL,
           var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) {
            components.path = "/api/files"
            components.queryItems = [URLQueryItem(name: "path", value: path)]
            if let built = components.url {
                return built
            }
        }
        return url
    }

    private var effectiveAuthToken: String? {
        let candidate = authToken?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let candidate, !candidate.isEmpty { return candidate }
        let profileToken = connection.activeProfile?.token?.trimmingCharacters(in: .whitespacesAndNewlines)
        return profileToken?.isEmpty == false ? profileToken : nil
    }

    private var effectiveSessionCookie: String? {
        let candidate = sessionCookie?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let candidate, !candidate.isEmpty { return candidate }
        let profileCookie = connection.activeProfile?.cookieHeader?.trimmingCharacters(in: .whitespacesAndNewlines)
        return profileCookie?.isEmpty == false ? profileCookie : nil
    }

    private var loadedText: String? {
        guard case .loaded(let data) = loadState, fileKind != .pdf else { return nil }
        return String(data: data, encoding: .utf8)
    }

    public var body: some View {
        NavigationStack {
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .buddiesPane(.center)
                .navigationTitle(fileName)
                #if os(iOS)
                .navigationBarTitleDisplayMode(.inline)
                #endif
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Done") { dismiss() }
                    }

                    ToolbarItemGroup(placement: .primaryAction) {
                        if fileKind == .html, loadedText != nil {
                            Button {
                                showHTMLSource.toggle()
                            } label: {
                                Image(systemName: showHTMLSource ? "eye" : "chevron.left.forwardslash.chevron.right")
                            }
                            .accessibilityLabel(showHTMLSource ? "Show preview" : "Show source")
                        }

                        if let text = loadedText {
                            Button {
                                ClipboardHelper.copy(text)
                                Haptics.notification(.success)
                                copiedFeedback = true
                                Task { @MainActor in
                                    try? await Task.sleep(for: .seconds(1.5))
                                    copiedFeedback = false
                                }
                            } label: {
                                Image(systemName: copiedFeedback ? "checkmark" : "doc.on.doc")
                                    .foregroundStyle(copiedFeedback ? theme.success : theme.textSecondary)
                            }
                            .accessibilityLabel(copiedFeedback ? "Copied" : "Copy contents")
                        }

                        if let shareURL = shareFileURL {
                            ShareLink(item: shareURL) {
                                Image(systemName: "square.and.arrow.up")
                            }
                            .accessibilityLabel("Share \(fileName)")
                        } else if let remoteURL = resolvedRequestURL {
                            ShareLink(item: remoteURL) {
                                Image(systemName: "square.and.arrow.up")
                            }
                            .accessibilityLabel("Share link to \(fileName)")
                        }
                    }
                }
        }
        .environment(\.buddiesTheme, theme)
        .preferredColorScheme(theme.colorScheme)
        #if os(macOS)
        .frame(minWidth: 680, minHeight: 520)
        #endif
        .sheet(isPresented: $showWebFallback) {
            if let fallbackURL = url ?? resolvedRequestURL {
                WebFallbackSheet(
                    title: fileName,
                    url: fallbackURL,
                    authToken: effectiveAuthToken,
                    sessionCookie: effectiveSessionCookie
                )
            }
        }
        .task(id: "\(path)#\(reloadToken)") {
            await loadFile()
        }
        .onDisappear {
            cleanupTempFile()
        }
    }

    @ViewBuilder
    private var content: some View {
        switch loadState {
        case .loading:
            VStack(spacing: 12) {
                ProgressView()
                Text("Loading \(fileName)…")
                    .font(.subheadline)
                    .foregroundStyle(theme.textSecondary)
            }
            .padding()

        case .failed(let message):
            VStack(spacing: 14) {
                InlineErrorCard(message: message, retryTitle: "Retry") {
                    reloadToken += 1
                }
                if (url ?? resolvedRequestURL) != nil {
                    Button("Open in Web Viewer") {
                        showWebFallback = true
                    }
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(theme.primary)
                }
            }
            .padding()

        case .loaded(let data):
            loadedView(data: data)
        }
    }

    @ViewBuilder
    private func loadedView(data: Data) -> some View {
        switch fileKind {
        case .markdown:
            if let text = String(data: data, encoding: .utf8) {
                ScrollView {
                    MarkdownContentView(
                        text,
                        resolveMediaURL: { connection.mediaURL(for: $0) }
                    )
                    .padding(16)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            } else {
                binaryFallbackView(data: data)
            }

        case .pdf:
            #if canImport(PDFKit)
            PDFDocumentRepresentable(data: data)
                .ignoresSafeArea(edges: .bottom)
            #else
            binaryFallbackView(data: data, note: "PDF preview is unavailable on this platform.")
            #endif

        case .html:
            if let text = String(data: data, encoding: .utf8) {
                if showHTMLSource {
                    monospacedViewer(text)
                } else {
                    #if canImport(WebKit)
                    SandboxedHTMLWebView(html: text)
                        .ignoresSafeArea(edges: .bottom)
                    #else
                    monospacedViewer(text)
                    #endif
                }
            } else {
                binaryFallbackView(data: data)
            }

        case .codeOrText:
            if let text = String(data: data, encoding: .utf8) {
                monospacedViewer(text)
            } else {
                binaryFallbackView(data: data)
            }
        }
    }

    private func monospacedViewer(_ text: String) -> some View {
        ScrollView([.vertical, .horizontal]) {
            Text(text.isEmpty ? " " : text)
                .font(.system(size: 12.5, design: .monospaced))
                .foregroundStyle(theme.textEmphasis)
                .lineSpacing(2.5)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(16)
        }
    }

    private func binaryFallbackView(data: Data, note: String? = nil) -> some View {
        let formattedSize = ByteCountFormatter.string(fromByteCount: Int64(data.count), countStyle: .file)
        return VStack(spacing: 12) {
            Image(systemName: "doc.fill")
                .font(.system(size: 36))
                .foregroundStyle(theme.textMuted)
            Text(fileName)
                .font(.headline)
                .foregroundStyle(theme.textBright)
            Text(note ?? "Binary file (\(formattedSize)) cannot be previewed as text.")
                .font(.subheadline)
                .foregroundStyle(theme.textSecondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 320)
            if (url ?? resolvedRequestURL) != nil {
                Button("Open in Web Viewer") {
                    showWebFallback = true
                }
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(theme.primary)
            }
        }
        .padding(24)
    }

    // MARK: - Networking

    private func loadFile() async {
        loadState = .loading
        cleanupTempFile()

        guard let targetURL = resolvedRequestURL else {
            loadState = .failed("Not connected to a server, so \(fileName) can't be loaded.")
            return
        }

        var request = URLRequest(url: targetURL)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        if let token = effectiveAuthToken {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        if let cookie = effectiveSessionCookie {
            let formatted = cookie.contains("=") ? cookie : "\(PairingClient.sessionCookieName)=\(cookie)"
            request.setValue(formatted, forHTTPHeaderField: "Cookie")
        }

        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard !Task.isCancelled else { return }
            if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                loadState = .failed("Server returned HTTP \(http.statusCode) for \(fileName).")
                return
            }
            shareFileURL = writeTempShareFile(data: data)
            loadState = .loaded(data)
        } catch is CancellationError {
            return
        } catch {
            guard !Task.isCancelled else { return }
            loadState = .failed(error.localizedDescription)
        }
    }

    private func writeTempShareFile(data: Data) -> URL? {
        let safeName = fileName.replacingOccurrences(of: "/", with: "_")
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("buddies-file-viewer-\(UUID().uuidString)", isDirectory: true)
        let target = directory.appendingPathComponent(safeName)
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try data.write(to: target, options: .atomic)
            return target
        } catch {
            return nil
        }
    }

    private func cleanupTempFile() {
        guard let tempURL = shareFileURL else { return }
        shareFileURL = nil
        let directory = tempURL.deletingLastPathComponent()
        try? FileManager.default.removeItem(at: directory)
    }
}

// MARK: - PDFKit Wrapper

#if canImport(PDFKit)
#if os(iOS)
private struct PDFDocumentRepresentable: UIViewRepresentable {
    let data: Data

    func makeUIView(context: Context) -> PDFView {
        let view = PDFView()
        view.autoScales = true
        view.document = PDFDocument(data: data)
        return view
    }

    func updateUIView(_ uiView: PDFView, context: Context) {
        if uiView.document?.dataRepresentation() != data {
            uiView.document = PDFDocument(data: data)
        }
    }
}
#elseif os(macOS)
private struct PDFDocumentRepresentable: NSViewRepresentable {
    let data: Data

    func makeNSView(context: Context) -> PDFView {
        let view = PDFView()
        view.autoScales = true
        view.document = PDFDocument(data: data)
        return view
    }

    func updateNSView(_ nsView: PDFView, context: Context) {
        if nsView.document?.dataRepresentation() != data {
            nsView.document = PDFDocument(data: data)
        }
    }
}
#endif
#endif

// MARK: - Sandboxed HTML WKWebView Wrapper

#if canImport(WebKit)
@MainActor
private enum SandboxedHTMLFactory {
    static func makeWebView(coordinator: SandboxedHTMLCoordinator) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.defaultWebpagePreferences.allowsContentJavaScript = true
        let webView = WKWebView(frame: .zero, configuration: config)
        webView.navigationDelegate = coordinator
        return webView
    }
}

@MainActor
private final class SandboxedHTMLCoordinator: NSObject, WKNavigationDelegate {
    var lastHTML: String?

    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction
    ) async -> WKNavigationActionPolicy {
        // Allow only the initial opaque-origin loadHTMLString navigation; block external navigations
        // so sandboxed HTML attachments cannot exfiltrate or access the server origin.
        if navigationAction.navigationType == .other {
            guard let url = navigationAction.request.url else {
                return .allow
            }
            if url.absoluteString == "about:blank" || url.scheme?.lowercased() == "about" {
                return .allow
            }
        }
        return .cancel
    }
}

#if os(iOS)
private struct SandboxedHTMLWebView: UIViewRepresentable {
    let html: String

    func makeCoordinator() -> SandboxedHTMLCoordinator {
        SandboxedHTMLCoordinator()
    }

    func makeUIView(context: Context) -> WKWebView {
        let webView = SandboxedHTMLFactory.makeWebView(coordinator: context.coordinator)
        context.coordinator.lastHTML = html
        webView.loadHTMLString(html, baseURL: URL(string: "about:blank"))
        return webView
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {
        if context.coordinator.lastHTML != html {
            context.coordinator.lastHTML = html
            uiView.loadHTMLString(html, baseURL: URL(string: "about:blank"))
        }
    }
}
#elseif os(macOS)
private struct SandboxedHTMLWebView: NSViewRepresentable {
    let html: String

    func makeCoordinator() -> SandboxedHTMLCoordinator {
        SandboxedHTMLCoordinator()
    }

    func makeNSView(context: Context) -> WKWebView {
        let webView = SandboxedHTMLFactory.makeWebView(coordinator: context.coordinator)
        context.coordinator.lastHTML = html
        webView.loadHTMLString(html, baseURL: URL(string: "about:blank"))
        return webView
    }

    func updateNSView(_ nsView: WKWebView, context: Context) {
        if context.coordinator.lastHTML != html {
            context.coordinator.lastHTML = html
            nsView.loadHTMLString(html, baseURL: URL(string: "about:blank"))
        }
    }
}
#endif
#endif
