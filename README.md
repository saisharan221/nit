<div align="center">

<img src="docs/images/icon.png" width="80" height="80" alt="Nit icon">

# Nit

**Stop breaking flow to report bugs.**<br>
Think out loud while using your product, sketch over what's off, and hand the entire walkthrough straight to your AI agent, Linear or GitHub Issues.

[trynit.app](https://trynit.app)

</div>

---

When you actually use your own product, your eye catches five things in two minutes — a choppy loader, a clipped label, a modal that won't close, a flow that just feels wrong.

Filing them the normal way kills your momentum: stop clicking, open DevTools, take a screenshot, type out what you were doing, upload a heavy video, repeat five times. Half the time, those details never even get reported — and when they do, your AI agent still has to guess what you meant.

**Nit gets out of your way.** Hit `⌘⇧R`, use your app like a real user, talk naturally, sketch what you want changed, and hand the whole walkthrough to Claude, Codex, Cursor, Antigravity, VS Code, Linear, or GitHub Issues in one click.

```sh
git clone https://github.com/saisharan221/nit.git && cd nit && ./scripts/install-local.sh
```

<div align="center">

Builds locally, installs to `/Applications/Nit.app`, and opens in your menu bar.<br>
Requires **macOS 14+ on Apple silicon** and Apple's free Command Line Tools (`xcode-select --install`).

<sub>Signed <code>.dmg</code> downloads will live on <a href="https://github.com/saisharan221/nit-releases/releases">Releases</a> once Apple Developer notarization is set up (<a href="docs/RELEASING.md">how releases work</a>).</sub>

<br>

<a href="https://trynit.app">
  <img src="docs/images/demo.webp" alt="Live Nit walkthrough demo: press Command-Shift-R to talk, Command-Shift-P to draw a red box and underline on screen, Command-Shift-E to review with AI Vision summary and expected behavior, and ship a two-layer ticket to Linear">
</a>
<br>
<sub>Live 23-second walkthrough — <a href="https://trynit.app">watch the full 60fps demo with voiceover on trynit.app ↗</a></sub>

</div>

## Why Nit

- **One walkthrough, not five interrupted bug reports.** Keep browsing and talking naturally — every word is transcribed on your Mac when you end the session and synced to every page, click, and a lightweight local H.265 recording.
- **Sketch what you mean — zero forms.** Press `⌘⇧P` to freeze the screen, circle what's broken or draw an arrow to where it should go while still talking, hit `Return`, and keep moving. Nothing to type.
- **Full context for AI agents *and* non-technical teammates.** Your co-founder uses **Claude Desktop**, which Nit connects on its own; engineers use **Claude Code, Codex, Cursor, Antigravity, or VS Code** over local MCP. No cloud uploads, no browser-extension lock-in, works on any Mac app or browser.

## How it works

1. **Start** · `⌘⇧R` · Stay in user mode and think out loud. Nit quietly records your narration, clicks, URLs, and a lightweight screen video (`~3 MB/min`). Nothing is transcribed yet, so your Mac stays cool.
2. **Sketch & point** · `⌘⇧P` · Screen freezes instantly without stopping your voice. Box an element (`1`), circle it (`2`), draw an arrow (`3`), or drop a Post-it note (`4`), hit `Return` (or `Space`), and drop right back into your app.
3. **Hand it off** · `⌘⇧E` · Review opens at once and your words are transcribed in one pass. Check your unified timeline — playable video, editable transcript, and anchored sketches — then let your AI pull it via MCP, copy the brief, or ship structured tickets straight to Linear or GitHub Issues.

> **Can't talk?** Press `4` and click to drop a typed note, or `N` to add one to what you just drew. No microphone needed.

> You don't even have to sketch or pin anything — talking through a session produces a complete, timestamped walkthrough your AI can act on.

<p align="center">
  <img src="docs/images/live-capture.png" alt="A frozen screen with box #1, a freehand sketched circle and an arrow, the minimal Sketch/Box/Arrow/Undo/Done dock with live voice waveform, and the 34pt bottom floating pill">
</p>

## Let your AI agent fix it directly

<p align="center">
  <img src="docs/badges/claude-desktop.svg" height="32" alt="Claude Desktop">
  <img src="docs/badges/claude-code.svg" height="32" alt="Claude Code">
  <img src="docs/badges/codex.svg" height="32" alt="Codex">
  <img src="docs/badges/cursor.svg" height="32" alt="Cursor">
  <img src="docs/badges/antigravity.svg" height="32" alt="Antigravity">
  <img src="docs/badges/vs-code.svg" height="32" alt="VS Code">
</p>

Once Nit is in your Applications folder, it connects the AI apps it finds each time it opens. **Settings → AI Apps** lets you disconnect any of them, and Nit won't connect those again unless you ask. Then ask your agent:

> *"Pull my latest Nit session and fix the bugs I walked through."*

Your agent gets the full timestamped transcript, annotated Retina screenshots, page URLs, click trail, console/API errors, and recording path over local stdio MCP (`~11 ms`, no background server). For any other MCP client, click **Copy Config**.

<p align="center">
  <img src="docs/images/settings-ai-apps.png" width="720" alt="Nit Settings showing AI Apps with real brand logos for Claude Desktop, Claude Code, Codex, Cursor, Antigravity and VS Code and one-click Connect buttons">
</p>

## Or ship structured tickets to Linear or GitHub Issues

- **Clean to read, complete to act on:** the description keeps to what you saw, what you expected, the page link, and one annotated screenshot. The first comment adds the zoomed crop, click-by-click repro steps, and (with the optional [Web Bridge](#optional-web-bridge)) the exact React component, console errors, and failed API calls.
- **Per-highlight or whole walkthrough:** file one issue per highlight, or group the entire session into one ticket with its full timeline and, in Linear, the screen recording (up to 45 MB).
- **Safe to retry:** links every created issue back onto the highlight so shipping again never creates duplicates.
- **Stays current:** rewrite a shipped highlight, or edit it and click **Update**, and the same issue and comment are updated in place.

Add your Linear key once in **Settings → Linear** (stored in `~/.nit/credentials.json`, readable only by you).

For GitHub, enter `owner/repo` in **Settings → GitHub**. If you use the `gh` command line tool, you're already logged in; otherwise add a token with read and write access to Issues and Contents. Screenshots are committed to a separate `nit-assets` branch that shares no history with your code, and recordings stay on your Mac.

## Optional Web Bridge

Drop [`web/nit-bridge.js`](web/nit-bridge.js) into your **local dev app** (or click **Copy Snippet** in **Settings → Voice & Capture**) to automatically attach console errors, failed HTTP requests, and React component names on `localhost` in any browser — no Chrome extension needed. Listens strictly on `127.0.0.1:47892` only while a session is active, and never reads headers, cookies, bodies, or typed inputs.

## More

<details>
<summary><b>Manual MCP config & CLI</b></summary>

<br>

```json
{
  "mcpServers": {
    "nit": {
      "command": "/Applications/Nit.app/Contents/MacOS/Nit",
      "args": ["--mcp"]
    }
  }
}
```

Exposes three read-only tools: `nit_get_latest_session`, `nit_get_session`, and `nit_list_sessions`. Nit doesn't even need to be running.

```sh
alias nit=/Applications/Nit.app/Contents/MacOS/Nit

nit --latest      # newest session as Markdown
nit --list        # recent sessions as JSON
nit --show <id>   # specific session as Markdown
```

</details>

<details>
<summary><b>Privacy & performance by design</b></summary>

<br>

- **Featherweight native Swift:** ~14 MB app, zero Electron. Keyframe sessions are ~1–3 MB, plus ~3 MB/min for 10 fps hardware H.265 video (toggleable in Settings).
- **Offline speech by default:** [WhisperKit](https://github.com/argmaxinc/WhisperKit) runs on the Apple Neural Engine (~218 MB one-time model download), once per session, and leaves memory after 5 idle minutes.
- **Optional cloud speech:** Choose Groq or OpenAI in **Settings → Voice & Capture** and add your own API key, kept in `~/.nit/credentials.json` (`0600`, like `~/.ssh`). Audio is then sent when you end a session. Switching later never uploads something you recorded before. If the service fails, a downloaded Whisper model takes over.
- **Your voice isn't kept:** The recording is deleted as soon as it is transcribed, or if that fails, you quit, or the app crashes (at the next launch).
- **On-device rewrite:** On macOS 26 with Apple Intelligence, dictated highlights become clear tickets, and every session gets a short title, with Apple's local model. No API key, no download, nothing leaves your Mac.
- **Optional cloud summaries:** Choose Anthropic, OpenAI or Groq under **Settings → Voice & Capture → Ticket summaries** to have the whole walkthrough written up at once, with a summary on top. OpenAI and Anthropic also look at your annotated screenshots, so "this button here" becomes the button's real name. They get redacted transcript text, page details, recent steps and up to 6 annotated screenshots; Groq gets no screenshots, and none of them get audio. Turn off **Include annotated screenshots** to send only text. Adding an OpenAI or Groq key for speech turns this on too; pick **Apple Intelligence** to stay offline. If the service fails, Apple's model takes over.
- **No cloud backend:** Everything lives in `~/.nit/sessions/` until you choose to copy, pull via MCP, or ship to Linear or GitHub.
- **Automatic scrubbing:** Recognized tokens, keys, and OAuth redirect parameters are redacted from URLs and transcripts before saving. Raw keystrokes are never logged, and video/keyframes pause automatically during macOS Secure Input (password fields).
- **You control what leaves your Mac:** Uncheck highlights or delete any line of your transcript in Review before exporting — removed speech is cleared from linked highlights too.

</details>

<details>
<summary><b>Build a signed team DMG & run tests</b></summary>

<br>

Requires an Apple Developer account with a *Developer ID Application* certificate in your Keychain:

```sh
# One-time notarytool credentials setup
xcrun notarytool store-credentials nit

DEVELOPER_ID="Developer ID Application: <Name> (<TEAMID>)" \
NOTARY_PROFILE=nit VERSION=2.0.0 \
  ./scripts/notarize-dmg.sh   # → dist/Nit-2.0.0.dmg
```

**Building locally?** Create a self-signed *Code Signing* certificate named `Nit Local Dev` in Keychain Access and trust it for code signing.
`build-app.sh` picks it up automatically (a `Pinpoint Local Dev` one from before the rename works too), so macOS keeps your Screen Recording, Accessibility and Mic permissions across rebuilds.

Run the test suite (`561` tests):

```sh
D=/Library/Developer/CommandLineTools/Library/Developer
swift test -Xswiftc -F$D/Frameworks -Xlinker -rpath -Xlinker $D/Frameworks -Xlinker -rpath -Xlinker $D/usr/lib
```

Architecture & performance budgets live in [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md).

</details>

## License

MIT — see [LICENSE](LICENSE).
