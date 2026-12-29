import BuddiesWire
import Foundation
import Observation
import SwiftUI

#if canImport(AVKit)
@preconcurrency import AVFoundation
import AVKit
#endif

// MARK: - Media & File Link Classification

/// Mirrors `shared/src/body-references.ts` (`isLocalFilePath`) and
/// `client/src/components/buddies/channel-text.ts` media rules so native and web
/// classify local files, images, and videos identically.
public enum MarkdownMediaClassifier {
    private static let imageExtensions: Set<String> = [".png", ".jpg", ".jpeg", ".gif", ".webp"]
    private static let videoExtensions: Set<String> = [".mp4", ".webm", ".mov"]

    /// Internal scheme used inside `AttributedString` so scheme-less server paths
    /// always trigger SwiftUI's `OpenURLAction` (even when paths contain spaces).
    public static let localFileScheme = "unleashd-file"

    private static let appRoutes = [
        "/api", "/chat", "/chats", "/buddies", "/channels", "/workers", "/done", "/search",
    ]

    /// True for server filesystem paths, false for root-relative app navigation routes.
    public static func isLocalFilePath(_ source: String) -> Bool {
        guard source.hasPrefix("/"), source != "/" else { return false }
        for route in appRoutes {
            if source == route { return false }
            if source.hasPrefix(route) {
                let nextIndex = source.index(source.startIndex, offsetBy: route.count)
                let next = source[nextIndex]
                if next == "/" || next == "?" || next == "#" {
                    return false
                }
            }
        }
        return true
    }

    /// Extracts the underlying local filesystem path from a raw path, `/api/files?path=`,
    /// `/api/serve/`, or the internal `unleashd-file://` scheme.
    public static func extractLocalFilePath(from source: String) -> String? {
        let trimmed = source.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        if let url = URL(string: trimmed), url.scheme?.lowercased() == localFileScheme {
            let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
            if let path = components?.queryItems?.first(where: { $0.name == "path" })?.value,
               !path.isEmpty {
                return path
            }
            return nil
        }

        if trimmed.hasPrefix("/api/files?") {
            let components = URLComponents(string: "http://localhost" + trimmed)
            guard let path = components?.queryItems?.first(where: { $0.name == "path" })?.value,
                  !path.isEmpty else {
                return nil
            }
            return path
        }

        if trimmed.hasPrefix("/api/serve/") {
            let stripped = String(trimmed.dropFirst("/api/serve".count))
            let withoutQuery = stripped.split(whereSeparator: { $0 == "?" || $0 == "#" }).first.map(String.init) ?? stripped
            guard let decoded = withoutQuery.removingPercentEncoding, !decoded.isEmpty else {
                return nil
            }
            return decoded
        }

        if isLocalFilePath(trimmed) {
            return trimmed
        }

        return nil
    }

    public static func extractLocalFilePath(from url: URL) -> String? {
        if url.scheme?.lowercased() == localFileScheme {
            let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
            return components?.queryItems?.first(where: { $0.name == "path" })?.value
        }

        if url.scheme == nil {
            let path = url.path
            return isLocalFilePath(path) ? path : nil
        }

        if url.path.hasPrefix("/api/files") {
            let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
            if let path = components?.queryItems?.first(where: { $0.name == "path" })?.value,
               !path.isEmpty {
                return path
            }
        }

        if url.path.hasPrefix("/api/serve/") {
            let stripped = String(url.path.dropFirst("/api/serve".count))
            if !stripped.isEmpty {
                return stripped
            }
        }

        return nil
    }

    /// Encodes a local filesystem path into the internal URL scheme for `AttributedString` links.
    public static func localFileLinkURL(for path: String) -> URL? {
        var components = URLComponents()
        components.scheme = localFileScheme
        components.host = "open"
        components.queryItems = [URLQueryItem(name: "path", value: path)]
        return components.url
    }

    public static func isImageSource(_ source: String) -> Bool {
        guard let ext = pathExtension(of: source) else { return false }
        return imageExtensions.contains(ext)
    }

