import BuddiesCore
import SwiftUI
#if os(iOS)
import AVFoundation
import UIKit
#elseif os(macOS)
import AppKit
#endif

/// First-run and server-switching onboarding view supporting QR code / deep-link pairing,
/// manual Tailscale / LAN setup, and one-tap switching between saved servers.
public struct PairingOnboardingView: View {
    private enum ConnectMode: String, CaseIterable, Identifiable {
        case pairingLink = "QR / Pair Link"
        case manual = "Manual URL"

        var id: String { rawValue }
    }

    private enum FocusField: Hashable {
        case pairingInput
        case pairingName
        case manualURL
        case manualToken
        case manualName
    }

    private let connection: AppConnectionStore
    private let onPaired: (() -> Void)?

    @Environment(\.buddiesTheme) private var theme
    @Environment(\.dismiss) private var dismiss

    @FocusState private var focusedField: FocusField?
    @State private var mode: ConnectMode = .pairingLink
    @State private var pairingInput: String = ""
    @State private var pairingName: String = ""

    @State private var manualURLString: String = ""
    @State private var manualToken: String = ""
    @State private var manualName: String = ""
    @State private var revealToken: Bool = false

    @State private var isSubmitting: Bool = false
    @State private var localError: PairingError?
    @State private var genericError: String?
    @State private var switchingProfileId: UUID?
    @State private var isScannerPresented: Bool = false
    @State private var macCameraNoticeVisible: Bool = false

    public init(connection: AppConnectionStore, onPaired: (() -> Void)? = nil) {
        self.connection = connection
        self.onPaired = onPaired
    }

