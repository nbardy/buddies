import BuddiesCore
import BuddiesVoice
import BuddiesWire
import SwiftUI
#if os(iOS)
import UIKit
#endif

/// Main settings view covering server connection management, Kokoro-82M TTS,
/// Parakeet CoreML STT, appearance/feedback preferences, and authenticated web admin sheets.
public struct SettingsView: View {
    private struct WebAdminDestination: Identifiable {
        let id: String
        let title: String
        let path: String
        let symbol: String
        let subtitle: String
    }

    private static let webAdminDestinations: [WebAdminDestination] = [
        WebAdminDestination(
            id: "buddies-dashboard",
            title: "Buddies Dashboard",
            path: "/buddies",
            symbol: "person.3.fill",
            subtitle: "Memory editor, schedules & team permissions"
        ),
        WebAdminDestination(
            id: "web-home",
            title: "Workspace Overview",
            path: "/",
            symbol: "square.grid.2x2.fill",
            subtitle: "Desktop workspace home & activity panel"
        ),
        WebAdminDestination(
            id: "web-chats",
            title: "All Chats (Web)",
            path: "/chats",
            symbol: "bubble.left.and.bubble.right.fill",
            subtitle: "Full desktop conversation gallery & diagnostics"
        ),
    ]

    @Environment(\.buddiesTheme) private var theme

    private let connection: AppConnectionStore
    private let preferences: PreferencesStore
    private let voice: VoiceCoordinator

    @State private var showServerSwitcher = false
    @State private var showRemoveServerConfirm = false
    @State private var showResetDefaultsConfirm = false
    @State private var showVoicePicker = false
    @State private var showDictationTest = false
    @State private var activeWebSheet: WebAdminDestination?

    public init(
        connection: AppConnectionStore,
        preferences: PreferencesStore,
        voice: VoiceCoordinator
    ) {
        self.connection = connection
        self.preferences = preferences
        self.voice = voice
    }