    public static func isVideoSource(_ source: String) -> Bool {
        guard let ext = pathExtension(of: source) else { return false }
        return videoExtensions.contains(ext)
    }

    /// Resolves server paths through `resolveMediaURL` (preserving auth tokens) and permits
    /// external `http`/`https` URLs directly even when `resolveMediaURL` only handles `/...` paths.
    public static func resolveURL(
        for source: String,
        using resolveMediaURL: ((String) -> URL?)?
    ) -> URL? {
        let trimmed = source.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        if trimmed.hasPrefix("/") {
            // Unwrap web file routes so resolveMediaURL builds the authenticated /api/serve/ URL.
            if (trimmed.hasPrefix("/api/files?") || trimmed.hasPrefix("/api/serve/")),
               let localPath = extractLocalFilePath(from: trimmed) {
                return resolveMediaURL?(localPath)
            }
            return resolveMediaURL?(trimmed)
        }

        if let resolved = resolveMediaURL?(trimmed) {
            return resolved
        }

        guard let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = url.host,
              !host.isEmpty else {
            return nil
        }
        return url
    }

    /// Matches web fallback label rule: `alt || lastPathComponent || "Download file"`.
    public static func fileDisplayLabel(alt: String, source: String) -> String {
        let trimmedAlt = alt.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedAlt.isEmpty { return trimmedAlt }
        let cleaned = source.split(whereSeparator: { $0 == "?" || $0 == "#" }).first.map(String.init) ?? source
        let last = cleaned.split(separator: "/").last.map(String.init) ?? ""
        let decoded = last.removingPercentEncoding ?? last
        return decoded.isEmpty ? "Download file" : decoded
    }

    private static func pathExtension(of source: String) -> String? {
        let withoutQuery = source.split(whereSeparator: { $0 == "?" || $0 == "#" }).first.map(String.init) ?? source
        let lower = withoutQuery.lowercased()
        guard let dot = lower.lastIndex(of: ".") else { return nil }
        // Ignore dots only present in parent directories (e.g. `/tmp/v1.0/readme`).
        if let slash = lower.lastIndex(of: "/"), slash > dot {
            return nil
        }
        return String(lower[dot...])
    }
}

// MARK: - Task Status View Table

public enum MarkdownTaskTone: Sendable, Equatable {
    case idle
    case active
    case blocked
    case done
    case missing
}

/// One status glyph/label/tone table matching `client/src/components/buddies/ui-contract.ts`.
public struct MarkdownTaskStatusView: Sendable, Equatable {
    public let glyph: String
    public let label: String
    public let tone: MarkdownTaskTone

    public static func forStatus(_ status: TaskStatus?) -> MarkdownTaskStatusView {
        // nil = this screen has no status for the Task (the native app reads no workspace Task
        // list yet), not a deleted Task: a neutral chip, never the "missing" tone on every Task.
        guard let status else {
            return MarkdownTaskStatusView(glyph: "◇", label: "Task", tone: .idle)
        }
        switch status {
        case .open:
            return MarkdownTaskStatusView(glyph: "○", label: "Open", tone: .idle)
        case .inProgress:
            return MarkdownTaskStatusView(glyph: "◐", label: "In progress", tone: .active)
        case .review:
            return MarkdownTaskStatusView(glyph: "◑", label: "In review", tone: .active)
        case .blocked:
            return MarkdownTaskStatusView(glyph: "■", label: "Blocked", tone: .blocked)
        case .done:
            return MarkdownTaskStatusView(glyph: "✓", label: "Done", tone: .done)
        case .cancelled:
            return MarkdownTaskStatusView(glyph: "✕", label: "Cancelled", tone: .idle)
        case .unknown:
            return MarkdownTaskStatusView(glyph: "?", label: "Unknown", tone: .missing)
        }
    }

    public func color(in theme: ResolvedTheme?) -> Color {
        guard let theme else {
            switch tone {
            case .active: return .accentColor
            case .blocked: return .orange
            case .done: return .green
            case .idle, .missing: return .secondary
            }
        }
        switch tone {
        case .active: return theme.user
        case .blocked: return theme.warning
        case .done: return theme.success
        case .idle, .missing: return theme.textMuted
        }
    }
}