    public var body: some View {
        ScrollView {
            ZStack(alignment: .top) {
                AuroraBackgroundView(height: 360)
                    .offset(y: -60)

                VStack(spacing: 22) {
                    headerSection
                    onboardingCard
                    if !connection.profiles.isEmpty {
                        savedServersSection
                    }
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 28)
                .frame(maxWidth: 520)
                .frame(maxWidth: .infinity)
            }
        }
        .buddiesPane(.center)
        .navigationTitle("Connect Server")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        .sheet(isPresented: $isScannerPresented) {
            QRCodeScannerSheet { scannedValue in
                isScannerPresented = false
                pairingInput = scannedValue
                Task {
                    await submitPairingLink(rawInput: scannedValue)
                }
            }
        }
        #endif
        .toolbar {
            if connection.activeProfile != nil {
                #if os(iOS)
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") {
                        dismiss()
                    }
                    .disabled(isBusy)
                }
                #else
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") {
                        dismiss()
                    }
                    .disabled(isBusy)
                }
                #endif
            }
        }
        #if os(macOS)
        .frame(minWidth: 460, minHeight: 540)
        #endif
    }

    // MARK: - Subviews

    private var headerSection: some View {
        VStack(spacing: 12) {
            WorkspaceEmblemView(name: "Buddies", size: 64)
                .shadow(color: theme.primary.opacity(0.32), radius: 18, x: 0, y: 8)

            Text("Connect to Buddies")
                .font(.system(size: 28, weight: .heavy))
                .tracking(-0.6)
                .foregroundStyle(theme.textBright)

            Text("Pair securely with your Mac or server using a QR code, pairing link, or Tailscale / LAN address.")
                .font(.subheadline)
                .foregroundStyle(theme.textSecondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 360)
        }
        .padding(.top, 12)
    }

    private var onboardingCard: some View {
        VStack(alignment: .leading, spacing: 18) {
            Picker("Connection Mode", selection: $mode) {
                ForEach(ConnectMode.allCases) { item in
                    Text(item.rawValue).tag(item)
                }
            }
            .pickerStyle(.segmented)
            .onChange(of: mode) { _, _ in
                clearErrors()
                macCameraNoticeVisible = false
            }

            switch mode {
            case .pairingLink:
                pairingLinkSection
            case .manual:
                manualEntrySection
            }

            if let errorDisplay = activeErrorDisplay {
                errorBanner(errorDisplay)
            }
        }
        .padding(20)
        .buddiesElevation(.level3, cornerRadius: 16, showBorder: true, borderColor: theme.landingLine, specularTop: true)
    }

    private var pairingLinkSection: some View {
        let isSubmitDisabled = isBusy || pairingInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty

        return VStack(alignment: .leading, spacing: 14) {
            Button {
                clearErrors()
                #if os(iOS)
                isScannerPresented = true
                #else
                macCameraNoticeVisible = true
                #endif
            } label: {
                let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
                HStack(spacing: 12) {
                    Image(systemName: "qrcode.viewfinder")
                        .font(.headline.weight(.semibold))
                        .foregroundStyle(theme.primary)
                        .frame(width: 36, height: 36)
                        .background(
                            theme.primarySoft,
                            in: RoundedRectangle(cornerRadius: 10, style: .continuous)
                        )

                    VStack(alignment: .leading, spacing: 2) {
                        Text("Scan QR Code")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(theme.textBright)
                        #if os(macOS)
                        Text("Available on iPhone and iPad")
                            .font(.caption)
                            .foregroundStyle(theme.textSecondary)
                        #else
                        Text("Point your camera at the desktop pairing code")
                            .font(.caption)
                            .foregroundStyle(theme.textSecondary)
                        #endif
                    }

                    Spacer()

                    #if os(macOS)
                    Text("iOS only")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(theme.textMuted)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(theme.codeBackground, in: Capsule())
                    #else
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(theme.textMuted)
                    #endif
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
                .background(fieldBackground, in: shape)
                .overlay {
                    shape.strokeBorder(theme.borderSubtle, lineWidth: 1)
                }
                .shadow(
                    color: Color.black.opacity(theme.keyShadowOpacity * 0.5),
                    radius: BuddiesElevation.level1.keyShadowRadius,
                    x: 0,
                    y: BuddiesElevation.level1.keyShadowY
                )
                .contentShape(shape)
            }
            .buttonStyle(.plain)
            .disabled(isBusy)

            #if os(macOS)
            if macCameraNoticeVisible {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "info.circle")
                        .foregroundStyle(theme.primary)
                    Text("Camera QR scanning is available on iPhone and iPad. On macOS, paste a pairing link below or switch to Manual URL.")
                        .font(.caption)
                        .foregroundStyle(theme.textSecondary)
                }
            }
            #endif

            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("Paste Pairing Link")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(theme.textPrimary)
                    Spacer()
                    Button {
                        if let text = readClipboardString() {
                            pairingInput = text.trimmingCharacters(in: .whitespacesAndNewlines)
                            clearErrors()
                        }
                    } label: {
                        Label("Paste", systemImage: "doc.on.clipboard")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(theme.primary)
                    }
                    .buttonStyle(.borderless)
                    .disabled(isBusy)
                }

                TextField(
                    "",
                    text: $pairingInput,
                    prompt: Text(verbatim: "https://my-mac.ts.net/__auth/pair?code=… or buddies://pair?…")
                        .foregroundStyle(theme.textMuted),
                    axis: .vertical
                )
                .lineLimit(1...3)
                .textFieldStyle(.plain)
                .foregroundStyle(theme.textBright)
                .focused($focusedField, equals: .pairingInput)
                .autocorrectionDisabled()
                #if os(iOS)
                .textInputAutocapitalization(.never)
                .keyboardType(.URL)
                #endif
                .padding(12)
                .background(inputBackground(focused: focusedField == .pairingInput))
                .onChange(of: pairingInput) { _, _ in
                    clearErrors()
                }

                if let hint = parsedPairingHint {
                    Label(hint.text, systemImage: hint.symbol)
                        .font(.caption)
                        .foregroundStyle(hint.isWarning ? theme.warning : theme.textSecondary)
                }
            }

            VStack(alignment: .leading, spacing: 6) {
                Text("Friendly Name (optional)")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(theme.textPrimary)
                TextField("e.g. Home Mac Studio", text: $pairingName)
                    .textFieldStyle(.plain)
                    .foregroundStyle(theme.textBright)
                    .focused($focusedField, equals: .pairingName)
                    .padding(12)
                    .background(inputBackground(focused: focusedField == .pairingName))
            }

            Button {
                focusedField = nil
                Task {
                    await submitPairingLink(rawInput: pairingInput)
                }
            } label: {
                submitButtonLabel(title: "Pair & Connect", busyTitle: "Pairing…")
            }
            .buttonStyle(BuddiesPrimaryButtonStyle(theme: theme, isDisabled: isSubmitDisabled))
            .disabled(isSubmitDisabled)
            .padding(.top, 4)
        }
    }

    private var manualEntrySection: some View {
        let isSubmitDisabled = isBusy || manualURLString.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty

        return VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 6) {
                Text("Server URL")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(theme.textPrimary)
                TextField(
                    "",
                    text: $manualURLString,
                    prompt: Text(verbatim: "https://my-mac.ts.net or http://127.0.0.1:5173")
                        .foregroundStyle(theme.textMuted)
                )
                    .textFieldStyle(.plain)
                    .foregroundStyle(theme.textBright)
                    .focused($focusedField, equals: .manualURL)
                    .autocorrectionDisabled()
                    #if os(iOS)
                    .textInputAutocapitalization(.never)
                    .keyboardType(.URL)
                    #endif
                    .padding(12)
                    .background(inputBackground(focused: focusedField == .manualURL))
                    .onChange(of: manualURLString) { _, _ in
                        clearErrors()
                    }
                Text("Supports Tailscale MagicDNS, HTTPS domains, or local IP addresses.")
                    .font(.caption)
                    .foregroundStyle(theme.textSecondary)
            }

            VStack(alignment: .leading, spacing: 6) {
                Text("Access Key (optional)")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(theme.textPrimary)
                HStack(spacing: 8) {
                    Group {
                        if revealToken {
                            TextField("Bearer token or shared secret", text: $manualToken)
                                .textFieldStyle(.plain)
                                .foregroundStyle(theme.textBright)
                                .focused($focusedField, equals: .manualToken)
                                .autocorrectionDisabled()
                                #if os(iOS)
                                .textInputAutocapitalization(.never)
                                #endif
                        } else {
                            SecureField("Bearer token or shared secret", text: $manualToken)
                                .textFieldStyle(.plain)
                                .foregroundStyle(theme.textBright)
                                .focused($focusedField, equals: .manualToken)
                        }
                    }

                    Button {
                        revealToken.toggle()
                    } label: {
                        Image(systemName: revealToken ? "eye.slash" : "eye")
                            .foregroundStyle(theme.textSecondary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(revealToken ? "Hide access key" : "Show access key")
                }
                .padding(12)
                .background(inputBackground(focused: focusedField == .manualToken))
                .onChange(of: manualToken) { _, _ in
                    clearErrors()
                }
            }

            VStack(alignment: .leading, spacing: 6) {
                Text("Friendly Name (optional)")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(theme.textPrimary)
                TextField("e.g. Tailscale Desktop", text: $manualName)
                    .textFieldStyle(.plain)
                    .foregroundStyle(theme.textBright)
                    .focused($focusedField, equals: .manualName)
                    .padding(12)
                    .background(inputBackground(focused: focusedField == .manualName))
            }

            Button {
                focusedField = nil
                Task {
                    await submitManualConnection()
                }
            } label: {
                submitButtonLabel(title: "Test & Connect", busyTitle: "Testing connection…")
            }
            .buttonStyle(BuddiesPrimaryButtonStyle(theme: theme, isDisabled: isSubmitDisabled))
            .disabled(isSubmitDisabled)
            .padding(.top, 4)
        }
    }

    private func inputBackground(focused: Bool) -> some View {
        let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
        return shape
            .fill(fieldBackground)
            .overlay {
                shape.strokeBorder(
                    focused ? theme.primary.opacity(0.78) : theme.borderSubtle,
                    lineWidth: focused ? 1.5 : 1
                )
            }
            .shadow(
                color: focused ? theme.primary.opacity(0.18) : .clear,
                radius: 5,
                x: 0,
                y: 0
            )
            .animation(.easeInOut(duration: 0.16), value: focused)
    }

    private func submitButtonLabel(title: String, busyTitle: String) -> some View {
        HStack(spacing: 8) {
            if isSubmitting {
                ProgressView()
                    .controlSize(.small)
                    .tint(theme.textOnAccent)
                Text(busyTitle)
            } else {
                Text(title)
            }
        }
        .font(.subheadline.weight(.bold))
        .frame(maxWidth: .infinity)
        .padding(.vertical, 13)
    }

    private func errorBanner(_ display: ErrorDisplay) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: display.symbol)
                .foregroundStyle(theme.danger)
                .font(.body.weight(.semibold))
                .padding(.top, 1)

            VStack(alignment: .leading, spacing: 3) {
                Text(display.title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(theme.danger)
                Text(display.message)
                    .font(.caption)
                    .foregroundStyle(theme.textPrimary.opacity(0.9))
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .padding(12)
        .background(theme.dangerSoft, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(theme.danger.opacity(0.32), lineWidth: 1)
        )
    }

    private var savedServersSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("SAVED SERVERS")
                .font(BuddiesTheme.sectionLabelFont)
                .tracking(0.8)
                .foregroundStyle(theme.textMuted)
                .padding(.horizontal, 4)

            VStack(spacing: 0) {
                ForEach(Array(connection.profiles.enumerated()), id: \.element.id) { index, profile in
                    savedServerRow(profile)
                    if index < connection.profiles.count - 1 {
                        Rectangle()
                            .fill(theme.landingLine)
                            .frame(height: 1)
                            .padding(.leading, 48)
                    }
                }
            }
            .buddiesGlassCard(cornerRadius: 14)
        }
    }

    private func savedServerRow(_ profile: ServerProfile) -> some View {
        let isActive = connection.activeProfile?.id == profile.id
        let isSwitching = switchingProfileId == profile.id

        return Button {
            Task {
                await switchToProfile(profile)
            }
        } label: {
            HStack(spacing: 12) {
                Image(systemName: isActive ? "checkmark.circle.fill" : "server.rack")
                    .font(.title3)
                    .foregroundStyle(isActive ? theme.primary : theme.textSecondary)
                    .frame(width: 28)

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(profile.name)
                            .font(.body.weight(.medium))
                            .foregroundStyle(theme.textBright)
                        if isActive {
                            Text("Active")
                                .font(.caption2.weight(.semibold))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(theme.primarySoft, in: Capsule())
                                .foregroundStyle(theme.primary)
                        }
                    }

                    Text(profile.displayHost)
                        .font(.caption)
                        .foregroundStyle(theme.textSecondary)
                }

                Spacer()

                if isSwitching {
                    ProgressView()
                        .controlSize(.small)
                } else if let lastConnected = profile.lastConnectedAt {
                    Text(lastConnected, style: .relative)
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(isBusy)
    }

    // MARK: - Actions

    private var isBusy: Bool {
        isSubmitting || connection.isConnecting || switchingProfileId != nil
    }

    private func clearErrors() {
        localError = nil
        genericError = nil
    }

    private func submitPairingLink(rawInput: String) async {
        let trimmed = rawInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            localError = .invalidURL
            return
        }

        clearErrors()
        isSubmitting = true
        defer { isSubmitting = false }

        let friendlyName = nonEmpty(pairingName)
        do {
            _ = try await connection.pair(rawInput: trimmed, name: friendlyName)
            finishOnboarding()
        } catch let error as PairingError {
            localError = error
        } catch {
            genericError = error.localizedDescription
        }
    }

    private func submitManualConnection() async {
        let trimmed = manualURLString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let normalizedURL = Self.normalizeManualURL(trimmed) else {
            localError = .invalidURL
            return
        }

        clearErrors()
        isSubmitting = true
        defer { isSubmitting = false }

        let token = nonEmpty(manualToken)
        let friendlyName = nonEmpty(manualName)
        do {
            _ = try await connection.connectManual(
                baseURL: normalizedURL,
                token: token,
                name: friendlyName
            )
            finishOnboarding()
        } catch let error as PairingError {
            localError = error
        } catch {
            genericError = error.localizedDescription
        }
    }

    private func switchToProfile(_ profile: ServerProfile) async {
        clearErrors()
        switchingProfileId = profile.id
        defer { switchingProfileId = nil }

        await connection.selectProfile(profile)
        if let err = connection.lastError, !err.isEmpty {
            genericError = err
            return
        }
        finishOnboarding()
    }

    private func finishOnboarding() {
        if let onPaired {
            onPaired()
        } else if connection.activeProfile != nil {
            dismiss()
        }
    }

    // MARK: - Helpers

    private struct InputHint {
        let text: String
        let symbol: String
        let isWarning: Bool
    }

    private var parsedPairingHint: InputHint? {
        let trimmed = pairingInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        guard let parsed = PairingClient.parse(trimmed) else {
            return InputHint(
                text: "Could not parse a server URL or pairing link.",
                symbol: "exclamationmark.triangle",
                isWarning: true
            )
        }
        switch parsed {
        case .pairingCode(let baseURL, _):
            return InputHint(
                text: "One-time pairing code detected for \(baseURL.host ?? baseURL.absoluteString).",
                symbol: "checkmark.seal",
                isWarning: false
            )
        case .directToken(let baseURL, _):
            return InputHint(
                text: "Access key link detected for \(baseURL.host ?? baseURL.absoluteString).",
                symbol: "key.fill",
                isWarning: false
            )
        case .baseURLOnly(let baseURL):
            return InputHint(
                text: "Server URL detected (\(baseURL.host ?? baseURL.absoluteString)). No pairing code found.",
                symbol: "globe",
                isWarning: false
            )
        }
    }

    private struct ErrorDisplay {
        let title: String
        let message: String
        let symbol: String
    }

    private var activeErrorDisplay: ErrorDisplay? {
        if let localError {
            switch localError {
            case .unauthorized:
                return ErrorDisplay(
                    title: "Authentication Failed",
                    message: localError.errorDescription ?? "Access key was rejected by the server.",
                    symbol: "lock.slash.fill"
                )
            case .pairingExpired:
                return ErrorDisplay(
                    title: "Pairing Link Expired",
                    message: localError.errorDescription ?? "Generate a new pairing QR code on your computer and try again.",
                    symbol: "clock.badge.exclamationmark.fill"
                )
            case .unreachable:
                return ErrorDisplay(
                    title: "Server Unreachable",
                    message: localError.errorDescription ?? "Check that the server is running and you are on the same Tailscale network or LAN.",
                    symbol: "wifi.exclamationmark"
                )
            case .invalidURL:
                return ErrorDisplay(
                    title: "Invalid Address",
                    message: "Enter a valid URL such as https://my-mac.ts.net or http://127.0.0.1:5173.",
                    symbol: "link.badge.plus"
                )
            case .serverError:
                return ErrorDisplay(
                    title: "Server Error",
                    message: localError.errorDescription ?? "The server returned an unexpected error.",
                    symbol: "exclamationmark.triangle.fill"
                )
            }
        }
        if let genericError, !genericError.isEmpty {
            return ErrorDisplay(
                title: "Connection Failed",
                message: genericError,
                symbol: "exclamationmark.circle.fill"
            )
        }
        if let storeError = connection.lastError, !storeError.isEmpty, connection.activeProfile == nil {
            return ErrorDisplay(
                title: "Connection Issue",
                message: storeError,
                symbol: "exclamationmark.circle.fill"
            )
        }
        return nil
    }

    private static func normalizeManualURL(_ raw: String) -> URL? {
        guard !raw.isEmpty else { return nil }
        let candidate: String
        if raw.contains("://") {
            candidate = raw
        } else {
            let lower = raw.lowercased()
            if lower.hasPrefix("localhost")
                || lower.hasPrefix("127.0.0.1")
                || lower.hasPrefix("[::1]")
                || lower.contains(":") {
                candidate = "http://\(raw)"
            } else {
                candidate = "https://\(raw)"
            }
        }
        guard let components = URLComponents(string: candidate),
              let scheme = components.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = components.host,
              !host.isEmpty else {
            return nil
        }
        var origin = URLComponents()
        origin.scheme = scheme
        origin.host = host
        origin.port = components.port
        return origin.url
    }

    private func nonEmpty(_ value: String) -> String? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private func readClipboardString() -> String? {
        #if os(iOS)
        return UIPasteboard.general.string
        #elseif os(macOS)
        return NSPasteboard.general.string(forType: .string)
        #else
        return nil
        #endif
    }

    private var fieldBackground: Color {
        theme.paneBase
    }
}

