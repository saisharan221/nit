<div align="center">

<img src="docs/images/icon.png" width="128" height="128" alt="Pinpoint icon">

# Pinpoint

**Talk, highlight, ship.**<br>
A featherweight native macOS QA recorder built for AI agents and teams.

![macOS 14+ · Apple Silicon](https://img.shields.io/badge/macOS_14+-Apple_Silicon-1f1f23?style=flat-square&labelColor=3f3f46)
![Swift 6](https://img.shields.io/badge/Swift-6-1f1f23?style=flat-square&labelColor=3f3f46)
![Offline WhisperKit](https://img.shields.io/badge/WhisperKit-Offline-1f1f23?style=flat-square&labelColor=3f3f46)
![MCP Native](https://img.shields.io/badge/MCP-Native-1f1f23?style=flat-square&labelColor=3f3f46)

[Quick start](#quick-start) · [How it works](#how-it-works) · [Connect your AI app](#built-for-engineers-and-everyone-else) · [Privacy](#privacy-and-performance-by-design) · [MCP tools](#mcp-tools)

</div>

<p align="center">
  <img src="docs/images/hero-review.png" alt="Pinpoint's review window: three pins from one session, with an annotated screenshot, what went wrong, what was expected, and buttons to copy the brief or ship to Linear">
</p>

## Why Pinpoint

- **One session, many pins.** Keep browsing and mark each problem as you see it. You never stop to file a ticket.
- **Small and local.** A 10-minute session is about 1–3 MB of screenshots and text in a folder on your Mac, not a video in someone's cloud.
- **Your AI app reads it directly.** Pinpoint speaks MCP, so an agent gets the notes, steps and screenshots without a wall of pasted text.

## How it works

<p align="center">
  <img src="docs/images/live-capture.png" alt="A frozen screen with highlight boxes #1 and #2, the note composer listening to dictation beside them, and the floating session pill shown underneath">
  <br>
  <sub>Drag boxes while your words fill in the note. Below: the pill that floats at the bottom of your screen between pins.</sub>
</p>

### 1. Start · `⌘⇧R`

A 34 pt pill appears at the bottom of your screen. It never takes focus, so the app you're testing behaves normally.

### 2. Talk and highlight · `⌘⇧P`

The screen freezes in about 60 ms and Pinpoint starts listening. Drag box `#1`, then `#2`, and keep talking: drawing never interrupts dictation. Speech is transcribed on your Mac by [WhisperKit](https://github.com/argmaxinc/WhisperKit) on the Apple Neural Engine.

Your words become the note, with the "um"s removed and a short title on top.

### 3. End and review · `⌘⇧E`

Every pin arrives with full-resolution annotated and cropped PNGs, the page URL with secrets removed, and the steps that led there. Click **+ Add expected** if you also want to spell out what should have happened.

<p align="center">
  <img src="docs/images/review-trail.png" width="820" alt="The same pin scrolled down: page, app and window, then four timestamped steps leading up to the bug">
</p>

### 4. Hand off in one click

| Send it to | How |
| --- | --- |
| **Your AI app** | Ask it to "fix the bugs in my latest Pinpoint session". Works with Claude Desktop, Claude Code, Cursor, Codex, Windsurf, VS Code and Gemini CLI, plus any other MCP client such as T3 Code. |
| **Any chat** | **Copy 5 Pins** puts every checked pin on your clipboard as one clean Markdown brief. **Copy Pin** takes just the one you are looking at. |
| **Linear** | **Ship to Linear** creates one issue per pin, or one for the whole session, with the screenshots uploaded. |

## Built for engineers and everyone else

<p align="center">
  <img src="docs/images/settings-ai-apps.png" width="63%" alt="Settings, AI Apps: Claude Desktop and Claude Code are connected; Cursor, Codex, Windsurf, VS Code and Gemini CLI each have a Connect button">
  <img src="docs/images/menubar.png" width="35.1%" alt="The menubar popover with Start Session, Quick Pin and a list of recent sessions">
</p>

**No terminal, no config files.** Open **Settings → AI Apps** and click **Connect**. If you're a founder, PM or designer, Claude Desktop is all you need: connect it, restart it once, and ask about your latest session in plain English.

Connecting adds one entry to that app's settings and leaves the rest of the file as it was. It also installs a small skill that tells agents when to look at your pins. **Disconnect** undoes it.

**Everything else lives in the menubar.** Start a session, take a single **Quick Pin**, or reopen anything recent.

## Optional Web Bridge (Console, API & React Components)

Testing your own web app? Add [`web/pinpoint-bridge.js`](web/pinpoint-bridge.js) to it and each pin also gets recent console errors, failed `fetch` calls and the React component you last clicked.

1. Click **Copy Snippet** in **Settings → Voice & Capture** and load it before your app, as a `<script>` or an import from client code.
2. On `localhost` it just works. On any other address it stays off until you open the site once with `?pinpoint=1`, so your visitors never get a permission prompt. `?pinpoint=0` turns it off again.
3. Chrome 142 and later asks once whether the site may reach this device. Click **Allow**.

Pinpoint listens on `127.0.0.1:47892` only while a session is running. Secrets are removed on arrival, and a pin only gets reports from the site it was made on. The script never reads request headers, cookies, request or response bodies, or what you type. While no session is running, the browser console may show a refused connection now and then, at most about two a minute.

## Privacy and performance by design

| What | How it works |
| --- | --- |
| **App size** | About 11 MB, native Swift |
| **Session size** | About 1–3 MB per 10 minutes |
| **MCP startup** | About 11 ms, started by your AI app on demand, with no background daemon |
| **Dictation** | On-device only. Whisper downloads once (about 218 MB); Apple's on-device recognizer covers until it's ready |
| **Secrets** | Recognized tokens, keys and OAuth redirect parameters are removed from URLs and text before anything is saved |
| **Password fields** | Background screenshots pause while macOS Secure Input is on or after you click a sensitive field. Keystrokes are never recorded |
| **Network** | No open port when idle. The optional Web Bridge accepts connections from this Mac only, and only during a session |
| **Backend** | None. Sessions stay in `~/.pinpoint/sessions/` until you copy, connect or ship them |

Redaction covers text and URLs, not pixels. Whatever is visible when you pin is in the screenshot, so check it in review before you share.

## Quick start

You need an Apple silicon Mac on macOS 14 or later and a recent Swift 6 toolchain, from Xcode or the Command Line Tools.

```sh
git clone https://github.com/saisharan221/pinpoint.git
cd pinpoint
./scripts/install-local.sh   # builds, installs to /Applications, opens it
```

Then grant two permissions from the menubar:

- **Screen Recording** (required) freezes the screen when you pin.
- **Accessibility** names the buttons and fields you click in the steps.

macOS asks for the microphone the first time you dictate. Local builds are ad-hoc signed, so it may ask for permissions again after a rebuild.

### Shortcuts

<p align="center">
  <img src="docs/images/settings-shortcuts.png" width="620" alt="Settings, Shortcuts: start or end session, pin issue, end and review, toggle voice">
</p>

Click any shortcut to record your own. `⌘⇧M` turns on live voice, so you can narrate while you browse and your next pin starts with what you just said. Only `⌘⇧R` is claimed all the time; the others belong to Pinpoint only during a session.

### Linear

In **Settings → Linear**, click **Get Key ↗**, create a personal API key and paste it in. It is stored in your Keychain. If your workspace has several teams, enter the team key too.

## MCP tools

All three are read-only.

| Tool | Returns |
| --- | --- |
| `pinpoint_get_latest_session` | The newest finished session: notes, expected behavior, steps, and annotated screenshots |
| `pinpoint_get_session` | The same for one session, by `sessionId` |
| `pinpoint_list_sessions` | Recent sessions with IDs, times and pin titles (`limit`, 10 by default) |

The first two attach up to six screenshots. Pass `includeImages: false` for text only.

<details>
<summary><b>Set up another MCP client by hand</b></summary>

<br>

Click **Copy Config** in **Settings → AI Apps**, or paste this. Pinpoint doesn't need to be open.

```json
{
  "mcpServers": {
    "pinpoint": {
      "command": "/Applications/Pinpoint.app/Contents/MacOS/Pinpoint",
      "args": ["--mcp"]
    }
  }
}
```

</details>

<details>
<summary><b>Use it from a shell</b></summary>

<br>

```sh
alias pinpoint=/Applications/Pinpoint.app/Contents/MacOS/Pinpoint

pinpoint --latest      # newest session as Markdown
pinpoint --list        # recent sessions as JSON
pinpoint --show <id>   # one session as Markdown
```

</details>

## Building a signed DMG for your team

You need an Apple Developer account with a *Developer ID Application* certificate in your Keychain.

```sh
# Once: saves your Apple ID, team ID and app-specific password
xcrun notarytool store-credentials pinpoint

DEVELOPER_ID="Developer ID Application: <Name> (<TEAMID>)" \
NOTARY_PROFILE=pinpoint VERSION=0.1.0 \
  ./scripts/notarize-dmg.sh   # → dist/Pinpoint-0.1.0.dmg
```

The script builds, signs, notarizes and staples, so teammates can open the DMG without security warnings.

## Running tests

With Xcode selected:

```sh
swift test
```

With only the Command Line Tools:

```sh
D=/Library/Developer/CommandLineTools/Library/Developer
swift test -Xswiftc -F$D/Frameworks -Xlinker -rpath -Xlinker $D/Frameworks -Xlinker -rpath -Xlinker $D/usr/lib
```

Design notes and performance budgets are in [ARCHITECTURE.md](ARCHITECTURE.md).
