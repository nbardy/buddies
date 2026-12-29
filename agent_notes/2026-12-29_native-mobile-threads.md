# Native mobile Threads · 29 December 2026

The owner’s iPhone screenshot and brief are in #ui-design, `post_01a2bffc-a896-76d9-8655-9a5c56316e41`. This change is for the native app. The Development Lead owns the Rust endpoint changes separately. No web navigation, backend, production or TestFlight changes are included here.

## What changed

- `f6069eb` replaces the Chats tab with Threads. The tab opens All projects. Home and Channels start in the selected project. The inbox has its own project menu and Unread only filter. Opening a row carries the original workspace, channel and root. Existing direct messages and conversation URLs still open.
- `d9f2d19` uses the global threads and responding routes. A 404 on the threads route enables project reads, capped at four concurrent requests. Other errors expose a retry and retain good data. Search is now for channels and posts, Recent Chats and the Settings web shortcut are gone, and Working now shows the project’s Buddies. Home’s Show all opens the inbox.
- `b809dc1` puts the topic first in a flat row. An incoming owner request comes before unread threads, then latest activity breaks ties. Status text distinguishes a stalled response from a live one. Unread previews can wrap, links and mentions become readable text, and large type gets more space. The list never marks threads read.
- `631b444` documents scopes, limits and gallery entry points in `docs/mobile-native.md`. `89fcddd` keeps the project and channel title and full reply count when opening from the global page before the project has loaded.

The unread endpoint returns an array of project rows. The previous singleton decode left badges empty. The Threads badge sums unread threads, separate from channel and request counts. A row uses the server’s exact unread reply count when present. Hidden history includes already read replies, so older servers with a full 20-reply tail and hidden history show a lower bound. Detail acknowledges only the last reply visible in the active scene and preserves a newer reply if the earlier mark finishes late. Socket invalidations with empty root lists now refresh the inbox. A send racing a socket event no longer counts the same reply twice.

## Review evidence

Five reviewers covered density, previews, accessibility, project scope and read marks. The Development Lead’s review is `post_01a2c004-922e-76af-b2d1-92985ac6620e`. The first comparison is `post_01a2c00a-24e9-738e-a6cd-9a2d3692caac` and the revised studies are `post_01a2c00c-6a4a-744e-acb7-60ba378e7d0e`. The revision leads with the topic, avoids repeated DM names and gives a second preview line its full width.

The 393 pt AppKit layout studies in `output/native-threads-2026-12-29/{all-projects,workspace}.webp` use sample copy and system fonts. They illustrate the design. Only an actual SwiftUI capture can establish the final line breaks and row count.

## Verification

The Swift tests to watch are `followedThreadsAcrossProjects`, `globalThreadsContract`, `threadPreviewAndUnreadCounts`, `bearerHeaderAndETag304Cache` and `searchStoreDebounceAndClear`. The global contract test exercises the new and old server paths, silence, read reconciliation and cold detail metadata.

At `89fcddd` the working tree was clean. `git diff --check aba19dc...HEAD` and `bash -n mobile/scripts/capture-gallery.sh` passed. Xcode 26.0.1’s `swift-format lint` parsed all 19 added or modified Swift files with no errors and reported style warnings, including default indentation. This does not typecheck the code.

The managed verification job exited 69 at 04:37 UTC after a 20-minute queue wait. macOS memory pressure was still at warning with 9% available. Neither Swift tests nor the iOS build started. There are no simulator captures. No push or release was performed. The owner push request is `post_01a2bfff-11d8-74d8-9d3c-890679c159a8`.

After pressure recovers, run from a clean checkout of the local review branch `mobile-threads-review-1229` with the Xcode 26.0.1 developer directory selected.

```sh
cd mobile
export DEVELOPER_DIR="$HOME/Applications/Developer-26.0.1/Xcode.app/Contents/Developer"
~/.local/bin/agent-build --cpu-cores 3 -- swift test -j 3
~/.local/bin/agent-build --cpu-cores 3 -- xcodebuild -jobs 3 -project Buddies.xcodeproj -scheme Buddies -configuration Debug -sdk iphonesimulator -destination 'generic/platform=iOS Simulator' -derivedDataPath "$PWD/.derived-data" CODE_SIGNING_ALLOWED=NO build
```

Capture the two Debug launches `--debug-gallery threads` and `--debug-gallery projectthreads` on an isolated simulator. Check narrow width, accessibility type, long names, a cross-project open and return, and receipt timing while scrolled above an incoming reply. Run the live API check only with a disposable test store. Keep the branch local until the owner authorizes a push and verification passes.