// MARK: - Bespoke Material 3 Primary CTA Button Style

private struct BuddiesPrimaryButtonStyle: ButtonStyle {
    let theme: ResolvedTheme
    let isDisabled: Bool

    func makeBody(configuration: Configuration) -> some View {
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        let isPressed = configuration.isPressed && !isDisabled

        configuration.label
            .foregroundStyle(isDisabled ? theme.textMuted : theme.textOnAccent)
            .background(
                isDisabled ? theme.elevSurface2 : theme.primary.opacity(isPressed ? 0.88 : 1.0),
                in: shape
            )
            .overlay {
                if !isDisabled {
                    shape
                        .strokeBorder(
                            LinearGradient(
                                stops: [
                                    .init(color: theme.specularTop, location: 0.0),
                                    .init(color: .clear, location: 0.35),
                                ],
                                startPoint: .top,
                                endPoint: .bottom
                            ),
                            lineWidth: 1
                        )
                        .allowsHitTesting(false)
                } else {
                    shape
                        .strokeBorder(theme.borderSubtle, lineWidth: 1)
                        .allowsHitTesting(false)
                }
            }
            .shadow(
                color: isDisabled ? .clear : Color.black.opacity(theme.keyShadowOpacity),
                radius: BuddiesElevation.level2.keyShadowRadius,
                x: 0,
                y: isPressed ? 1 : BuddiesElevation.level2.keyShadowY
            )
            .shadow(
                color: isDisabled ? .clear : theme.primary.opacity(0.28),
                radius: BuddiesElevation.level2.ambientShadowRadius,
                x: 0,
                y: isPressed ? 1.5 : BuddiesElevation.level2.ambientShadowY
            )
            .scaleEffect(isPressed ? 0.985 : 1.0)
            .animation(.easeOut(duration: 0.14), value: isPressed)
    }
}

