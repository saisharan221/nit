# Pinpoint — Architecture & Performance Spec (v1)

## 1. Product Goal
**Pinpoint** is a featherweight native macOS menubar app ("Jam, but built for AI agents and continuous testing").
Browse `app.videntic` (or any Mac app) normally → press `⌘⇧R` to start a live session → press `⌘⇧P` whenever you spot a bug to freeze-frame, highlight a box, and type or speak expected vs. actual behavior → press `⌘⇧E` (or click **End**) to review every pin and ship them as **Agent-Ready Markdown** or **Linear issues** (with embedded annotated screenshots) in one click.

## 2. Hard Performance & Simplicity Budgets
- **One third-party dependency:** WhisperKit, for on-device Whisper dictation. Everything else is Apple frameworks (`SwiftUI`, `AppKit`, `ScreenCaptureKit`, `Carbon`, `AVFoundation`, `Speech`, `ImageIO`, `UniformTypeIdentifiers`, `Security`).
- **SwiftPM executable (`swift-tools-version: 6.0`, macOS 14+, arm64):** Compiles cleanly in seconds with zero Xcode project files.
- **Memory:** `< 25 MB` idle, `< 80 MB` active session. Honest exception: annotating a pin on a 5K display briefly peaks around `~120 MB` (one full-resolution frame plus its annotated copy during PNG encoding) and drops back below `65 MB` as soon as the bitmaps are released. The Review window decodes screenshots at display size (`CGImageSourceCreateThumbnailAtIndex`, ≤1600px previews, 160px thumbnails) into one shared `NSCache` capped at `24 MB`, and cancels decodes when a view disappears. **Never retain `CGImage` / `IOSurface` frames** in long-lived arrays or SwiftUI `@State` — immediately encode to JPEG/PNG off the main thread and release bitmaps. Only the single active freeze-frame lives in memory while the pin overlay is open, and is nilled immediately on dismiss.
- **CPU:** `< 0.5%` idle, `< 3%` active session. **No tight polling loops** — event-driven keyframe capture on clicks and app switches, throttled to `>= 2.5s`.
- **Disk:** `~1–3 MB` per 10-minute session:
  - Background keyframes: downscaled max width `1280px`, JPEG quality `0.55` (~60–120 KB each), rolling cap of `30` unpinned keyframes (oldest unpinned keyframes pruned automatically; pinned keyframes promoted and kept).
  - Pin assets: full-res annotated PNG (with crisp highlight box + callout badge) + tight cropped PNG of the highlighted area + reference to the immediate pre-pin keyframe.
- **Pin latency:** `< 150ms` from `⌘⇧P` to frozen screen ready to drag-select.
- **Non-intrusive HUD:** Floating pill uses `NSPanel` with `.nonactivatingPanel`, `canBecomeKey = false`, `canBecomeMain = false`, `level = .floating`, `sharingType = .none` (never appears in screenshots), `collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]`.
- **Privacy & Redaction:**
  - `SessionStore` redacts every free-text and URL field at its single write boundary (notes, titles, expected behavior, raw transcripts, window titles, repro steps, URLs, including URLs embedded in text and percent-encoded redirect targets), so nothing unscrubbed can reach `session.json`, `bundle.md`, `latest.json`, MCP or Linear. Redaction always runs before any truncation.
  - Asset paths from `session.json` are resolved with `SessionStore.safeAssetURL`, which rejects absolute paths, `..` and symlinks escaping the session folder, before every read, upload or delete.
  - No background keyframe while Secure Input is on or after a click on a sensitive field.
  - Dictation is on-device only (`requiresOnDeviceRecognition`); languages without an on-device model are refused, never sent to Apple's servers. Editing dictated text drops the raw transcript, and Review shows any raw transcript with a one-click **Remove raw voice**.
  - Never record raw keystrokes in password/secure fields (`IsSecureEventInputEnabled()`, `AXSecureTextField`, or password-like AX attributes).
  - Never record raw typed text at all in v1 — only safe high-level interaction events (click target AX role/title, window title, sanitized URL with query tokens stripped, app switches).
  - Global hotkeys use Carbon `RegisterEventHotKey` so shortcuts work even before Accessibility is granted.

## 3. Storage Layout (`~/.pinpoint/`)
```text
~/.pinpoint/
  sessions/
    <YYYYMMDD-HHmmss>-<shortId>/
      session.json           # Session metadata, repro trail, pins
      keyframes/
        kf-001.jpg           # Rolling compressed JPEG keyframes (max 30 unpinned)
      pins/
        pin-001-annotated.png
        pin-001-crop.png
```

