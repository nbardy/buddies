# Native SwiftUI Mobile App + Kokoro-82M / Parakeet CoreML Voice — Evidence & Handoff

Date: 2026-12-28
Owner thread: `post_01a2bc2b-4c42-75e4-9b34-8741adde0e27` (channel `list_1cbdabf5-a5be-4fad-9203-66bd14ea7b7f`)
Task: `task_01a2bc3d-8234-7400-aacf-1bc717de1178`
Branch: `feat/mobile-native-swiftui` (base `origin/main` `de4694751de37d857d79bb5fe8a2a6c3a105a698`)
Worktree: `/Users/nicholasbardy/git/_wt/mobile-native-swiftui`

## Summary
Built the native SwiftUI iOS 18+ / macOS 15+ Buddies app under `mobile/` (44 Swift source files / 25,289 LOC, 14 Swift Testing files / 3,373 LOC, 94 tests, plus `Buddies.xcodeproj`, `project.yml`, `scripts/generate-xcodeproj.sh`, `scripts/build-ios.sh`, `docs/mobile-native.md`, and `docs/mobile-native-plan.md`) using a 20-agent Helium swarm across 4 waves, followed by an adversarial hardening pass.

## Architecture
- **`BuddiesWire`** (6 files): Exact `Codable` / `Sendable` wire types verified against `shared/src/generated/wire.ts`, `shared/src/conversation.ts`, `shared/src/index.ts`, and `crates/unleashd-server/src/{buddies_routes.rs,ws.rs,events.rs,auth.rs,http_core.rs}`, with forward-compatible `.unknown(...)` decoding, `EncodedRows.decodeRows()`, `RowPatch` row & detail application, and WS v4 frame/close-code (`4426`) classification.
- **`BuddiesCore`** (9 files):
  - `KeychainStore` (`kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`) + `InMemoryCredentialStore`
  - `PairingClient` (QR/deep-link parser + non-redirecting `/__auth/pair` `Set-Cookie: unleashd_auth` capture)
  - `GzipInflate` (system `zlib` RFC-1952 gzip inflation with 64 MiB zip-bomb cap and `Z_BUF_ERROR` spin guard)
  - `BuddiesHTTPClient` (Bearer/cookie auth, ETag `304` cache, multipart uploads, same-origin token guards, path-traversal-safe `/api/serve/` builder)
  - `BuddiesWebSocketClient` (protocol v4, gzipped binary frame inflation, command `ack` correlation, 20s ping keepalive, capped exponential backoff)
  - `@MainActor @Observable` stores: `AppConnectionStore`, `ChannelsStore`, `ConversationsStore` (keeping `streamingText` isolated from settled `messagesByConversation` and non-blocking message refresh tasks), `SearchStore`, `PreferencesStore`.
- **`BuddiesVoice`** (5 files, backed by `FluidAudio v0.18.8` CoreML ANE):
  - `FluidKokoroTTSEngine` (`KokoroAneManager`, `.v3` static-bucket ANE pipeline with `.legacy` fallback, 54 voices, 24 kHz streaming)
  - `FluidParakeetSTTEngine` (`AsrModels` int8 + per-session `SlidingWindowAsrManager` with `.v3` multilingual / `.v2` English)
  - `AudioSessionController` (`AVAudioEngine` 24 kHz PCM playback + mic capture + RMS level metering + iOS `AVAudioSession`)
  - `VoiceCoordinator` (Kokoro playback queue, voice preview, Parakeet dictation via bounded FIFO `AsyncStream<AVAudioPCMBuffer>`, smart audio arbitration pausing TTS on mic start, `MarkdownSpeechSanitizer`).
- **`BuddiesUI` + `App`** (24 Swift files + `Info.plist` + `Buddies.entitlements`):
  - Native `ExpandingTextView` (`UIViewRepresentable` `UITextView` on iOS / `NSViewRepresentable` `NSTextView` on macOS) with `sizeThatFits`, IME-safe cursor preservation during Parakeet dictation, `@mention` autocomplete (`[@Name](buddy:id)`), live `VoiceInputBar` waveform + streaming transcript preview, attachments, and contextual Send/Queue/Interrupt/Stop controls.
  - Full screens: `PairingOnboardingView` (AVFoundation QR camera scanner on iOS + manual Tailscale/LAN), `WorkspaceHomeView`, `ChannelListView`, `ChannelFeedView`, `ThreadView`, `ThreadsInboxView`, `PostRowView` (thread count footer outside message fold, 1-tap Kokoro read-aloud, emoji reactions), `ConversationListView`, `ConversationDetailView` (live streaming bubble, tool-call disclosure cards, queued message promote/cancel, model config sheet), `SearchScreenView`, `SettingsView` (54-voice searchable Kokoro picker with preview + Parakeet settings), `WebFallbackSheet` (non-persistent authenticated `WKWebView` with scheme-checked same-origin guards), and `RootTabView` (`TabView` + deep links + `MiniVoicePlayerBar`).