// MARK: - iOS QR Code Scanner

#if os(iOS)
private struct QRCodeScannerSheet: View {
    let onCodeScanned: (String) -> Void

    @Environment(\.buddiesTheme) private var theme
    @Environment(\.dismiss) private var dismiss
    @State private var permissionDenied = false
    @State private var cameraUnavailable = false
    @State private var torchEnabled = false
    @State private var hasHandledScan = false

    var body: some View {
        NavigationStack {
            ZStack {
                Color.black.ignoresSafeArea()

                if cameraUnavailable {
                    unavailableView(
                        symbol: "camera.fill",
                        title: "Camera Unavailable",
                        message: "This device does not have an available camera. Close this sheet and paste your pairing link instead."
                    )
                } else if permissionDenied {
                    unavailableView(
                        symbol: "camera.metering.none",
                        title: "Camera Access Needed",
                        message: "Enable Camera access in Settings to scan a Buddies pairing QR code."
                    )
                } else {
                    QRScannerCameraView(
                        torchEnabled: torchEnabled,
                        onCodeScanned: { code in
                            guard !hasHandledScan else { return }
                            hasHandledScan = true
                            onCodeScanned(code)
                        },
                        onFailure: { failure in
                            switch failure {
                            case .permissionDenied:
                                permissionDenied = true
                            case .unavailable:
                                cameraUnavailable = true
                            }
                        }
                    )
                    .ignoresSafeArea()

                    reticleOverlay
                }
            }
            .navigationTitle("Scan Pairing QR")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Cancel") {
                        dismiss()
                    }
                    .foregroundStyle(.white)
                }
                if !cameraUnavailable && !permissionDenied {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button {
                            torchEnabled.toggle()
                        } label: {
                            Image(systemName: torchEnabled ? "flashlight.on.fill" : "flashlight.off.fill")
                        }
                        .foregroundStyle(.white)
                        .accessibilityLabel(torchEnabled ? "Turn off flashlight" : "Turn on flashlight")
                    }
                }
            }
            .toolbarBackground(.visible, for: .navigationBar)
            .toolbarColorScheme(.dark, for: .navigationBar)
        }
    }

    private var reticleOverlay: some View {
        VStack(spacing: 24) {
            Spacer()
            RoundedRectangle(cornerRadius: 24, style: .continuous)
                .strokeBorder(Color.white.opacity(0.9), lineWidth: 3)
                .frame(width: 240, height: 240)
                .shadow(color: .black.opacity(0.35), radius: 12)
            Text("Point your camera at the QR code shown in Buddies on your computer.")
                .font(.subheadline.weight(.medium))
                .foregroundStyle(.white)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 32)
                .padding(.vertical, 10)
                .background(.black.opacity(0.45), in: Capsule())
            Spacer()
        }
    }

    private func unavailableView(symbol: String, title: String, message: String) -> some View {
        VStack(spacing: 14) {
            Image(systemName: symbol)
                .font(.system(size: 40))
                .foregroundStyle(.white.opacity(0.8))
            Text(title)
                .font(.headline)
                .foregroundStyle(.white)
            Text(message)
                .font(.subheadline)
                .foregroundStyle(.white.opacity(0.75))
                .multilineTextAlignment(.center)
                .padding(.horizontal, 32)
        }
    }
}