// MARK: - Inline Image View

struct MarkdownImageView: View {
    @Environment(\.buddiesTheme) private var theme

    let alt: String
    let source: String
    let resolveMediaURL: ((String) -> URL?)?
    let onOpenImage: ((URL, String) -> Void)?

    private var resolvedURL: URL? {
        MarkdownMediaClassifier.resolveURL(for: source, using: resolveMediaURL)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            if let url = resolvedURL {
                AsyncImage(url: url) { phase in
                    switch phase {
                    case .success(let image):
                        imageView(image, url: url)
                    case .failure:
                        placeholderCard(subtitle: "Unable to load image")
                    case .empty:
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .fill(theme.elevSurface1)
                            .frame(maxWidth: .infinity)
                            .frame(height: 140)
                            .overlay {
                                ProgressView()
                                    .tint(theme.textMuted)
                            }
                            .overlay(
                                RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    .strokeBorder(theme.borderSubtle, lineWidth: 1)
                                    .allowsHitTesting(false)
                            )
                    @unknown default:
                        placeholderCard(subtitle: "Unable to load image")
                    }
                }
            } else {
                placeholderCard(subtitle: "Image unavailable")
            }

            if !alt.isEmpty {
                Text(alt)
                    .font(.caption)
                    .foregroundStyle(theme.textMuted)
                    .lineLimit(2)
            }
        }
    }

    @ViewBuilder
    private func imageView(_ image: Image, url: URL) -> some View {
        let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
        let styled = image
            .resizable()
            .aspectRatio(contentMode: .fit)
            .frame(maxHeight: 360)
            .background(theme.elevSurface1, in: shape)
            .clipShape(shape)
            .overlay(
                shape
                    .strokeBorder(theme.borderSubtle, lineWidth: 1)
                    .allowsHitTesting(false)
            )
            .shadow(
                color: Color.black.opacity(theme.keyShadowOpacity * 0.6),
                radius: 3,
                x: 0,
                y: 1.5
            )
            .shadow(
                color: Color.black.opacity(theme.ambientShadowOpacity * 0.55),
                radius: 8,
                x: 0,
                y: 3
            )

        if let onOpenImage {
            Button {
                onOpenImage(url, alt)
            } label: {
                styled
            }
            .buttonStyle(.plain)
            .contentShape(shape)
            .accessibilityLabel(alt.isEmpty ? "Open image" : "Open image: \(alt)")
            .frame(maxWidth: .infinity, alignment: .leading)
        } else {
            styled
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func placeholderCard(subtitle: String) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "photo")
                .font(.system(size: 16, weight: .medium))
                .foregroundStyle(theme.textMuted)
                .frame(width: 34, height: 34)
                .background(theme.elevSurface2, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(theme.borderSubtle, lineWidth: 0.5)
                        .allowsHitTesting(false)
                )

            VStack(alignment: .leading, spacing: 2) {
                Text(alt.isEmpty ? fallbackTitle : alt)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(theme.textPrimary)
                    .lineLimit(1)
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(theme.textMuted)
            }

            Spacer(minLength: 0)
        }
        .padding(12)
        .buddiesElevation(.level1, cornerRadius: 10)
    }

    private var fallbackTitle: String {
        let lastComponent = (source as NSString).lastPathComponent
        return lastComponent.isEmpty ? "Image" : lastComponent
    }
}

// MARK: - Inline Video View

#if canImport(AVKit)
@MainActor
@Observable
private final class MarkdownVideoController {
    private(set) var player: AVPlayer?
    private(set) var loadedURL: URL?
    private(set) var didFail = false
    @ObservationIgnored private var statusObservation: NSKeyValueObservation?

    /// Creates a new `AVPlayer` only when the resolved URL changes so feed polls
    /// never restart active playback.
    func load(url: URL?) {
        guard url != loadedURL else { return }
        tearDown()
        loadedURL = url
        guard let url else { return }

        let item = AVPlayerItem(url: url)
        let newPlayer = AVPlayer(playerItem: item)
        statusObservation = item.observe(\.status, options: [.new]) { [weak self] observed, _ in
            guard observed.status == .failed else { return }
            Task { @MainActor [weak self] in
                self?.didFail = true
            }
        }
        player = newPlayer
    }