    public var body: some View {
        @Bindable var prefs = preferences

        Form {
            serverConnectionSection
                .listRowBackground(theme.elevSurface1)
            paletteSection
            kokoroTTSSection(prefs: prefs)
                .listRowBackground(theme.elevSurface1)
            parakeetSTTSection(prefs: prefs)
                .listRowBackground(theme.elevSurface1)
            appearanceSection(prefs: prefs)
                .listRowBackground(theme.elevSurface1)
            webAdminSection
                .listRowBackground(theme.elevSurface1)
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
        .buddiesPane(.base)
        .navigationTitle("Settings")
        .sheet(isPresented: $showServerSwitcher) {
            NavigationStack {
                PairingOnboardingView(connection: connection) {
                    showServerSwitcher = false
                }
            }
        }
        .sheet(isPresented: $showVoicePicker) {
            VoicePickerSheet(
                selectedVoiceId: voiceIdBinding,
                voice: voice,
                hapticsEnabled: preferences.hapticsEnabled
            )
        }
        .sheet(isPresented: $showDictationTest) {
            DictationTestSheet(voice: voice)
        }
        .sheet(item: $activeWebSheet) { destination in
            if let url = resolvedWebURL(for: destination.path) {
                WebFallbackSheet(
                    title: destination.title,
                    url: url,
                    authToken: connection.activeProfile?.token,
                    sessionCookie: connection.activeProfile?.cookieHeader
                )
            }
        }
        .confirmationDialog(
            "Remove Server?",
            isPresented: $showRemoveServerConfirm,
            titleVisibility: .visible
        ) {
            if let active = connection.activeProfile {
                Button("Remove \(active.name)", role: .destructive) {
                    Task {
                        await connection.removeProfile(active.id)
                    }
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This removes the saved server credentials from this device.")
        }
        .confirmationDialog(
            "Reset All Preferences?",
            isPresented: $showResetDefaultsConfirm,
            titleVisibility: .visible
        ) {
            Button("Reset Defaults", role: .destructive) {
                preferences.resetToDefaults()
                voice.selectedVoiceId = preferences.kokoroVoiceId
                voice.playbackSpeed = preferences.kokoroSpeed
                if let choice = ParakeetModelChoice(rawValue: preferences.parakeetModelVersion) {
                    voice.parakeetVersion = choice
                }
                triggerHaptic()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Voice, speech speed, appearance, and feedback settings will return to their defaults.")
        }
    }

    // MARK: - Section 1: Server Connection

    private var serverConnectionSection: some View {
        Section("Server Connection") {
            if let profile = connection.activeProfile {
                HStack(alignment: .center, spacing: 12) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(profile.name)
                            .font(.body.weight(.medium))
                        Text(profile.displayHost)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    connectionStatusPill(connection.connectionState)
                }
            } else {
                HStack {
                    Text("No active server")
                        .foregroundStyle(.secondary)
                    Spacer()
                    connectionStatusPill(connection.connectionState)
                }
            }

            if let lastError = connection.lastError, !lastError.isEmpty {
                Label(lastError, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.red)
            }

            if connection.activeProfile != nil {
                Button {
                    triggerHaptic()
                    Task {
                        await connection.reconnectNow()
                    }
                } label: {
                    Label("Reconnect", systemImage: "arrow.clockwise")
                }
                .disabled(connection.isConnecting)
            }

            Button {
                showServerSwitcher = true
            } label: {
                Label("Switch / Add Server", systemImage: "server.rack")
            }

            if connection.activeProfile != nil {
                Button(role: .destructive) {
                    showRemoveServerConfirm = true
                } label: {
                    Label("Remove Server", systemImage: "trash")
                }
            }
        }
    }

    private func connectionStatusPill(_ state: WebSocketConnectionState) -> some View {
        let meta: (label: String, color: Color) = switch state {
        case .connected:
            ("Connected", .green)
        case .connecting:
            ("Connecting", .orange)
        case .reconnecting(let attempt):
            ("Retry \(attempt)", .orange)
        case .disconnected:
            ("Offline", .secondary)
        case .protocolOutdated(let version):
            ("Outdated v\(version)", .red)
        case .authFailed:
            ("Auth Failed", .red)
        }

        return HStack(spacing: 5) {
            Circle()
                .fill(meta.color)
                .frame(width: 7, height: 7)
            Text(meta.label)
                .font(.caption.weight(.semibold))
                .foregroundStyle(meta.color)
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 4)
        .background(meta.color.opacity(0.14), in: Capsule())
    }

    // MARK: - Section 1.5: Desktop-Synced Color Palette

    private var paletteSection: some View {
        let allPalettes = mergedPalettes
        let activeKey = connection.serverColorPaletteKey ?? preferences.paletteKey

        return Section {
            ForEach(orderedPaletteKeys(from: allPalettes), id: \.self) { key in
                if let palette = allPalettes[key] {
                    let isSelected = key == activeKey
                    Button {
                        triggerHaptic()
                        preferences.paletteKey = key
                        BuddiesTheme.apply(key: key, palette: palette)
                        Task {
                            await connection.setColorPalette(key)
                        }
                    } label: {
                        HStack(spacing: 12) {
                            paletteSwatches(palette)

                            VStack(alignment: .leading, spacing: 2) {
                                Text(palette.name)
                                    .font(.subheadline.weight(isSelected ? .semibold : .regular))
                                    .foregroundStyle(theme.textBright)
                                if key.hasPrefix("custom_") {
                                    Text("Custom palette")
                                        .font(.caption2)
                                        .foregroundStyle(theme.textMuted)
                                }
                            }

                            Spacer()

                            if isSelected {
                                Image(systemName: "checkmark")
                                    .font(.caption.weight(.bold))
                                    .foregroundStyle(theme.primary)
                            }
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .listRowBackground(theme.elevSurface1)
                }
            }
        } header: {
            Text("Color Palette")
        } footer: {
            Text("Synced with your desktop Unleashd settings (/api/settings).")
        }
    }

    private var mergedPalettes: [String: Palette16] {
        var result = Palette16.builtIn
        for (k, v) in preferences.cachedCustomPalettes {
            result[k] = v
        }
        for (k, v) in connection.customPalettes {
            result[k] = v
        }
        return result
    }

    private func orderedPaletteKeys(from map: [String: Palette16]) -> [String] {
        var keys = Palette16.builtInOrder.filter { map[$0] != nil }
        let customKeys = map.keys.filter { !Palette16.builtInOrder.contains($0) }.sorted()
        keys.append(contentsOf: customKeys)
        return keys
    }

    private func paletteSwatches(_ palette: Palette16) -> some View {
        let colors: [Color] = [
            (OKLCHColor(hexString: palette.bgCanvas) ?? .black).color,
            (OKLCHColor(hexString: palette.bgSurface) ?? .black).color,
            (OKLCHColor(hexString: palette.primary) ?? .white).color,
            (OKLCHColor(hexString: palette.user) ?? .white).color,
            (OKLCHColor(hexString: palette.ai) ?? .white).color,
        ]
        return HStack(spacing: 0) {
            ForEach(Array(colors.enumerated()), id: \.offset) { _, swatch in
                swatch.frame(width: 11, height: 22)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .strokeBorder(theme.borderDefault, lineWidth: 1)
        }
    }

    // MARK: - Section 2: Kokoro-82M CoreML TTS

    private func kokoroTTSSection(prefs: PreferencesStore) -> some View {
        @Bindable var bindablePrefs = prefs
        let selectedVoice = KokoroVoiceOption.voice(for: voiceIdBinding.wrappedValue)

        return Section {
            engineStatusRow(title: "Model Status", status: voice.ttsStatus)

            engineLifecycleButton(
                status: voice.ttsStatus,
                prepareTitle: "Download / Prewarm Model",
                unloadTitle: "Unload Model",
                onPrepare: {
                    Task { await voice.prepareKokoro() }
                },
                onUnload: {
                    Task { await voice.unloadKokoro() }
                }
            )

            HStack(spacing: 12) {
                Button {
                    showVoicePicker = true
                } label: {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Voice")
                                .foregroundStyle(.primary)
                            if let selectedVoice {
                                Text("\(selectedVoice.displayName) · \(selectedVoice.accent) \(selectedVoice.gender)")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            } else {
                                Text(voiceIdBinding.wrappedValue)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        Spacer()
                        Image(systemName: "chevron.right")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.tertiary)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                Divider()
                    .frame(height: 24)

                Button {
                    triggerHaptic()
                    voice.selectedVoiceId = voiceIdBinding.wrappedValue
                    voice.playbackSpeed = speedBinding.wrappedValue
                    voice.previewVoice(voiceIdBinding.wrappedValue)
                } label: {
                    Label("Preview", systemImage: "play.circle.fill")
                        .font(.subheadline.weight(.medium))
                }
                .buttonStyle(.borderless)
            }

            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("Speed")
                    Spacer()
                    Text(String(format: "%.2f×", speedBinding.wrappedValue))
                        .font(.subheadline.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                Slider(value: speedBinding, in: 0.7...1.6, step: 0.05) {
                    Text("Speech Speed")
                } minimumValueLabel: {
                    Text("0.7×")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                } maximumValueLabel: {
                    Text("1.6×")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }

            Toggle("Auto-read Buddy replies", isOn: $bindablePrefs.autoReadReplies)
        } header: {
            Text("Kokoro-82M CoreML TTS")
        } footer: {
            Text("On-device neural text-to-speech with 54 English & international voices at 24 kHz.")
        }
    }

    // MARK: - Section 3: Parakeet CoreML STT

    private func parakeetSTTSection(prefs: PreferencesStore) -> some View {
        @Bindable var bindablePrefs = prefs

        return Section {
            engineStatusRow(title: "Model Status", status: voice.sttStatus)

            Picker("Model Version", selection: parakeetChoiceBinding) {
                ForEach(ParakeetModelChoice.allCases) { choice in
                    Text(choice.displayName).tag(choice)
                }
            }

            Toggle("Use On-Device Speech-to-Text", isOn: $bindablePrefs.useOnDeviceSTT)

            engineLifecycleButton(
                status: voice.sttStatus,
                prepareTitle: "Download / Load Model",
                unloadTitle: "Unload Model",
                onPrepare: {
                    Task { await voice.prepareParakeet() }
                },
                onUnload: {
                    Task { await voice.unloadParakeet() }
                }
            )

            Button {
                showDictationTest = true
            } label: {
                Label("Live Dictation Test", systemImage: "waveform.and.mic")
            }
        } header: {
            Text("Parakeet CoreML STT")
        } footer: {
            Text("Parakeet TDT 0.6B runs locally on Apple Silicon / Neural Engine for private, low-latency dictation.")
        }
    }

    // MARK: - Section 4: Appearance & Feedback

    private func appearanceSection(prefs: PreferencesStore) -> some View {
        @Bindable var bindablePrefs = prefs

        return Section("Appearance & Feedback") {
            Picker("Color Scheme", selection: $bindablePrefs.colorScheme) {
                Text("System").tag(AppColorSchemePreference.system)
                Text("Light").tag(AppColorSchemePreference.light)
                Text("Dark").tag(AppColorSchemePreference.dark)
            }
            .pickerStyle(.segmented)

            Toggle("Haptics", isOn: $bindablePrefs.hapticsEnabled)

            Button(role: .destructive) {
                showResetDefaultsConfirm = true
            } label: {
                Label("Reset Defaults", systemImage: "arrow.counterclockwise")
            }
        }
    }

    // MARK: - Section 5: Open Full Web Admin

    private var webAdminSection: some View {
        Section {
            ForEach(Self.webAdminDestinations) { destination in
                Button {
                    activeWebSheet = destination
                } label: {
                    HStack(spacing: 12) {
                        Image(systemName: destination.symbol)
                            .foregroundStyle(theme.primary)
                            .frame(width: 24)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(destination.title)
                                .foregroundStyle(.primary)
                            Text(destination.subtitle)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Image(systemName: "arrow.up.right.square")
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(resolvedWebURL(for: destination.path) == nil)
            }
        } header: {
            Text("Open Full Web Admin")
        } footer: {
            Text("Opens desktop management views authenticated inside a modal sheet.")
        }
    }

    // MARK: - Shared Engine Rows

    private func engineStatusRow(title: String, status: VoiceEngineStatus) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(title)
                Spacer()
                HStack(spacing: 6) {
                    engineStatusIcon(status)
                    Text(status.statusLabel)
                        .font(.subheadline)
                        .foregroundStyle(engineStatusColor(status))
                        .lineLimit(1)
                }
            }

            if case .downloading(let progress) = status {
                ProgressView(value: min(max(progress, 0), 1))
            } else if case .loading = status {
                ProgressView()
                    .controlSize(.small)
            }
        }
    }

    @ViewBuilder
    private func engineStatusIcon(_ status: VoiceEngineStatus) -> some View {
        switch status {
        case .ready:
            Image(systemName: "checkmark.circle.fill")
                .foregroundStyle(.green)
        case .downloading, .loading:
            ProgressView()
                .controlSize(.small)
        case .unloaded:
            Image(systemName: "circle.dashed")
                .foregroundStyle(.secondary)
        case .error:
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.red)
        }
    }

    private func engineStatusColor(_ status: VoiceEngineStatus) -> Color {
        switch status {
        case .ready: return .green
        case .downloading, .loading: return .orange
        case .unloaded: return .secondary
        case .error: return .red
        }
    }

    @ViewBuilder
    private func engineLifecycleButton(
        status: VoiceEngineStatus,
        prepareTitle: String,
        unloadTitle: String,
        onPrepare: @escaping () -> Void,
        onUnload: @escaping () -> Void
    ) -> some View {
        switch status {
        case .ready:
            Button(role: .destructive, action: onUnload) {
                Label(unloadTitle, systemImage: "eject")
            }
        case .downloading, .loading:
            HStack {
                ProgressView()
                    .controlSize(.small)
                Text(status.statusLabel)
                    .foregroundStyle(.secondary)
            }
        case .unloaded, .error:
            Button(action: onPrepare) {
                Label(prepareTitle, systemImage: "arrow.down.circle")
            }
        }
    }

    // MARK: - Bindings & Helpers

    private var voiceIdBinding: Binding<String> {
        Binding(
            get: { preferences.kokoroVoiceId },
            set: { newValue in
                preferences.kokoroVoiceId = newValue
                voice.selectedVoiceId = newValue
            }
        )
    }

    private var speedBinding: Binding<Float> {
        Binding(
            get: { preferences.kokoroSpeed },
            set: { newValue in
                preferences.kokoroSpeed = newValue
                voice.playbackSpeed = newValue
            }
        )
    }

    private var parakeetChoiceBinding: Binding<ParakeetModelChoice> {
        Binding(
            get: { ParakeetModelChoice(rawValue: preferences.parakeetModelVersion) ?? voice.parakeetVersion },
            set: { newValue in
                preferences.parakeetModelVersion = newValue.rawValue
                voice.parakeetVersion = newValue
            }
        )
    }

    private func resolvedWebURL(for path: String) -> URL? {
        guard let base = connection.activeProfile?.baseURL else { return nil }
        let normalized = path.hasPrefix("/") ? path : "/\(path)"
        return URL(string: normalized, relativeTo: base)?.absoluteURL
    }

    private func triggerHaptic() {
        #if os(iOS)
        guard preferences.hapticsEnabled else { return }
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        #endif
    }
}

// MARK: - Searchable 54-Voice Picker Sheet

private struct VoicePickerSheet: View {
    @Binding var selectedVoiceId: String
    let voice: VoiceCoordinator
    let hapticsEnabled: Bool

    @Environment(\.dismiss) private var dismiss
    @State private var searchText: String = ""

    private var trimmedQuery: String {
        searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    private var filteredFeatured: [KokoroVoiceOption] {
        guard trimmedQuery.isEmpty else { return [] }
        return KokoroVoiceOption.featured
    }

    private var filteredAllVoices: [KokoroVoiceOption] {
        if trimmedQuery.isEmpty {
            return KokoroVoiceOption.allVoices
        }
        return KokoroVoiceOption.allVoices.filter { option in
            option.displayName.lowercased().contains(trimmedQuery)
                || option.accent.lowercased().contains(trimmedQuery)
                || option.gender.lowercased().contains(trimmedQuery)
                || option.id.lowercased().contains(trimmedQuery)
        }
    }

    var body: some View {
        NavigationStack {
            List {
                if !filteredFeatured.isEmpty {
                    Section("Featured Voices") {
                        ForEach(filteredFeatured) { option in
                            voiceRow(option)
                        }
                    }
                }

                Section(trimmedQuery.isEmpty ? "All \(KokoroVoiceOption.allVoices.count) Voices" : "Matching Voices") {
                    if filteredAllVoices.isEmpty {
                        ContentUnavailableView.search(text: searchText)
                    } else {
                        ForEach(filteredAllVoices) { option in
                            voiceRow(option)
                        }
                    }
                }
            }
            .searchable(text: $searchText, prompt: "Search name, accent, or gender")
            .navigationTitle("Kokoro Voices")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") {
                        dismiss()
                    }
                }
            }
            #else
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") {
                        dismiss()
                    }
                }
            }
            .frame(minWidth: 420, minHeight: 500)
            #endif
        }
    }

    private func voiceRow(_ option: KokoroVoiceOption) -> some View {
        let isSelected = selectedVoiceId == option.id
        let isPreviewing = voice.isSpeaking && voice.currentItem?.sourceId == "voice-preview-\(option.id)"

        return HStack(spacing: 12) {
            Button {
                selectedVoiceId = option.id
                triggerHaptic()
            } label: {
                HStack(spacing: 10) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(option.displayName)
                            .font(.body.weight(isSelected ? .semibold : .regular))
                            .foregroundStyle(.primary)
                        Text("\(option.accent) · \(option.gender) · \(option.id)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    if isSelected {
                        Image(systemName: "checkmark")
                            .font(.body.weight(.semibold))
                            .foregroundStyle(BuddiesTheme.accent)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Button {
                triggerHaptic()
                if isPreviewing {
                    voice.stopSpeaking()
                } else {
                    voice.previewVoice(option.id)
                }
            } label: {
                Image(systemName: isPreviewing ? "stop.circle.fill" : "play.circle.fill")
                    .font(.title3)
                    .foregroundStyle(BuddiesTheme.accent)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(isPreviewing ? "Stop preview" : "Preview \(option.displayName)")
        }
    }

    private func triggerHaptic() {
        #if os(iOS)
        guard hapticsEnabled else { return }
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        #endif
    }
}

// MARK: - Quick Live Dictation Test Sheet

private struct DictationTestSheet: View {
    let voice: VoiceCoordinator

    @Environment(\.dismiss) private var dismiss
    @State private var lastResult: String = ""

    private var isActive: Bool {
        switch voice.dictationState {
        case .preparing, .listening, .finalizing:
            return true
        case .idle, .error:
            return false
        }
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 20) {
                VStack(spacing: 8) {
                    Image(systemName: isActive ? "waveform.circle.fill" : "mic.circle.fill")
                        .font(.system(size: 56))
                        .foregroundStyle(isActive ? BuddiesTheme.danger : BuddiesTheme.accent)
                        .symbolEffect(.pulse, isActive: voice.dictationState == .listening)

                    Text(statusTitle)
                        .font(.headline)

                    Text(voice.parakeetVersion.displayName)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .padding(.top, 12)

                // Live audio input level meter.
                GeometryReader { proxy in
                    ZStack(alignment: .leading) {
                        Capsule()
                            .fill(Color.secondary.opacity(0.18))
                        Capsule()
                            .fill(voice.dictationState == .listening ? BuddiesTheme.danger : BuddiesTheme.accent)
                            .frame(width: proxy.size.width * CGFloat(min(max(voice.audioLevel, 0), 1)))
                            .animation(.easeOut(duration: 0.08), value: voice.audioLevel)
                    }
                }
                .frame(height: 10)
                .padding(.horizontal, 24)

                ScrollView {
                    VStack(alignment: .leading, spacing: 8) {
                        if voice.confirmedTranscript.isEmpty && voice.volatileTranscript.isEmpty && lastResult.isEmpty {
                            Text("Tap Start Dictation and speak to verify on-device Parakeet transcription.")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity, alignment: .center)
                                .padding(.top, 16)
                        } else if !voice.confirmedTranscript.isEmpty || !voice.volatileTranscript.isEmpty {
                            Text(liveTranscriptText)
                                .font(.body)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        } else {
                            Text(lastResult)
                                .font(.body)
                                .foregroundStyle(.primary)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                    .padding(16)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(transcriptBackground)
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                .padding(.horizontal, 20)

                if case .error(let message) = voice.dictationState {
                    Label(message, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.red)
                        .padding(.horizontal, 20)
                }

                HStack(spacing: 12) {
                    if isActive {
                        Button("Cancel", role: .destructive) {
                            Task {
                                await voice.cancelDictation()
                            }
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.large)

                        Button {
                            Task {
                                let result = await voice.stopDictation()
                                lastResult = result
                            }
                        } label: {
                            Label("Stop", systemImage: "stop.fill")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(.red)
                        .controlSize(.large)
                        .disabled(voice.dictationState == .finalizing)
                    } else {
                        if !lastResult.isEmpty {
                            Button("Clear") {
                                lastResult = ""
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.large)
                        }

                        Button {
                            lastResult = ""
                            Task {
                                await voice.startDictation()
                            }
                        } label: {
                            Label("Start Dictation", systemImage: "mic.fill")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.large)
                    }
                }
                .padding(.horizontal, 20)
                .padding(.bottom, 20)
            }
            .navigationTitle("Dictation Test")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") {
                        dismiss()
                    }
                }
            }
            #else
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") {
                        dismiss()
                    }
                }
            }
            .frame(minWidth: 420, minHeight: 440)
            #endif
            .onDisappear {
                if isActive {
                    Task {
                        await voice.cancelDictation()
                    }
                }
            }
        }
    }

    private var liveTranscriptText: AttributedString {
        var result = AttributedString()
        if !voice.confirmedTranscript.isEmpty {
            var confirmed = AttributedString(voice.confirmedTranscript)
            confirmed.foregroundColor = .primary
            result.append(confirmed)
        }
        if !voice.confirmedTranscript.isEmpty && !voice.volatileTranscript.isEmpty {
            result.append(AttributedString(" "))
        }
        if !voice.volatileTranscript.isEmpty {
            var volatile = AttributedString(voice.volatileTranscript)
            volatile.foregroundColor = .secondary
            volatile.inlinePresentationIntent = .emphasized
            result.append(volatile)
        }
        return result
    }

    private var statusTitle: String {
        switch voice.dictationState {
        case .idle: return "Ready to test"
        case .preparing: return "Preparing microphone & model…"
        case .listening: return "Listening…"
        case .finalizing: return "Finalizing transcript…"
        case .error: return "Dictation error"
        }
    }

    private var transcriptBackground: Color {
        BuddiesTheme.surface
    }
}