private enum QRScannerFailure: Sendable {
    case permissionDenied
    case unavailable
}

private struct QRScannerCameraView: UIViewRepresentable {
    let torchEnabled: Bool
    let onCodeScanned: @MainActor (String) -> Void
    let onFailure: @MainActor (QRScannerFailure) -> Void

    func makeUIView(context: Context) -> QRScannerPreviewUIView {
        let view = QRScannerPreviewUIView()
        let codeHandler = onCodeScanned
        let failureHandler = onFailure
        view.controller.onCodeScanned = { code in
            Task { @MainActor in
                codeHandler(code)
            }
        }
        view.controller.onFailure = { failure in
            Task { @MainActor in
                failureHandler(failure)
            }
        }
        view.controller.start()
        return view
    }

    func updateUIView(_ uiView: QRScannerPreviewUIView, context: Context) {
        uiView.controller.setTorch(enabled: torchEnabled)
    }

    static func dismantleUIView(_ uiView: QRScannerPreviewUIView, coordinator: ()) {
        uiView.controller.stop()
    }
}

private final class QRScannerPreviewUIView: UIView {
    override class var layerClass: AnyClass {
        AVCaptureVideoPreviewLayer.self
    }

    var previewLayer: AVCaptureVideoPreviewLayer {
        // Guaranteed by `layerClass`.
        layer as! AVCaptureVideoPreviewLayer
    }

