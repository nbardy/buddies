import SwiftUI

/// Searchable full emoji picker sheet matching `client/src/components/buddies/EmojiPicker.tsx`.
/// Empty query shows recently used emoji first, then default favorites.
struct EmojiPickerSheet: View {
    @Environment(\.buddiesTheme) private var theme
    @Environment(\.dismiss) private var dismiss

    let usage: [String: Int]
    let onPick: (String) -> Void

    @State private var query = ""

    private var matches: [EmojiChoice] {
        EmojiCatalog.rank(query: query, usage: usage, limit: query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? 48 : 80)
    }

    var body: some View {
        NavigationStack {
            List {
                if matches.isEmpty {
                    Text("No matching emoji")
                        .foregroundStyle(theme.textMuted)
                        .listRowBackground(Color.clear)
                } else {
                    Section(query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "Frequently used" : "Emoji") {
                        ForEach(matches) { choice in
                            Button {
                                Haptics.selection()
                                onPick(choice.emoji)
                                dismiss()
                            } label: {
                                HStack(spacing: 12) {
                                    Text(choice.emoji)
                                        .font(.title3)
                                    Text(":\(choice.name):")
                                        .font(.system(size: 14, design: .monospaced))
                                        .foregroundStyle(theme.textPrimary)
                                    Spacer()
                                }
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .listRowBackground(theme.elevSurface1)
                        }
                    }
                }
            }
            .scrollContentBackground(.hidden)
            .buddiesPane(.raised)
            .searchable(text: $query, placement: .automatic, prompt: "Search emoji…")
            .onSubmit(of: .search) {
                if let first = matches.first {
                    onPick(first.emoji)
                    dismiss()
                }
            }
            .navigationTitle("Reactions")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { dismiss() }
                        .foregroundStyle(theme.textSecondary)
                }
            }
        }
        .environment(\.buddiesTheme, theme)
        .preferredColorScheme(theme.colorScheme)
        .tint(theme.primary)
        .presentationBackground(theme.paneRaised)
        #if os(macOS)
        .frame(minWidth: 360, minHeight: 420)
        #endif
    }
}
