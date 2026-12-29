# Buddies Native Mobile App (SwiftUI + FluidAudio CoreML)

Native multiplatform iOS 18+ / macOS 15+ SwiftUI client (`sh.buddies.mobile`) for Buddies / `unleashd-server`, with on-device Apple Neural Engine (CoreML) text-to-speech and speech-to-text via `FluidAudio v0.18.8`.

> See [mobile-native-plan.md](mobile-native-plan.md) for the initial module interface contract.

---

## Architecture Overview

The app lives under `mobile/` as a local Swift 6.0 package (`BuddiesMobile`) plus a thin multiplatform SwiftUI app target (`Buddies`).

```
mobile/
├── Package.swift                 # Swift 6.0 package (iOS 18+, macOS 15+, FluidAudio 0.18.8)
├── project.yml                   # XcodeGen spec for multiplatform app target
├── scripts/
│   ├── generate-xcodeproj.sh     # Runs xcodegen (or embedded Python 3 fallback)
│   └── build-ios.sh              # Auto-detects Xcode & builds sim / device / macOS / tests
├── App/                          # SwiftUI app entry point, Info.plist, entitlements
├── Sources/
│   ├── BuddiesWire/              # Pure Foundation Codable/Sendable wire types
│   ├── BuddiesCore/              # Keychain, QR pairing, gzip, HTTP/ETag, WS v4, @Observable stores
│   ├── BuddiesVoice/             # FluidAudio Kokoro-82M TTS + Parakeet TDT STT + audio arbitration
│   └── BuddiesUI/                # Cross-platform SwiftUI views, native expanding composer, WKWebView fallback
└── Tests/                        # Unit tests for all four library modules (run on macOS via `swift test`)
```

### Why SwiftUI + FluidAudio CoreML?

Instead of wrapping the React web client in a `WKWebView` or building a custom cross-platform widget tree (such as `keel-ui`), the native client uses SwiftUI + UIKit/AppKit text views + CoreML speech for three practical reasons:

1. **Mobile input & keyboard ergonomics:** `ExpandingTextView` wraps a real `UITextView` on iOS (`NSTextView` on macOS) with intrinsic `sizeThatFits` growth (up to 160 pt before internal scrolling) and UTF-16 caret preservation across external edits like live dictation and `@mention` insertion. It rides iOS keyboard frame transitions natively via `.safeAreaInset(edge: .bottom)` with zero WebView viewport jitter.
2. **Offline, low-latency on-device voice:** Both Kokoro-82M TTS and Parakeet TDT STT execute locally through `FluidAudio` on the Apple Neural Engine. Messages can be dictated and read aloud over cellular or airplane-mode-adjacent Tailscale links without streaming raw audio to a third-party speech API.
3. **Strict concurrency & compile-time isolation:** Wire DTOs are pure `Sendable` values, transport/speech engines are Swift `actor`s, and UI-bound stores are `@MainActor @Observable` classes. Long-tail admin/desktop views (Buddy memory editors, schedules, team permissions, expeditions) remain reachable through the authenticated `WKWebView` `WebFallbackSheet` rather than duplicating every desktop screen prematurely.

---

## Module Breakdown