    let controller = QRSessionController()

    override init(frame: CGRect) {
        super.init(frame: frame)
        previewLayer.session = controller.session
        previewLayer.videoGravity = .resizeAspectFill
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
}

private final class QRSessionController: NSObject, AVCaptureMetadataOutputObjectsDelegate, @unchecked Sendable {
    let session = AVCaptureSession()
    private let sessionQueue = DispatchQueue(label: "com.buddies.mobile.qr-scanner")
    private var isConfigured = false
    private var hasEmitted = false
    private var activeDevice: AVCaptureDevice?

    var onCodeScanned: (@Sendable (String) -> Void)?
    var onFailure: (@Sendable (QRScannerFailure) -> Void)?

    func start() {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            configureAndStart()
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { [weak self] granted in
                guard let self else { return }
                if granted {
                    self.configureAndStart()
                } else {
                    self.onFailure?(.permissionDenied)
                }
            }
        case .denied, .restricted:
            onFailure?(.permissionDenied)
        @unknown default:
            onFailure?(.unavailable)
        }
    }

    func stop() {
        sessionQueue.async { [weak self] in
            guard let self else { return }
            self.setTorchLocked(enabled: false)
            if self.session.isRunning {
                self.session.stopRunning()
            }
        }
    }

    func setTorch(enabled: Bool) {
        sessionQueue.async { [weak self] in
            self?.setTorchLocked(enabled: enabled)
        }
    }

