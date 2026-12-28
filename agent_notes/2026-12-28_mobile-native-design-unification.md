# Native SwiftUI Design Unification with Desktop (2026-12-28)

Branch: `feat/mobile-design-unification` (worktree `/Users/nicholasbardy/git/_wt/mobile-design-unification`, based on `origin/main` `71b1c8f`)
Task: `task_01a2bd39-236e-74d4-8505-9e52b0f4512a`

## Root Causes Diagnosed (Native vs Desktop)

Comparing desktop (`client/src/index.css`, `client/src/ui/tokens.css`, `ChannelLanding.css`, `ChannelBrowser.css`, `ChannelComposer.css`, `BuddySigil.tsx`, plus live desktop/phone screenshots in `output/screenshots/2026-12-28T15-13-07/` and `2026-12-28T15-14-09/`) against `mobile/Sources/BuddiesUI/`:

1. **Disconnected hardcoded colors + un-themed system chrome:** `BuddiesTheme` hardcoded warm-beige `#F7F6F3` / `#111110` with random indigo `#565AC2`, while `NativeComposerBar`, `MentionAutocompleteBar`, `VoiceInputBar`, `PairingOnboardingView`, `SettingsView`, `MarkdownRenderer`, and `WebFallbackSheet` leaked raw `.accentColor`, `UIColor.systemGroupedBackground`, `.secondarySystemGroupedBackground`, and `.background(.bar)`.
2. **Zero Material 3 elevation or 3-tier pane depth:** Desktop separates depth by role (`--pane-base` rail < `--pane-center` feed < `--pane-raised` thread) and lifts interactive cards/composers via OKLCH lightness steps (`--elev-surface-1..5`) + dual-layer shadows (`--elev-1..5`, tight key + soft ambient) + subtle top specular hairlines. Native was flat uniform cards and `.insetGrouped` lists.
3. **Missing desktop visual identity:** No drifting multi-stop aurora hero (`ChannelLanding.css`), no glowing bioluminescent Buddy sigils or Workspace emblems (`BuddySigil.tsx` / `emblem.ts`), noisy 5-button action rows + heavy dividers under every channel post, and generic iMessage-style user bubbles in chats.

## Implemented Changes

- **Shared `Palette16` wire + server sync (`SettingsModels.swift`, `BuddiesHTTPClient.swift`, `AppConnectionStore.swift`, `PreferencesStore.swift`):**
  - Exact 14-token `Palette16` struct and all 8 built-in desktop palettes (`dracula`, `solarized`, `oksolar`, `nord`, `monokai`, `gruvbox`, `tokyo`, `catppuccin`).
  - Syncs active `colorPalette` from `GET/POST /api/settings` and custom palettes from `GET /api/custom-palettes` on connect, cached in `UserDefaults` for instant themed cold starts.
  - Added desktop-synced **Color Palette** picker with live 5-swatch previews in `SettingsView`.
- **OKLCH derivation + Material 3 elevation & pane depth engine (`Theme.swift`):**
  - Pure-Swift `OKLCHColor` (sRGB ↔ linear ↔ Oklab ↔ OKLCH, `mixedOKLCH`, `liftedOKLCH`, WCAG relative luminance polarity auto-detection).
  - Full `ResolvedTheme` injected via `@Environment(\.buddiesTheme)` + lock-protected `BuddiesTheme.active` snapshot: 3 pane tiers (`paneBase`, `paneCenter`, `paneRaised`), 5 hue-preserving OKLCH elevation fills (`elevSurface1..5`), 2-layer shadows (`BuddiesElevation.level0..level5`), 4-tier hairline borders + top specular sheen, `.buddiesGlassCard()`, `.buddiesPane()`, and desktop semantic provider colors (`claude`/`codex`/`opencode`/`gemini`).
  - Themed iOS `NavigationBar` and `TabBar` (`toolbarBackground(theme.paneBase, ...)`).
- **Signature desktop visuals (`AuroraBackgroundView.swift`, `AvatarView.swift`):**
  - `AuroraBackgroundView`: slow drifting multi-stop OKLCH radial aurora behind Home and Onboarding heroes (respects Reduce Motion).
  - `SigilRenderer` + `AvatarView` + `WorkspaceEmblemView`: deterministic cached `CGImage` glowing bioluminescent superformula kernels in rounded dark squares (`BuddySigil.tsx` / `emblem.ts`) and desktop `.avatar-initial` owner squares. Removed duplicated hash-circle code in `MentionAutocompleteBar`.
- **Screen-by-screen unification:**
  - `WorkspaceHomeView`: Aurora hero + "What should the team build next?" headline + Material 3 elevated hero quick-composer (`elev2` → `elev3` on focus) + translucent `.buddiesGlassCard` sections for Waiting on you, Team carousel, Channels, and Recent Chats; removed duplicate Settings gear and bulky voice banner.
  - `ChannelListView`: Replaced `.insetGrouped` boxes with desktop's deep `paneBase` rail (`channels@phone.png`) — glowing workspace switcher, clean `#` rows (bold bright unread vs muted read), and glowing Buddy sigils.
  - `ChannelFeedView` / `ThreadView` / `PostRowView`: Open `paneCenter` feed + `paneRaised` thread depth, removed heavy dividers between every post, added floating elevated day-separator pills (`ChannelDaySeparator`) and 5-minute continuation grouping, decluttered per-post action chrome while preserving 1-tap Kokoro Speak, context-menu React/Copy/Edit/Retry, and strictly-outside-fold thread footers.
  - `NativeComposerBar` / `ExpandingTextView` / `MentionAutocompleteBar` / `VoiceInputBar`: Elevated Material 3 composer (`elev2` → `elev3`), specular top edge, themed UIKit/AppKit text colors, glowing sigil mention pills.
  - `ConversationListView` / `ConversationDetailView` / `ThreadsInboxView` / `SearchScreenView` / `PairingOnboardingView` / `SettingsView` / `WebFallbackSheet`: Eliminated all remaining system-grouped/Apple-blue leaks; tinted user message cards (`bgUserMessage`), elevated tool cards, aurora onboarding card, themed Settings form + palette switcher.
- **Tests added (`ThemeAndSigilTests.swift`):**
  - Verifies all 8 built-in `Palette16` round-trips, OKLCH math & polarity detection, hue-preserving lightness lift, provider tint mapping, and deterministic `SigilRenderer` `CGImage` generation.