    func pause() {
        player?.pause()
    }

    func tearDown() {
        statusObservation?.invalidate()
        statusObservation = nil
        player?.pause()
        player = nil
        didFail = false
    }
}
#endif

struct MarkdownVideoView: View {
    @Environment(\.buddiesTheme) private var theme

    let alt: String
    let source: String
    let resolveMediaURL: ((String) -> URL?)?

    #if canImport(AVKit)
    @State private var controller = MarkdownVideoController()
    #endif

    private var resolvedURL: URL? {
        MarkdownMediaClassifier.resolveURL(for: source, using: resolveMediaURL)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            #if canImport(AVKit)
            if let url = resolvedURL, !controller.didFail {
                let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
                Group {
                    if let player = controller.player {
                        VideoPlayer(player: player)
                            .frame(maxWidth: .infinity)
                            .frame(height: 220)
                    } else {
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .fill(theme.elevSurface1)
                            .frame(maxWidth: .infinity)
                            .frame(height: 180)
                            .overlay { ProgressView().tint(theme.textMuted) }
                    }
                }
                .clipShape(shape)
                .overlay(
                    shape
                        .strokeBorder(theme.borderSubtle, lineWidth: 1)
                        .allowsHitTesting(false)
                )
                .task(id: url) {
                    controller.load(url: url)
                }
                .onDisappear {
                    controller.pause()
                }
                .accessibilityLabel(alt.isEmpty ? "Video" : alt)
            } else {
                MarkdownFileLinkView(alt: alt, source: source)
            }
            #else
            MarkdownFileLinkView(alt: alt, source: source)
            #endif

            if !alt.isEmpty {
                Text(alt)
                    .font(.caption)
                    .foregroundStyle(theme.textMuted)
                    .lineLimit(2)
            }
        }
    }
}

// MARK: - File Link Fallback View

/// Renders non-image/non-video `![alt](path)` embeds as a clickable file link
/// instead of a broken image placeholder.
struct MarkdownFileLinkView: View {
    @Environment(\.buddiesTheme) private var theme
    @Environment(\.openDestination) private var openDestination
    @Environment(\.openURL) private var openURL

    let alt: String
    let source: String

    private var label: String {
        MarkdownMediaClassifier.fileDisplayLabel(alt: alt, source: source)
    }

    private var localPath: String? {
        MarkdownMediaClassifier.extractLocalFilePath(from: source)
    }

    private var canOpen: Bool {
        if localPath != nil { return true }
        guard let url = URL(string: source),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            return false
        }
        return true
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
        let content = HStack(spacing: 10) {
            Image(systemName: "doc")
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(theme.user)
                .frame(width: 32, height: 32)
                .background(theme.elevSurface2, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(theme.borderSubtle, lineWidth: 0.5)
                        .allowsHitTesting(false)
                )

            VStack(alignment: .leading, spacing: 1) {
                Text(label)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(canOpen ? theme.user : theme.textPrimary)
                    .lineLimit(1)
                if let localPath {
                    Text(localPath)
                        .font(.caption2)
                        .foregroundStyle(theme.textMuted)
                        .lineLimit(1)
                        .truncationMode(.head)
                }
            }

            Spacer(minLength: 4)

            if canOpen {
                Image(systemName: "arrow.up.right")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(theme.textMuted)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .buddiesElevation(.level1, cornerRadius: 10)

        if canOpen {
            Button(action: openFile) {
                content
            }
            .buttonStyle(.plain)
            .contentShape(shape)
            .accessibilityLabel("Open file: \(label)")
        } else {
            content
        }
    }

    private func openFile() {
        if let localPath {
            openDestination(.file(path: localPath))
        } else if let url = URL(string: source) {
            openURL(url)
        }
    }
}

// MARK: - Standalone Task Block Card

struct MarkdownTaskCardView: View {
    @Environment(\.buddiesTheme) private var theme
    @Environment(\.openDestination) private var openDestination