    private func configureAndStart() {
        sessionQueue.async { [weak self] in
            guard let self else { return }
            if !self.isConfigured {
                guard let device = AVCaptureDevice.default(for: .video) else {
                    self.onFailure?(.unavailable)
                    return
                }
                do {
                    let input = try AVCaptureDeviceInput(device: device)
                    let metadataOutput = AVCaptureMetadataOutput()

                    self.session.beginConfiguration()
                    if self.session.canAddInput(input) {
                        self.session.addInput(input)
                    } else {
                        self.session.commitConfiguration()
                        self.onFailure?(.unavailable)
                        return
                    }

                    if self.session.canAddOutput(metadataOutput) {
                        self.session.addOutput(metadataOutput)
                        metadataOutput.setMetadataObjectsDelegate(self, queue: self.sessionQueue)
                        if metadataOutput.availableMetadataObjectTypes.contains(.qr) {
                            metadataOutput.metadataObjectTypes = [.qr]
                        }
                    } else {
                        self.session.commitConfiguration()
                        self.onFailure?(.unavailable)
                        return
                    }

                    self.session.commitConfiguration()
                    self.activeDevice = device
                    self.isConfigured = true
                } catch {
                    self.onFailure?(.unavailable)
                    return
                }
            }

            if !self.session.isRunning {
                self.hasEmitted = false
                self.session.startRunning()
            }
        }
    }

    private func setTorchLocked(enabled: Bool) {
        guard let device = activeDevice, device.hasTorch else { return }
        do {
            try device.lockForConfiguration()
            device.torchMode = enabled ? .on : .off
            device.unlockForConfiguration()
        } catch {
            // Non-fatal; ignore torch toggle failures.
        }
    }

    func metadataOutput(
        _ output: AVCaptureMetadataOutput,
        didOutput metadataObjects: [AVMetadataObject],
        from connection: AVCaptureConnection
    ) {
        guard !hasEmitted,
              let object = metadataObjects.first as? AVMetadataMachineReadableCodeObject,
              object.type == .qr,
              let value = object.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
              !value.isEmpty else {
            return
        }
        hasEmitted = true
        setTorchLocked(enabled: false)
        session.stopRunning()
        onCodeScanned?(value)
    }
}
#endif