| Module | Dependencies | Responsibility |
| --- | --- | --- |
| `BuddiesWire` | `Foundation` | `Codable`/`Sendable`/`Equatable` mirrors of `shared/src/generated/wire.ts`: `CommonTypes`, `BuddyModels`, `ChannelModels`, `ConversationModels`, `WebSocketFrames`, `SearchAndExpeditionModels`. Unknown enum discriminants decode to `.unknown(...)` for forward compatibility. |
| `BuddiesCore` | `BuddiesWire`, `Security`, `zlib` | `KeychainStore`, `PairingClient` (QR/deep-link parser & `/__auth/pair` exchange), `GzipInflate` (`inflateInit2_` RFC-1952 with 64 MiB safety cap), `BuddiesHTTPClient` (ETag caching + multipart uploads), `BuddiesWebSocketClient` (protocol v4, correlated acks, keepalive, backoff), and `@Observable` state stores (`AppConnectionStore`, `ChannelsStore`, `ConversationsStore`, `SearchStore`, `PreferencesStore`). |
| `BuddiesVoice` | `FluidAudio` (`0.18.8`), `AVFoundation`, `Accelerate` | `VoiceModels` (`MarkdownSpeechSanitizer`, 54-voice catalog), `AudioSessionController`, `FluidKokoroTTSEngine` (`TTSSynthesizing`), `FluidParakeetSTTEngine` (`STTTranscribing`), and `VoiceCoordinator` (queue + playback/capture arbitration). Protocols allow deterministic offline unit tests with mocks. |
| `BuddiesUI` | `BuddiesWire`, `BuddiesCore`, `BuddiesVoice`, `SwiftUI`, `WebKit` | `ExpandingTextView`, `NativeComposerBar` (a reply-model chip per @mentioned Buddy, sent as `mentionConfigs` like the desktop composer), `MentionAutocompleteBar`, `ModelConfigSheet` (the one provider/model/reasoning picker, shared by mention chips and conversation Model Settings), `VoiceInputBar`, `MiniVoicePlayerBar`, `MarkdownRenderer`, `AvatarView`, `PairingOnboardingView`, `SettingsView`, `WebFallbackSheet`, and channel/conversation/search screens. |

---

## Shared message views

Use `MessageRowView` and `MessageHeader` for a post or transcript entry. Both use the same
avatar column, author and timestamp. Keep domain actions in the row's body and footer.
`ConversationTranscriptPresentation` groups adjacent assistant messages before rendering.
Put tools in the reply's `MessageActivity` disclosure. Leave questions and failure explanations
visible when it is closed. Scope disclosure and read-aloud state to the conversation and reply.

`FeedScroll` follows the bottom of a DM, channel or thread until the reader moves up.
`PostSubmission` owns sending from channels, threads, task comments and Home. A successful
send clears only the submitted draft. Direct chats use the conversation queue and its interrupt
command. Reloading history fetches messages without resending anything. Retrying a reply sends
the eligible unanswered owner text and leaves any new draft alone.

Chats and Buddy DMs share `ConversationToolbar` and `ConversationComposer`. The title opens
model settings and is the only place for the current model. In the chat gallery, a turn
with an observed model and no token counts must leave no extra model strip.

Keep the queue in the scrolling transcript. Four long waiting messages should still take
one line, even with a message already sending. Tap the count to manage the queue, then tap
a preview to read the full message. Promote, cancel and clear belong inside the sheet.
The preview uses `ChannelFeedHelpers.plainSnippet` so an image path cannot take over a row.

The input and a two-line error, when present, stay together. Typing and dictation share
the same space. Starting dictation resigns keyboard focus. Insert leaves it closed until
the owner taps the draft.

In the iPhone `chat` gallery, stage a photo and a multiline draft while a turn runs. Check the
keyboard, then record, insert and edit again. The action row must stay visible and the draft
must scroll. See `queueSummary` and `failedVoiceUpload` for the queue and recovery cases.

For regression coverage see `conversationHistoryRecovery`, `unansweredDirectMessage`,
`receiptsOncePerReply` and `draftEditedDuringUpload`. The debug gallery's `chat`, `channel`,
`thread` and `home` screens use the production views with sample content.

## Mobile Threads

The native tabs are Home, Channels, Threads and Search. Threads opens across all projects. Home and Channels open the current project's threads. Switching the inbox filter leaves the project picked in Channels alone. Each row links to its own project, channel and root. Buddy DMs and existing chat links still open their transcripts. Search looks up channels and posts in the selected project.

Incoming requests to the owner sort first among loaded threads, then unread threads, then the most recent activity within each group. The badge counts unread threads across projects. A row counts unread replies, or total replies when caught up. The list never advances read cursors. Thread detail marks through the latest reply when its end is visible in the active scene. A server silence notice takes precedence over a live reply indicator.