    let taskId: String
    let title: String
    let status: TaskStatus?

    var body: some View {
        let statusView = MarkdownTaskStatusView.forStatus(status)
        let toneColor = statusView.color(in: theme)
        let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)

        Button {
            openDestination(.task(id: taskId))
        } label: {
            VStack(alignment: .leading, spacing: 4) {
                Text(title.isEmpty ? "Task \(taskId)" : title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(theme.textBright)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)

                HStack(spacing: 5) {
                    Text(statusView.glyph)
                        .font(.caption.weight(.bold))
                        .foregroundStyle(toneColor)
                    Text(status == nil ? taskId : statusView.label)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(status == nil ? theme.textMuted : toneColor)
                        .lineLimit(1)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .background(theme.elevSurface1, in: shape)
            .overlay(
                shape
                    .strokeBorder(theme.borderSubtle, lineWidth: 1)
                    .allowsHitTesting(false)
            )
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(title.isEmpty ? "Task \(taskId)" : title) — \(statusView.label)")
    }
}

// MARK: - GFM Table View

struct MarkdownTableView: View {
    @Environment(\.buddiesTheme) private var theme

    let headers: [String]
    let alignments: [MarkdownTableAlignment]
    let rows: [[String]]
    let buddyNames: [String: String]
    let taskStatuses: [String: TaskStatus]

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: BuddiesTheme.Radius.sm, style: .continuous)

        ScrollView(.horizontal, showsIndicators: true) {
            Grid(alignment: .topLeading, horizontalSpacing: 0, verticalSpacing: 0) {
                GridRow {
                    ForEach(Array(headers.enumerated()), id: \.offset) { col, header in
                        cellView(
                            header,
                            column: col,
                            isHeader: true,
                            isLastColumn: col == headers.count - 1
                        )
                    }
                }
                .background(theme.elevSurface2)

                ForEach(Array(rows.enumerated()), id: \.offset) { rowIndex, row in
                    GridRow {
                        ForEach(0..<headers.count, id: \.self) { col in
                            let value = col < row.count ? row[col] : ""
                            cellView(
                                value,
                                column: col,
                                isHeader: false,
                                isLastColumn: col == headers.count - 1
                            )
                        }
                    }
                    .background(rowIndex.isMultiple(of: 2) ? Color.clear : theme.rawTextBright.withAlpha(0.025).color)
                    .overlay(alignment: .top) {
                        Rectangle()
                            .fill(theme.borderSubtle)
                            .frame(height: 0.75)
                    }
                }
            }
            .background(theme.elevSurface1)
            .clipShape(shape)
            .overlay(
                shape
                    .strokeBorder(theme.borderSubtle, lineWidth: 1)
                    .allowsHitTesting(false)
            )
        }
    }

    private func cellView(
        _ content: String,
        column: Int,
        isHeader: Bool,
        isLastColumn: Bool
    ) -> some View {
        let alignment = column < alignments.count ? alignments[column] : .leading
        let frameAlignment: Alignment = switch alignment {
        case .leading: .leading
        case .center: .center
        case .trailing: .trailing
        }
        let textAlignment: TextAlignment = switch alignment {
        case .leading: .leading
        case .center: .center
        case .trailing: .trailing
        }

        return Text(MarkdownBlockParser.renderInline(
            content,
            theme: theme,
            buddyNames: buddyNames,
            taskStatuses: taskStatuses
        ))
        .font(isHeader ? .system(size: 13.5, weight: .semibold) : .system(size: 13.5))
        .foregroundStyle(isHeader ? theme.textBright : theme.textPrimary)
        .multilineTextAlignment(textAlignment)
        .fixedSize(horizontal: false, vertical: true)
        .textSelection(.enabled)
        .padding(.horizontal, 11)
        .padding(.vertical, 8)
        .frame(minWidth: 72, maxWidth: 280, alignment: frameAlignment)
        .overlay(alignment: .trailing) {
            if !isLastColumn {
                Rectangle()
                    .fill(theme.borderSubtle.opacity(0.65))
                    .frame(width: 0.75)
            }
        }
    }
}
