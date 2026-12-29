import BuddiesCore
import SwiftUI

/// Compact horizontal `:shortcode` autocomplete strip displayed above the composer
/// whenever `EmojiCompletionEngine` detects an active `:query`.
/// Reuses `EmojiCatalog` and `EmojiUsageStore`, ranking via `EmojiCompletionEngine`.
public struct EmojiAutocompleteBar: View {
    @Environment(\.buddiesTheme) private var theme

    public let query: String
    public let usage: [String: Int]?
    public let limit: Int
    public let onSelect: (EmojiChoice) -> Void

    private static let candidates: [EmojiCandidate] = EmojiCatalog.all.map { choice in
        EmojiCandidate(
            emoji: choice.emoji,
            name: choice.name,
            aliases: choice.aliases,
            tags: choice.tags
        )
    }

    public init(
        query: String,
        usage: [String: Int]? = nil,
        limit: Int = 8,
        onSelect: @escaping (EmojiChoice) -> Void
    ) {
        self.query = query
        self.usage = usage
        self.limit = limit
        self.onSelect = onSelect
    }

    private var matches: [EmojiChoice] {
        let effectiveUsage = usage ?? EmojiUsageStore.shared.counts
        return EmojiCompletionEngine.rank(
            query: query,
            in: Self.candidates,
            usage: effectiveUsage,
            limit: limit
        ).map { candidate in
            EmojiChoice(
                emoji: candidate.emoji,
                name: candidate.name,
                aliases: candidate.aliases,
                tags: candidate.tags
            )
        }
    }

    public var body: some View {
        let currentMatches = matches
        if !currentMatches.isEmpty {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 4) {
                    ForEach(currentMatches) { choice in
                        Button {
                            Haptics.impact(.light)
                            EmojiUsageStore.shared.recordUse(choice.emoji)
                            onSelect(choice)
                        } label: {
                            HStack(spacing: 5) {
                                Text(choice.emoji)
                                    .font(.system(size: 16))
                                Text(":\(choice.name):")
                                    .font(.system(size: 12, weight: .medium, design: .monospaced))
                                    .foregroundStyle(theme.textBright)
                                    .lineLimit(1)
                            }
                            .padding(.horizontal, 9)
                            .frame(height: 32)
                            .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                        }
                        .buttonStyle(EmojiPillButtonStyle())
                        .accessibilityLabel("\(choice.emoji) \(choice.name)")
                        .accessibilityHint("Inserts emoji into draft")
                    }
                }
                .padding(.horizontal, 5)
                .padding(.vertical, 5)
            }
            .buddiesElevation(
                .level3,
                cornerRadius: 11,
                showBorder: true,
                borderColor: theme.borderDefault,
                specularTop: true
            )
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Emoji suggestions")
            .transition(.move(edge: .bottom).combined(with: .opacity))
        }
    }
}

private struct EmojiPillButtonStyle: ButtonStyle {
    @Environment(\.buddiesTheme) private var theme
    @State private var isHovered = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background(
                backgroundColor(isPressed: configuration.isPressed),
                in: RoundedRectangle(cornerRadius: 7, style: .continuous)
            )
            .scaleEffect(configuration.isPressed ? 0.96 : 1.0)
            .animation(.easeOut(duration: 0.1), value: configuration.isPressed)
            .animation(.easeOut(duration: 0.1), value: isHovered)
            #if os(macOS) || os(iOS)
            .onHover { hovering in
                isHovered = hovering
            }
            #endif
    }

    private func backgroundColor(isPressed: Bool) -> Color {
        if isPressed {
            return theme.user.opacity(0.24)
        }
        if isHovered {
            return theme.user.opacity(0.14)
        }
        return theme.rawTextBright.withAlpha(0.04).color
    }
}