## Hardening Fixes Applied (from Agent 20 Adversarial Audit)
- Post edit `baseRevision` defaulted to `1` instead of `0` (server rejects `<= 0`) in `ChannelFeedView` and `ThreadView`.
- Audio capture tap moved from unordered per-buffer `Task`s to a bounded FIFO `AsyncStream<AVAudioPCMBuffer>` consumed sequentially by `VoiceCoordinator`.
- Added strict origin (`scheme` + `host` + normalized port) checks before appending `?token=` in `BuddiesHTTPClient.authenticatedURL`, stripped `?token=` from `WebFallbackSheet` URLs and lightbox `ShareLink`, enforced `scheme` + `http`/`https` allowlist in `WebFallbackSheet`, and avoided forward-history loss when session cookie is already set.
- Replaced dead `/expeditions` and `/usage` shortcuts in `SettingsView` with valid routes (`/buddies`, `/`, `/chats`).
- Made `ConversationsStore` `.rewritten`/`.activity` transcript refreshes non-blocking keyed tasks so slow HTTP fetches cannot head-of-line block WS frames, and preserved trailing streamed prose after `.parts`.
- Added `<key>UILaunchScreen</key><dict/>` to `mobile/App/Info.plist`, added `Z_BUF_ERROR` spin guard to `GzipInflate`, fixed `MarkdownSpeechSanitizer` double-underscore emphasis regex around `snake_case`, and marked pure helpers on `AvatarView` and `RelativeTimestampText` `nonisolated`.

## Verification (Xcode 26.0.1 / Build 17A400, via `agent-build`)
Ran `bash mobile/scripts/build-ios.sh --ci` on the final hardened tree:
1. `swift test`: **94/94 tests in 14 suites passed** (`0.437s`), zero warnings (`BuddiesWireTests`: 25, `BuddiesCoreTests`: 25, `BuddiesVoiceTests`: 24, `BuddiesUITests`: 20).
2. `xcodebuild -project mobile/Buddies.xcodeproj -scheme Buddies -destination platform=macOS CODE_SIGNING_ALLOWED=NO build`: **`** BUILD SUCCEEDED **`** (produced validated `Buddies.app` linking all 4 local targets + `FluidAudio 0.18.8`).
3. `swift build --triple arm64-apple-ios18.0-simulator --sdk iPhoneSimulator26.0.sdk`: **`Build complete! (37.35s)`** — all 452 units including every `#if os(iOS)` code path compiled with zero errors/warnings.
4. `swift build --triple arm64-apple-ios18.0 --sdk iPhoneOS26.0.sdk`: **`Build complete! (75.30s)`** — all 452 units compiled for physical iPhone arm64 SDK with zero errors/warnings.

## Verified Limitations / Next Steps
- **No iOS Simulator runtime image installed on this Mac** (`xcrun simctl list runtimes` is empty, so `xcodebuild -destination "generic/platform=iOS Simulator"` marks iOS ineligible until `xcodebuild -downloadPlatform iOS` is run in Xcode Settings). Every `#if os(iOS)` Swift compilation unit was verified directly against both `iPhoneSimulator26.0.sdk` and `iPhoneOS26.0.sdk`.
- **Live CoreML model weight download & device audio verification** (downloading Kokoro-82M + Parakeet TDT CoreML bundles on a physical iPhone and exercising live microphone + speaker playback) was not executed in headless CI; all coordinator/queue/arbitration/sanitization/wire paths are covered by deterministic offline tests.
- **Unwired preference toggles / P2 follow-ups**: `PreferencesStore.autoReadReplies` and `useOnDeviceSTT` are persisted in Settings UI but not yet auto-triggered on incoming messages; `Haptics` does not yet read `preferences.hapticsEnabled` globally; `AudioSessionController` iOS audio-interruption callbacks are not yet piped back to `VoiceCoordinator` UI state; APNs push notifications and `App/Assets.xcassets` app icon are follow-ups.
- **Not pushed to `main`** (committed cleanly on branch `feat/mobile-native-swiftui` in `/Users/nicholasbardy/git/_wt/mobile-native-swiftui`, awaiting owner review/merge approval).