## 4. Module Ownership & File Structure
```text
Package.swift
Sources/Pinpoint/
  Core/                         # Wave 1 (Foundation & Contracts)
    Models.swift                # Codable Session, Pin, ActionEvent, KeyframeRef, TelemetryPlaceholder
    Protocols.swift             # ScreenCapturing, EventTracking, VoiceTranscribing, LinearShipping
    SessionStore.swift          # Actor-isolated disk storage, rolling keyframe pruning, JSON persistence
    PermissionsManager.swift    # Screen Recording, Accessibility, Mic/Speech status + System Settings links
    SecretRedactor.swift        # URL query param / bearer token / secret scrubbing utilities
  Capture/                      # Wave 2A (Capture & System Engine)
    ScreenCapturer.swift        # ScreenCaptureKit SCScreenshotManager (off-main encode, annotate, crop)
    EventTracker.swift          # Global click/app-switch tracker + AX element label + ring buffer (60 events)
    BrowserURLReader.swift      # Page URL via AppleScript, else Accessibility (never fields inside a page; off during Secure Input)
    HotKeyManager.swift         # Carbon RegisterEventHotKey, user-configurable (defaults ⌘⇧R, ⌘⇧P, ⌘⇧E, ⌘⇧M)
    VoiceTranscriber.swift      # Native Apple SFSpeechRecognizer dictation + continuous HUD narration
    VoiceFeedbackStructurer.swift # Dictation -> title / note / expected behavior, plain text rules
  UI/                           # Wave 2B (Craft macOS UI)
    MenuBarView.swift           # Menubar popover (Start/End, Pin, Permissions badges, Recent sessions)
    FloatingHUDController.swift # Non-activating floating pill (LIVE dot, timer, pin count, Pin/End)
    PinOverlayController.swift  # Fullscreen freeze-frame borderless overlay + drag-to-box selection
    PinComposerView.swift       # Floating popover next to selection (Note, Expected, Type, Mic, ⌘↵)
    SessionReviewView.swift     # End-session review window (pin sidebar, annotated/crop viewer, repro trail, export bar)
    SettingsView.swift          # AI Apps, Shortcuts, Voice & Capture, Linear
  Export/                       # Wave 2C (Agent Export, MCP, Linear & Packaging)
    MarkdownExporter.swift      # Clean Agent-Ready Markdown bundle (repro steps, URLs, absolute image paths)
    MCPServer.swift             # Zero-daemon stdio JSON-RPC MCP server (`Pinpoint --mcp`) + CLI (`--latest`, `--list`)
    LinearClient.swift          # Linear GraphQL client: fileUpload (multipart/PUT), team lookup, issueCreate
    KeychainHelper.swift        # Linear key: Keychain, then LINEAR_API_KEY
    AgentConnector.swift        # Connects AI apps: edits only the `pinpoint` entry in their config, installs a skill
  App/                          # Wave 3 (Wiring)
    SessionController.swift     # @MainActor coordinator tying Capture + Store + HUD + Overlay + Export
    PinpointApp.swift           # @main entry: checks CLI/MCP flags (`--mcp`, `--latest`, `--list`) BEFORE launching NSApplication, else MenuBarExtra + AppDelegate + hotkeys
Tests/PinpointTests/
  CoreTests.swift
  CaptureTests.swift
  ExportTests.swift
scripts/
  build-app.sh                  # Builds release binary + Pinpoint.app bundle + Info.plist + ad-hoc/DevID sign
  install-local.sh              # Copies dist/Pinpoint.app -> /Applications/Pinpoint.app and opens it
  notarize-dmg.sh               # Developer ID sign + create DMG + notarytool submit + staple (team release)
```

## 5. Talk-While-Highlighting (Continuous Voice + Multi-Box Callouts)
- **Continuous HUD Voice Narration:** Floating HUD pill includes a live **🎙 Mic toggle** so you can narrate naturally while browsing `app.videntic`. `VoiceTranscriber` keeps a rolling timestamped transcript stream; when you press `⌘⇧P`, the last ~15 seconds of live narration automatically pre-fills into the pin (and continues live-listening while you draw boxes!).
- **Multi-Box Numbered Callouts:** Inside the freeze-frame Pin Overlay, you can drag **1 or more** highlight boxes on the same screen (`selectionRects: [NormalizedRect]`), each drawn with a crisp `#1`, `#2`, `#3` coral badge on both the live overlay and the exported annotated PNG (preserving backwards-compatible `selectionRect` as the first box).
- **Instant Local Transcript Structuring (Zero Extra API Keys):** `VoiceFeedbackStructurer` cleans filler words (`um`, `uh`, `like`), splits `"should / supposed to / expected to / needs to"` clauses into `expectedBehavior` vs `note`, and derives a clean `title` — while always storing `rawVoiceTranscript` on `PinItem` so agents get both the structured summary and verbatim speech.

