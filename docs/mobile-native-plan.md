# Buddies Native Mobile App (SwiftUI + FluidAudio CoreML) — Architecture & Interface Contract

Authoritative shared spec for all targets in `mobile/`.

## Platforms & Toolchain
- Swift 6.0 (`// swift-tools-version: 6.0`), Xcode 26.0.1 (`iOS 18.0+`, `macOS 15.0+`).
- Strict concurrency enabled (`Sendable` on all wire/value types; `@MainActor @Observable` on UI-bound stores; `actor` for engines & transport).
- Dependency: `FluidAudio` (`https://github.com/FluidInference/FluidAudio.git`, from `0.18.8`).
- Every UI file MUST compile cleanly on BOTH **iOS (`iphonesimulator` / `iphoneos`)** and **macOS (`arm64-apple-macosx`)** using `#if os(iOS)` / `#if os(macOS)` where UIKit/AppKit APIs differ. Run `mobile/scripts/build-ios.sh --all` for the full cross-platform check through the [shared build queue](mobile-native.md#build--test-script).

---

## Module 1: `BuddiesWire` (`mobile/Sources/BuddiesWire/`)
Pure `Foundation`, zero external dependencies. Every type is `public`, `Codable`, `Sendable`, `Equatable` (and `Identifiable`/`Hashable` where natural).

### Exact Wire Conventions
- Server JSON is `camelCase`. Missing optional keys decode as `nil` (the server omits `None` via `skip_serializing_if = "Option::is_none"`, and explicitly nullable fields may be `null`).
- Unknown enum discriminants for forward-compat types (`ContentPart`, `ExpeditionStatus`, `RowKind`, `BuddyFrame`, `ServerFrame`) MUST decode gracefully into an `.unknown(...)` case rather than throwing and dropping the whole list/page!
- Timestamps:
  - Buddies domain (`Post.createdAt`, `Buddy.createdAt`, `Channel.createdAt`, etc.) use **ISO-8601 strings** (keep as `String` + helper `var createdDate: Date?` using `BuddiesDateCoding`).
  - Conversation rows (`ConversationRow.createdAt`, `activityAt`, `RowCursor.activityAt`, `MobilePairing.expiresAt`) use **epoch milliseconds (`Double`)**.
  - Conversation messages (`ConversationMessage.timestamp`, `completedAt`, `QueuedMessage.queuedAt`, `SubAgent.startedAt`) may be ISO-8601 strings or epoch ms — decode via `FlexibleTimestamp` (`Date`).

### Required Public Types by File
1. `CommonTypes.swift`:
   - `public enum BuddiesDateCoding` (shared ISO8601 + epoch-ms parsers + `JSONDecoder`/`JSONEncoder` factories `makeDecoder()`, `makeEncoder()`).
   - `public enum Actor: Codable, Sendable, Equatable, Hashable` (`owner`, `buddy(id: String)`, `system`, `unknown(String)` — tagged `"kind"` with `"owner" | "buddy" | "system"`, `"id"` for buddy).
   - `public struct Cursor: Codable, Sendable, Equatable, Hashable { public var ord: String }`.
   - `public struct Mention: Codable, Sendable, Equatable, Hashable { public var kind: String; public var id: String? }`.
   - `public struct ModelSelection: Codable, Sendable, Equatable, Hashable` (enum: `default`, `model(id: String)`, `exact(id: String)` — tagged `"kind"` or check `shared/src/generated/wire.ts` exact representation!).
   - `public struct ReasoningSelection: Codable, Sendable, Equatable, Hashable`.
   - `public struct ConversationConfig: Codable, Sendable, Equatable, Hashable { public var provider: String; public var model: ModelSelection; public var reasoningEffort: ReasoningSelection }`.
   - `public struct ConversationConfigState: Codable, Sendable, Equatable, Hashable { public var config: ConversationConfig; public var revision: Int; public var resolution: ResolvedExecutionConfig? }`.
   - `public struct ResolvedExecutionConfig` / `ProviderTurnUsage` / `JSONValue` (generic `Sendable`, `Codable`, `Equatable`, `Hashable` JSON AST for arbitrary tool inputs / details).
2. `BuddyModels.swift`:
   - `Workspace`, `Buddy`, `BuddyStatus`, `TaskCount`, `WorkspaceRoster`, `BuddyDetail`, `TaskSummary`, `TaskDetail`, `TaskDetailResponse`, `Schedule`, `Run`, `RunStatus`, `RunWaiting`, `Doc`, `DocKind`, `ProviderCatalog`, `CatalogProvider`, `CatalogModel`.
3. `ChannelModels.swift`:
   - `ChannelKind` (`public(name: String, purpose: String)`, `direct(members: [Actor])`, `task(taskId: String)`), `Channel`, `PostKind` (`inform`, `request`), `RequestState`, `PostReaction`, `Post`, `PostPage`, `ThreadStat`, `ChannelPage`, `ThreadPage`, `Responding`, `ChannelUnread`, `ThreadUnread`, `OwnerUnread`, `FollowedThread`, `FollowedThreads`, `DirectChain`, `ChannelResponse`, `ThreadSeat`, `ThreadSeatsResult`, `ReplyRetryResult`, `MediaFile`, `BuddyMediaResult`, `CreatePostRequest`, `CreateChannelRequest`, `ReactRequest`.
4. `ConversationModels.swift`:
   - `RunState` (`idle`, `queued`, `running`, `streaming`), `RowKind` (`chat`, `buddy(buddyId, workspaceId, visibility)`, `builder`, `worker(swarmId, workerId, role)`), `ConversationRow`, `RowCursor`, `EncodedRows` (with `public func decodeRows() throws -> [ConversationRow]`), `ConversationListPage`, `ContentPart` (`text`, `tool`, `question`, `buddyBuilderResult`, `buddyWorkerThread`, `expedition`, `swarmLaunch`, `unknown`), `MessageBody` (`text(String)`, `parts([ContentPart])`, plus `var plainText: String`), `ConversationMessage`, `MessagePage`, `SubAgent`, `QueuedMessage`, `TurnObservation`, `TurnAttemptSnapshot`, `ConversationDetail`, `RowPatch` (with `apply(to: ConversationRow)` and `apply(to: ConversationDetail)`).
5. `WebSocketFrames.swift`:
   - `PROTOCOL_VERSION = 4`, `PROTOCOL_MISMATCH_CLOSE_CODE = 4426`.
   - `ChannelThreads` (`all`, `ids([String])`), `BuddyFrame` (`buddyArchived(buddyId:)`, `buddiesChanged`, `channelChanged(channelId:threads:)`).
   - `ClientMessage` (`createConversation`, `setConversationConfig`, `stopConversation`, `deleteConversation`, `setConversationDone`, `queueMessage`, `interruptAndSend`, `cancelQueuedMessage`, `clearQueue`, `promoteQueuedMessage`).
   - `CommandError`, `AckResult` (`created(rows:)`, `accepted`, `rejected(conversationId:error:)`).
   - `ServerFrame` (`hello`, `rows`, `removed`, `ready`, `patch`, `ack`, `message`, `chunk`, `messageComplete`, `error`, `buddy(BuddyFrame)`, `skew(serverVersion: Int)`, `unknown(type: String)`).
   - `public enum SocketCloseAction: Equatable, Sendable { case dropped; case skew(serverVersion: Int); case outdated(serverVersion: Int) }` + `classifySocketClose(code:reason:)`.
6. `SearchAndExpeditionModels.swift`:
   - `SearchResults` (Buddy workspace search), `GlobalSearchResponse` (`/api/search`), `MobileAccess`, `MobilePairing`, `ExpeditionRow`, `ExpeditionView`, `ExpeditionStep`, `ExpeditionQuestion`, `UploadResponse` (`/api/upload`).

**CRITICAL RULE for Wire Agents:** Always verify exact field names & serde tags directly against `/Users/nicholasbardy/git/_wt/mobile-native-swiftui/shared/src/generated/wire.ts` and `crates/unleashd-server/src/`! Do NOT guess any field name.

---

## Module 2: `BuddiesCore` (`mobile/Sources/BuddiesCore/`)
Depends on `BuddiesWire`.

### Auth & Transport
- `KeychainStore.swift`:
  - `public struct ServerProfile: Codable, Sendable, Equatable, Identifiable` (`id: UUID`, `name: String`, `baseURL: URL`, `token: String?`, `cookieHeader: String?`, `lastConnectedAt: Date?`).
  - `public protocol CredentialStoring: Sendable` + `public final class KeychainStore: CredentialStoring, Sendable` (using Apple `Security` framework `SecItem*` with fallback in-memory `InMemoryCredentialStore` for tests).
- `PairingClient.swift`:
  - Parses QR / deep link URLs: `https://<host>/__auth/pair?code=<c>`, `https://<host>/?token=<t>`, `buddies://pair?url=...&code=...`, or raw base URL + token.
  - Exchanges `/__auth/pair?code=<c>` via `URLSession` (capturing `Set-Cookie: unleashd_auth=...` without following redirects or inspecting response cookies) to extract the persistent auth token/cookie!
  - Verifies connection health against `GET /api/buddies/overview` or `GET /api/provider-catalog`.
- `GzipInflate.swift`:
  - `public enum GzipInflate { public static func gunzip(_ data: Data) throws -> Data }`.
  - Uses system `zlib` (`import zlib` — ships on iOS & macOS) to inflate RFC-1952 gzip streams (`inflateInit2_(&stream, 15 + 32, ...)`) with safe memory cap (e.g. 64 MB max output to prevent zip-bomb OOM).
- `BuddiesHTTPClient.swift`:
  - `public actor BuddiesHTTPClient` configured with `baseURL: URL`, `authToken: String?`, `sessionCookie: String?`, `URLSession`.
  - Sends `Authorization: Bearer <token>` (and/or `Cookie: unleashd_auth=<cookie>`).
  - Supports ETag caching (`If-None-Match` + `304 Not Modified` returning cached body) on GET endpoints.
  - Full async API methods covering:
    - Overview / Workspaces / Buddies: `fetchOverview()`, `fetchUnread()`, `fetchBuddy(id:)`, `fetchProviderCatalog()`
    - Channels & Posts: `fetchChannels(workspaceId:)`, `createChannel(workspaceId:name:purpose:)`, `fetchChannelPosts(channelId:before:limit:)`, `createPost(channelId:body:replyToId:broadcast:kind:key:)`, `editPost(postId:body:)`, `fetchThread(postId:before:limit:)`, `fetchFollowedThreads(workspaceId:limit:)`, `react(postId:emoji:remove:)`, `retryReply(postId:)`, `fetchResponding(channelId:)`, `markRead(channelId:threadId:ord:)`, `uploadChannelMedia(channelId:filename:mimeType:data:)` (multipart/form-data), `openBuddyDirect(buddyId:)`, `fetchDirectChain(buddyId:)`, `newBuddyDirectChat(buddyId:)`
    - Conversations: `fetchConversations(limit:before:)`, `fetchConversationDetail(id:)`, `fetchMessages(conversationId:afterSeq:limit:)`, `uploadAttachment(filename:mimeType:data:)`
    - Search & Expeditions: `searchWorkspace(workspaceId:query:)`, `searchConversations(query:)`, `fetchExpeditions()`
    - Authenticated URL builder for media images & `WebFallbackSheet`.
- `BuddiesWebSocketClient.swift`:
  - `public enum WebSocketConnectionState: Sendable, Equatable { case disconnected, connecting, connected, reconnecting(attempt: Int), protocolOutdated(serverVersion: Int), authFailed }`
  - `public actor BuddiesWebSocketClient` using `URLSessionWebSocketTask`:
    - Connects to `ws(s)://<host>/ws?protocol=4&limit=80` with `Authorization: Bearer <token>` / `Cookie` headers.
    - Handles BOTH `.string(String)` and `.data(Data)` (detecting gzip magic bytes `0x1f 0x8b` and inflating via `GzipInflate.gunzip`).
    - Exposes `public var frames: AsyncStream<ServerFrame>` and `public var states: AsyncStream<WebSocketConnectionState>`.
    - Correlated command sender: `public func sendCommand(_ message: ClientMessage, timeout: Duration) async throws -> AckResult` (registers `commandId` continuation, resolves on matching `.ack`, handles timeout & disconnect cleanly) + fire-and-forget `public func send(_ message: ClientMessage) async throws`.
    - Exponential backoff reconnect (0.5s → 1s → 2s → 4s → 8s → 15s max + jitter), periodic WebSocket ping, graceful disconnect & reconnect-on-foreground (`reconnectNow()`).

### State Stores (`mobile/Sources/BuddiesCore/State/`)
All `@MainActor @Observable public final class`:
- `AppConnectionStore`: owns active `ServerProfile`, `BuddiesHTTPClient`, `BuddiesWebSocketClient`, `connectionState`, `workspaces: [WorkspaceRoster]`, `selectedWorkspaceId: String?`, `unread: OwnerUnread?`, `providerCatalog: ProviderCatalog?`, `archivedBuddyIds: Set<String>`, `defaultCwd: String`, `lastError: String?`. Routes incoming WS frames to `ConversationsStore` and `ChannelsStore`.
- `ChannelsStore`: owns channels by workspace, posts by channel (with cursor pagination), threads by rootPostId, followed threads, responding indicators by channel, optimistic post sending with idempotency key, reaction toggling, read-marking, debounced WS `channel_changed` / `buddies_changed` invalidation.
- `ConversationsStore`: owns ordered `rows: [ConversationRow]` + `rowById: [String: ConversationRow]`, `hasMore`/`nextCursor`, `details: [String: ConversationDetail]`, `messages: [String: [ConversationMessage]]` + `epochs: [String: Int]`, `streamingText: [String: String]` (kept out of transcript array mid-stream, matching AGENTS.md!), `inFlightCommands: Set<String>`. Handles `hello`, `rows`, `removed`, `ready`, `patch`, `message`, `chunk`, `messageComplete`, `sendMessage`, `interruptAndSend`, `stopConversation`, `createConversation`, `setDone`, `cancelQueued`, `promoteQueued`, `loadMoreRows`, `openConversation(id:)`.
- `SearchStore`: debounced workspace channel search + global conversation search with task cancellation.
- `PreferencesStore`: `UserDefaults`-backed voice & UI preferences (`kokoroVoiceId: String = "af_heart"`, `kokoroSpeed: Float = 1.0`, `autoReadReplies: Bool = false`, `parakeetModelVersion: String = "v3"`, `useOnDeviceSTT: Bool = true`, `preferredColorScheme: String = "system"`).

---

## Module 3: `BuddiesVoice` (`mobile/Sources/BuddiesVoice/`)
Depends on `FluidAudio` (`0.18.8`), `AVFoundation`, `Accelerate`.

### Exact FluidAudio v0.18.8 APIs Verified From Source
- **Kokoro-82M TTS:**
  - `import FluidAudio`
  - `KokoroAneManager(variant: .english, defaultVoice: voice, version: .v3)` (actor)
  - `try await manager.initialize(preloadVoices: nil, prewarm: .stages)`
  - `manager.synthesizeStreaming(text: text, voice: voice, speed: speed) -> AsyncThrowingStream<KokoroAneSynthesisResult, Error>`
  - `result.samples: [Float]` (24 kHz mono fp32 PCM), `result.sampleRate: Int` (`24_000`)
  - `KokoroAneConstants.englishVoices: [String]` (54 voices), `KokoroAneConstants.defaultVoice == "af_heart"`, `KokoroAneConstants.sampleRate == 24_000`
  - `await manager.cleanup()`
- **Parakeet CoreML STT:**
  - `AsrModels.downloadAndLoad(version: .v3, encoderPrecision: .int8, progressHandler: ...)`
  - `SlidingWindowAsrManager(config: .default)` (actor)
  - `try await manager.loadModels(models)`
  - `try await manager.startStreaming(source: .microphone)`
  - `await manager.streamAudio(pcmBuffer)` (takes `AVAudioPCMBuffer`)
  - `for await update in await manager.transcriptionUpdates` (`update.text`, `update.isConfirmed`, `update.confidence`)
  - `let finalText = try await manager.finish()`
  - `try await manager.reset()`

### Required Files
- `VoiceModels.swift`: `VoiceEngineStatus` (`unloaded`, `downloading(progress: Double)`, `loading`, `ready`, `error(String)`), `KokoroVoiceOption` (curated + full 54-voice catalog with friendly display names, accents, gender), `SpeechQueueItem` (`id`, `sourceId`, `authorName`, `text`, `status`), `DictationState` (`idle`, `preparing`, `listening`, `finalizing`, `error(String)`), `MarkdownSpeechSanitizer` (strips code blocks/URLs/markdown syntax cleanly before Kokoro TTS so it speaks naturally!).
- `AudioSessionController.swift`: Cross-platform iOS/macOS `AVAudioEngine` wrapper:
  - On iOS (`#if os(iOS)`): configures `AVAudioSession` (`.playAndRecord` with `[.defaultToSpeaker, .allowBluetooth]` for dictation, `.playback` for TTS, interruption observer).
  - Playback: `AVAudioPlayerNode` feeding 24 kHz mono float `AVAudioPCMBuffer` chunks smoothly with gapless queue, pause/resume/stop, and completion tracking.
  - Capture: `AVAudioEngine.inputNode` tap computing real-time normalized RMS audio level (`0...1`) for waveform UI and forwarding `AVAudioPCMBuffer` frames to Parakeet `SlidingWindowAsrManager`.
- `KokoroTTSEngine.swift`: Protocol `TTSSynthesizing` (so tests run deterministically with mock synthesizer without downloading 300MB weights!) + `FluidKokoroTTSEngine` wrapping `KokoroAneManager(variant: .english, version: .v3)` with streaming chunk delivery to `AudioSessionController`, model prewarm/unload, speed control, and voice switching.
- `ParakeetSTTEngine.swift`: Protocol `STTTranscribing` + `FluidParakeetSTTEngine` wrapping `AsrModels.downloadAndLoad` + `SlidingWindowAsrManager` with live volatile + confirmed transcript stream, mic permission check, graceful cancel/finish.
- `VoiceCoordinator.swift`: `@MainActor @Observable public final class VoiceCoordinator` owning:
  - TTS queue (`queue: [SpeechQueueItem]`, `currentItem`, `isSpeaking`, `isPaused`, `ttsStatus`, `selectedVoiceId`, `playbackSpeed`)
  - STT session (`dictationState`, `volatileTranscript`, `confirmedTranscript`, `fullTranscript`, `audioLevel: Float`, `sttStatus`)
  - Smart audio arbitration: starting dictation automatically pauses active Kokoro playback; cancelling/finishing cleans up cleanly.
  - Actions: `speak(text:sourceId:authorName:)`, `enqueue(...)`, `togglePause()`, `skipCurrent()`, `stopSpeaking()`, `startDictation()`, `stopDictation() async -> String`, `cancelDictation()`, `prepareKokoro()`, `prepareParakeet()`.

---

## Module 4: `BuddiesUI` + `App` (`mobile/Sources/BuddiesUI/`, `mobile/App/`)
Depends on `BuddiesWire`, `BuddiesCore`, `BuddiesVoice`, `SwiftUI`, `WebKit`.

### Key Architectural Commitments
1. **Native Expanding Composer (`ExpandingTextView.swift` + `NativeComposerBar.swift`):**
   - `#if os(iOS)`: `UIViewRepresentable` wrapping a real `UITextView` that measures its intrinsic `sizeThatFits` smoothly from 1 line up to max height (e.g. 160pt / ~7 lines), flips `isScrollEnabled` only past max height, preserves cursor/selection when Parakeet inserts dictated text or `@mention` inserts a Buddy tag, and rides iOS keyboard frame transitions natively via SwiftUI `.safeAreaInset(edge: .bottom)`.
   - `#if os(macOS)`: `NSViewRepresentable` wrapping `NSScrollView` + `NSTextView` with matching auto-grow and Cmd+Return / Return submit.
   - Includes `MentionAutocompleteBar` (`@` trigger showing workspace Buddies with avatars), `VoiceInputBar` (live waveform bars, volatile/confirmed Parakeet text, Stop & Insert / Cancel), attachment chips, and Send / Queue / Interrupt / Stop controls.
2. **Design System:** Clean, restrained, high-craft iOS-native aesthetic (adaptive Light/Dark surfaces, subtle elevation matching Buddies' web elevation palette, crisp monospaced code blocks with 1-tap copy feedback, deterministic color-coded Buddy avatars, compact collapsible long messages with "Show more / Show less", floating mini Kokoro player bar when reading aloud).
3. **Full Screen Coverage:**
   - `PairingOnboardingView`: QR code scanner (`AVFoundation` on iOS), paste pairing link, or manual Tailscale/LAN URL + access key with live test.
   - `WorkspaceHomeView`: workspace picker menu, unread summary, active/responding Buddies, quick channels, followed threads, quick voice model status badge.
   - `ChannelListView` + `ChannelFeedView` + `ThreadView` + `ThreadsInboxView` + `PostRowView`: full Slack-like experience including thread reply count footers, emoji reactions, 1-tap Kokoro read-aloud, `@mention` insertion, media upload & lightbox, retry failed Buddy reply, responding status strip.
   - `ConversationListView` + `ConversationDetailView`: paginated conversations, live streaming text (separate from settled transcript), collapsible tool-call cards, queued message strip with promote/cancel, stop/interrupt controls, model/provider picker sheet, 1-tap Kokoro read-aloud on assistant messages.
   - `SearchScreenView`: segmented workspace posts + conversations search.
   - `SettingsView` + `WebFallbackSheet`: server switching, Kokoro-82M voice picker (with 54 voices, speed slider, preview button, model download/unload), Parakeet STT model download/test, and authenticated `WKWebView` sheet for Buddy memory/schedules/team settings/expeditions.
   - `RootTabView` + `BuddiesApp`: 4-tab navigation (Home, Channels, Chats, Search) + Settings sheet + persistent `MiniVoicePlayerBar` + deep link handling (`buddies://`, Universal/pairing URLs).