---

## Simulator & TestFlight Pipeline Update (2026-12-28)

Followed `~/git/gsplats_browser/Camera/testflight` (`AIRAW`) and `~/git/car_self_driving/scripts/vision_testflight.sh` patterns:

1. **iOS 26.0.1 Simulator Runtime Installed:**
   - Installed `iOS 26.0.1 (23A8464) - A2E2A06E-F406-42ED-88D4-74486C034CFD` (`arm64`).
   - Added `mobile/scripts/sim-run.sh` (builds `Buddies.xcodeproj` for `iphonesimulator` BEFORE booting the simulator to minimize RAM contention, installs `Buddies.app`, launches `com.bardy.buddies`, and screenshots).
   - Caught & fixed unsigned-simulator `errSecMissingEntitlement (-34018)` in `KeychainStore.swift` (added `#if targetEnvironment(simulator)` `UserDefaults` fallback ONLY on `-34018`; signed devices still strictly use Keychain).
   - Verified live iPhone 17 Pro Simulator launch + clean screenshot at `mobile/dist/ios-simulator-launch.png` (zero errors).

2. **TestFlight Packaging & Bundle ID Registration:**
   - Registered explicit Apple Bundle ID **`com.bardy.buddies`** (ID `5KN587TV6L`, `UNIVERSAL`, Team `HZR3NTL7J5`) via `asc bundle-ids create`.
   - Added opaque 1024×1024 `mobile/App/Assets.xcassets/AppIcon.appiconset/AppIcon-1024.png`, `mobile/App/PrivacyInfo.xcprivacy` (`UserDefaults CA92.1`, `FileTimestamp C617.1`, `SystemBootTime 35F9.1`), `ITSAppUsesNonExemptEncryption = false` + iPhone/iPad orientations in `mobile/App/Info.plist`, `mobile/Config/Config.xcconfig` + `Signing.xcconfig.example` (with local `Signing.xcconfig`, `TestFlightKey.local`, `TestFlightOwner.local` gitignored), updated `mobile/project.yml`, regenerated `mobile/Buddies.xcodeproj` via `xcodegen`, and added `mobile/testflight` (`rehearse`, `archive`, `verify`, `ship`, `status`, `assign`).
   - Ran `cd mobile && ./testflight rehearse 1`:
     - **`Verified unsigned com.bardy.buddies 0.1 (1) · .../dist/testflight-b1.j253lznd/Buddies.xcarchive`** (verified `arm64` iPhoneOS binary, `Assets.car`, `CFBundleIcons`, `PrivacyInfo.xcprivacy`, `Buddies.app.dSYM` DWARF symbols, all usage descriptions, and `ITSAppUsesNonExemptEncryption = false`).
   - Re-ran `swift test`: **94/94 tests in 14 suites passed (`0.344s`)**.

3. **Remaining Two Owner-Side Actions to Finish Live TestFlight Upload:**
   - **One-time App Store Connect App Record (requires Apple ID 2FA web session):** Apple's public REST API does not expose `POST /v1/apps` (`asc web auth status` is currently unauthenticated). Create the App record once in App Store Connect (**Apps → + → New App** → iOS, Name: `Buddies`, Bundle ID: `com.bardy.buddies`, SKU: `BUDDIES-IOS-001`) or run `asc web auth login && asc web apps create --name Buddies --bundle-id com.bardy.buddies --sku BUDDIES-IOS-001`.
   - **Signed Upload (`./testflight ship 1`) from Owner Terminal:** `AuthKey_LFPL7LL8M9.p8` lives in `~/Downloads/`, which macOS TCC blocks from non-interactive background processes. Running `cd /Users/nicholasbardy/git/_wt/mobile-native-swiftui/mobile && ./testflight ship 1` in your interactive Terminal (or moving `AuthKey_LFPL7LL8M9.p8` into `~/.appstoreconnect/private_keys/` and updating `mobile/Config/TestFlightKey.local`) signs with team `HZR3NTL7J5`, uploads Build 1 as **Internal-Only TestFlight**, creates/verifies the owner-only `Buddies · Owner` group, and assigns the build.