## 6. v1.1 Extension Point (No Dead Server Code in v1)
`Pin` already carries optional `consoleErrors: [String]` and `failedRequests: [FailedRequestSummary]` fields (default empty in v1). When we add the ~50-line internal `app.videntic` localhost telemetry hook in v1.1, it populates those arrays directly with zero schema migration.

## 7. Operational Performance & Safety Notes (Verified in Wave 2A)
- Register only the session shortcut when idle; register pin, end and voice only while a session is active so shortcuts aren't hijacked in other apps. All registrations pause while Settings records a new shortcut, and saving re-registers immediately.
- Build with `--build-system swiftbuild`: its resource accessor looks in `Contents/Resources`, so dependency bundles ship inside the app and `codesign --verify --deep --strict` passes.
- Capture one warmup keyframe immediately on session start (~240ms cold, ~60ms warm on 3600×2338 display).
- Keep default `maxKeyframeWidth = 1280`, `jpegQuality = 0.55` so 30 unpinned keyframes stay within the ~2–3 MB disk budget.
- Hardened-runtime entitlements must include `com.apple.security.automation.apple-events` and `com.apple.security.device.audio-input`.

## 8. AI App Integration (Zero-Daemon MCP + 1-Click Copy + CLI)
- **Primary unlock:** Every finished session writes `bundle.md` inside its folder and atomically updates `~/.pinpoint/latest.json`, the single authoritative pointer. `latest.md` is a best-effort copy for humans; `--latest` and MCP always read the bundle `latest.json` points at, so they can never disagree.
- **Built-in stdio MCP mode (`Pinpoint --mcp`):** Handled in `main.swift` BEFORE launching AppKit/SwiftUI so it starts in `< 20ms` with zero Dock icon or GUI window. Exposes 3 read-only tools over JSON-RPC 2.0 stdio:
  1. `pinpoint_list_sessions` (limit: Int = 10) — recent QA sessions with ID, timestamps, pin count, summary titles.
  2. `pinpoint_get_latest_session` (includeImages: Bool = true) — returns the full agent-ready Markdown brief + absolute paths + optional MCP `image` content blocks (annotated PNGs downscaled <= 1280px JPEG/PNG base64 so models see every pin visually without blowing context).
  3. `pinpoint_get_session` (sessionId: String, includeImages: Bool = true) — fetches a specific session by ID.
- **Built-in CLI mode:** `Pinpoint --latest` prints the latest session's `bundle.md` to stdout; `Pinpoint --list` prints recent sessions as JSON.
- **`Copy Brief`** in the Review window copies the clean Markdown brief (with absolute image paths) straight to the clipboard for pasting into any AI chat.
- **`AgentConnector`** writes `command: <app binary>, args: ["--mcp"]` into Claude Desktop, Claude Code, Cursor, Codex, Windsurf, VS Code or Gemini CLI. It changes only the `pinpoint` entry, keeps comments and formatting, checks the result still parses, and replaces the file atomically. A config it can't read is never written, and a `pinpoint` entry some other server owns is never changed or removed.

## 7. Linear Ticket Strategy
- Team key is empty by default: a workspace with one team is picked automatically, otherwise shipping asks for a team key and lists the choices.
- Key resolution order: macOS Keychain (saved in Settings) → `LINEAR_API_KEY` env var. A denied Keychain read is reported separately from a missing key.
- Upload flow: `fileUpload` mutation → `PUT` PNG bytes to signed URL with returned headers (at most 4 uploads at once) → `issueCreate` with `![Annotated screenshot](<assetUrl>)` embedded in Markdown description.
- Idempotent retries: each hosted asset URL (`PinItem.uploadedAssetURLs`) and each created issue is persisted the moment it lands, so a failure partway never re-uploads screenshots or files duplicate issues.
- Supports **1 issue per selected pin** (default) OR **1 grouped session issue**.