The global inbox uses `GET /api/buddies/threads` and `GET /api/buddies/responding`. A 404 on the global threads route enables compatibility with older servers, loading up to four project pages concurrently. Each endpoint starts with 30 rows. Show older threads increases the limit up to the server maximum of 200. The project selector and Search can narrow a longer history. Older servers omit the exact unread count, so a capped unread tail with older history displays “20+ unread”. The hidden count includes read history.

Use `--debug-gallery threads` for All projects and `--debug-gallery projectthreads` for the Channels stack in a Debug build. Both start the production tab shell with sample posts on an isolated loopback server.

## Wire Protocol Parity (`crates/unleashd-server`)

The client mirrors the existing Rust server contract defined in `shared/src/generated/wire.ts` and `crates/unleashd-server/src/`:

### WebSocket Protocol v4
- **Endpoint:** `ws(s)://<host>/ws?protocol=4&limit=80` with `Authorization: Bearer <token>` and/or `Cookie: unleashd_auth=<cookie>`.
- **Version check:** `PROTOCOL_VERSION = 4`; mismatch close code `4426` is classified into `.skew` / `.outdated` (`.protocolOutdated(serverVersion:)`) so the UI prompts appropriately instead of looping.
- **Compressed binary frames:** Accepts both `.string` and `.data` frames. Binary payloads beginning with gzip magic bytes (`0x1f 0x8b`) are inflated via system `zlib` (`inflateInit2_(&stream, 15 + 32, ...)`) with a **64 MiB** output cap in `GzipInflate`.
- **Correlated commands:** `sendCommand(_:timeout:)` registers a `commandId` continuation resolved when the matching `.ack` frame arrives (or fails cleanly on timeout/disconnect).
- **Liveness & reconnect:** Sends WebSocket keepalive pings every `20s` (with `10s` timeout) to detect half-open mobile links, and reconnects with exponential backoff (`0.5s` initial, capped at `15s`, up to `20%` jitter).
- **Streaming isolation:** In-flight token deltas live in `ConversationsStore.streamingText[id]` rather than mutating the settled transcript array mid-stream, matching the web client invariant in `AGENTS.md`.

### REST Endpoints (`BuddiesHTTPClient`)
All GET endpoints that support caching send `If-None-Match` and reuse the cached body on HTTP `304 Not Modified`.

- **Overview & catalog:** `GET /api/buddies/overview`, `GET /api/buddies/unread`, `GET /api/buddies/{id}`, `GET /api/provider-catalog`
- **Channels & posts:** `GET/POST /api/buddies/workspaces/{workspaceId}/channels`, `POST /api/buddies/channels/{channelId}/{archive,rename}`, `GET/POST /api/buddies/channels/{channelId}/posts`, `PATCH /api/buddies/posts/{postId}`, `GET /api/buddies/posts/{postId}/thread`, `GET /api/buddies/threads/seats`, `GET /api/buddies/workspaces/{workspaceId}/threads`, `POST /api/buddies/posts/{postId}/{reaction,retry}`, `GET /api/buddies/channels/{channelId}/responding`, `POST /api/buddies/read`, `POST /api/buddies/channels/{channelId}/media` (multipart)
- **Direct Buddy chats:** `POST /api/buddies/{buddyId}/direct`, `GET /api/buddies/{buddyId}/direct/chain`, `POST /api/buddies/{buddyId}/direct/new-chat`, `POST /api/buddies/{buddyId}/wake`
- **Conversations & files:** `GET /api/conversations`, `GET /api/conversations/{id}`, `GET /api/conversations/{id}/messages`, `POST /api/upload` (multipart), authenticated `/api/serve/<path>` URL builder
- **Search & expeditions:** `GET /api/buddies/workspaces/{workspaceId}/search`, `GET /api/expeditions`

### Pairing & Auth (`/__auth/pair`)
`PairingClient.parse(_:)` accepts:
- `https://<host>/__auth/pair?code=<code>` (QR code URL)
- `buddies://pair?url=<encoded-host>&code=<code>` or `&token=<token>` (deep link)
- `https://<host>/?token=<token>` (direct token link)
- Bare `https://<host>` URL plus manual access key

When exchanging a one-time pairing code, `PairingClient.exchangePairingCode` calls `GET /__auth/pair?code=<code>` **without following redirects** so it can capture `Set-Cookie: unleashd_auth=...` directly from the `302` response. Credentials are persisted in Apple Keychain (`KeychainStore`) via `Security.framework`, with `InMemoryCredentialStore` used in unit tests.

---

## On-Device CoreML Voice Architecture

Powered by [`FluidAudio`](https://github.com/FluidInference/FluidAudio.git) pinned at **`0.18.8`** (`mobile/Package.resolved`).

### Text-to-Speech: Kokoro-82M (`FluidKokoroTTSEngine`)
- Uses `KokoroAneManager(variant: .english, defaultVoice: defaultVoice, version: .v3)` with `initialize(preloadVoices: nil, prewarm: .stages)` to run the `.v3` ANE static-bucket pipeline.
- Falls back to `version: .legacy` (with `prewarm: []`) if `.v3` initialization fails with a non-download, non-missing-voice error.
- Exposes all **54 English voice packs** (`KokoroAneConstants.englishVoices`, default `"af_heart"`) with curated featured voices in `KokoroVoiceOption.featured`.
- Streams **24 kHz mono fp32 PCM** chunks (`synthesizeStreaming(text:voice:speed:)`, speed clamped to `0.5...2.0`) directly into `AudioSessionController`'s `AVAudioPlayerNode` queue.
- Text is passed through `MarkdownSpeechSanitizer` before synthesis so fenced code blocks, URLs, and markdown syntax read naturally.

### Speech-to-Text: Parakeet TDT (`FluidParakeetSTTEngine`)
- Loads `AsrModels.downloadAndLoad(version: .v3, encoderPrecision: .int8, progressHandler: ...)` (default multilingual 0.6B v3; English-only `.v2` is also selectable via `ParakeetModelChoice`).
- Streams live `AVAudioPCMBuffer` microphone frames into `SlidingWindowAsrManager(config: .default)`.
- Emits `TranscriptionUpdate` events containing both volatile and confirmed transcripts (preserving window-seam edits across sliding windows) while `AudioSessionController` reports normalized RMS levels (`0...1`) for waveform bars.

### First-Launch Model Download & Lifecycle
- Neither model is bundled in the app binary. On first use (or manually from **Settings → Voice**), `FluidAudio` downloads and caches CoreML weights on-device.
- Download progress is surfaced via `VoiceEngineStatus.downloading(progress:)` followed by `.loading` and `.ready`. Models can be unloaded from Settings to reclaim memory.
- Unit tests never download model weights; they inject mock `TTSSynthesizing` and `STTTranscribing` implementations into `VoiceCoordinator`.

### Audio Arbitration (`VoiceCoordinator`)
- Starting dictation automatically pauses active Kokoro-82M playback and switches iOS `AVAudioSession` to `.playAndRecord` (`[.defaultToSpeaker, .allowBluetooth]`).
- Playback uses `.playback` and handles system audio interruptions.
- Stopping or cancelling dictation tears down the microphone tap and stream task cleanly before returning the final transcript for insertion into `ExpandingTextView`.

---

## Build & Run (Xcode 26)

### Prerequisites
- macOS 15+ with Xcode 26 (`Xcode 26.0.1` / Build `17A400`, Swift `6.2` verified locally at `/Users/nicholasbardy/Applications/Developer-26.0.1/Xcode.app`).
- Python 3 (only needed if `xcodegen` is unavailable when regenerating `Buddies.xcodeproj`).
- Optional: `xcodegen` (`2.44.1` installed locally at `/opt/homebrew/bin/xcodegen`).

### Generate the Xcode Project
```bash
bash mobile/scripts/generate-xcodeproj.sh
```
This uses `xcodegen generate --spec project.yml` when `xcodegen` is installed and `mobile/App/BuddiesApp.swift` is present; otherwise it runs an embedded deterministic Python 3 generator that writes `mobile/Buddies.xcodeproj/project.pbxproj` and the shared scheme `mobile/Buddies.xcodeproj/xcshareddata/xcschemes/Buddies.xcscheme`. Pass `--python` to force the embedded generator.

### Build & Test Script
`mobile/scripts/build-ios.sh` auto-detects `DEVELOPER_DIR` (checking the environment, `xcode-select`, `/Applications/Xcode*.app`, and `$HOME/Applications/*/Xcode*.app`) and writes build artifacts to the gitignored `mobile/.derived-data/` directory.

```bash
mobile/scripts/build-ios.sh --status        # Active job, pending requests and last RC
mobile/scripts/build-ios.sh --filter BuddiesUITests
mobile/scripts/build-ios.sh --test          # Full SwiftPM suite on macOS
mobile/scripts/build-ios.sh --rc            # Release tests + unsigned iOS device build
bash mobile/scripts/build-ios.sh --macos    # macOS companion build (unsigned)
bash mobile/scripts/build-ios.sh --sim      # iOS Simulator build (generic/platform=iOS Simulator)
bash mobile/scripts/build-ios.sh --device   # iOS Device build (generic/platform=iOS, unsigned)
bash mobile/scripts/build-ios.sh --all      # Run all four sequentially
```

Run the script directly with Git and uv installed. It admits one build at a time across
linked worktrees in submission order. Only the front request asks agent-build for host
resources (three CPU cores, 1.5 GiB of startup memory). The Swift and Xcode job counts
follow the granted CPU budget. Each stage has its own host time limit. The mobile queue
keeps the same order across stages. A caller already holding an agent-build slot is rejected
to avoid a lock inversion. Direct Xcode and SwiftPM calls bypass this queue.

Use a focused test in each feature worktree. Identical pending or running `--test`,
`--filter PATTERN` and `--rc` checks on the same clean commit and matching settings share
the first caller's verdict, including failures. No completed result is reused. Dirty
checks and requests for local products such as `--sim` always get their own turn.
Pass `-c Release` for Xcode Release builds, or override `DEVELOPER_DIR` and
`DERIVED_DATA_PATH` in the environment.

The integrator submits `--rc` once on the integrated commit. Keep `mobile/` clean while
it waits and runs. A changed revision or modified mobile tree invalidates the verdict.
The terminal and local macOS notifications report the pending commit and its result
(desktop alerts are suppressed in CI). `--status` works from any linked checkout and
shows the last RC with its commit and time. An RC never signs or uploads anything.
Simulator, gallery and TestFlight build phases use the same queue. Apple processing
and distribution happen outside the build lock.

Run `uv run --offline --no-project python mobile/scripts/test_build_queue.py` to exercise
the queue with isolated tools and two linked worktrees.

### Running on Targets
- **iOS Simulator:** Open `mobile/Buddies.xcodeproj` in Xcode 26, select the `Buddies` scheme and an iOS 18+ Simulator destination, then Run (`⌘R`). If no Simulator runtime is installed yet, download one first:
  ```bash
  DEVELOPER_DIR=/Users/nicholasbardy/Applications/Developer-26.0.1/Xcode.app/Contents/Developer \
    xcodebuild -downloadPlatform iOS
  ```
- **Physical iPhone (signing):** Select the `Buddies` target → **Signing & Capabilities**, choose your Apple Developer Team (automatic signing is enabled with bundle ID `sh.buddies.mobile`), connect your iPhone, and Run. Use an Apple Silicon device (iPhone 13/14+ recommended) for fast ANE CoreML inference.
- **macOS companion:** Select **My Mac** as the destination in the same `Buddies` scheme and Run. Note that the generated single-target project supports both iOS and macOS (`SDKROOT = auto`, `SUPPORTED_PLATFORMS = "iphoneos iphonesimulator macosx"`, `SUPPORTS_MACCATALYST = NO`).

### Tailscale Pairing Flow
1. Start `unleashd-server` on your Mac with Tailscale (HTTPS via `tailscale serve` or MagicDNS recommended; see [auth.md](auth.md)).
2. In the Buddies web UI, open mobile pairing to generate a QR code (`https://<tailnet-host>/__auth/pair?code=...`).
3. On iPhone, launch Buddies and scan the QR code (or paste the pairing URL / `buddies://pair?...` deep link, or enter the server URL and access key manually).
4. Once `GET /__auth/pair` captures the `unleashd_auth` session cookie and health check succeeds, credentials are stored in Keychain and the WebSocket v4 feed connects automatically.

---

## Known Limitations & Next Steps

- **iOS Simulator runtime not pre-installed locally:** `xcrun simctl list runtimes` is currently empty under Xcode 26.0.1 on this workstation. Generic Simulator builds (`--sim`) compile against the SDK, but launching a Simulator requires running `xcodebuild -downloadPlatform iOS` (or installing via Xcode → Settings → Components).
- **No APNs push notifications yet:** Updates arrive over the active WebSocket v4 connection while the app is open (with fast reconnect on foreground). Background wake/push notifications require an Apple Developer push entitlement and server-side APNs relay.
- **No durable offline outbound queue:** Optimistic posts and queued messages live in memory while connected; drafts/sends created while fully offline are not yet persisted to disk for automatic replay on reconnect.
- **Shared multiplatform entitlements file:** `project.yml` and the generated `.xcodeproj` currently point both iOS and macOS configurations to `App/Buddies.entitlements`. If platform-specific capabilities diverge (for example, macOS App Sandbox keys vs. iOS Push/Universal Links), split into per-SDK entitlements via `CODE_SIGN_ENTITLEMENTS[sdk=macosx*]` and `CODE_SIGN_ENTITLEMENTS[sdk=iphone*]`.
- **Web fallback for desktop/admin views:** Buddy memory editing, schedules, team permissions, and full expedition inspection still open inside `WebFallbackSheet` (`WKWebView`) rather than dedicated native views.
- **App icon & accent assets:** `project.yml` intentionally omits `ASSETCATALOG_COMPILER_APPICON_NAME` / `ASSETCATALOG_COMPILER_GLOBAL_ACCENT_COLOR_NAME` until `App/Assets.xcassets` is added, keeping Xcode 26 builds warning/error-free.


## iOS Simulator & Internal TestFlight Workflow

### Run on iOS Simulator (with live screenshot)
```bash
bash mobile/scripts/sim-run.sh mobile/dist/ios-simulator-launch.png
```
Builds `Buddies.xcodeproj` for `iphonesimulator` before booting the simulator (avoiding memory contention), installs `com.bardy.buddies`, launches it, and saves a PNG screenshot.

### Internal-Only TestFlight (`mobile/testflight`)
Modeled on `AIRAW`'s `Camera/testflight` release gate (bundle ID `com.bardy.buddies`, `ITSAppUsesNonExemptEncryption = false`, `testFlightInternalTestingOnly = true`, owner-only `Buddies · Owner` internal group):

1. Configure local gitignored files under `mobile/Config/`:
   - `Signing.xcconfig`: `DEVELOPMENT_TEAM = <10-char Team ID>`
   - `TestFlightKey.local`: absolute path to `AuthKey_<KEY_ID>.p8` (0400/0600, outside repo; prefer `~/.appstoreconnect/private_keys/` over TCC-protected `~/Downloads/`)
   - `TestFlightOwner.local`: owner App Store Connect tester email
2. Rehearse an unsigned Release archive locally:
   ```bash
   cd mobile && ./testflight rehearse 1
   ```
3. Ensure the App Store Connect app record for `com.bardy.buddies` exists (one-time web UI **Apps → + → New App** or `asc web auth login && asc web apps create --name Buddies --bundle-id com.bardy.buddies --sku BUDDIES-IOS-001`).
4. Ship an internal-only TestFlight build:
   ```bash
   cd mobile && ./testflight ship 1
   ```
   Use `./testflight status 1` or `./testflight assign 1` to resume checking processing or group assignment without re-uploading.
