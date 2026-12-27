<div align="center">

<img src="docs/images/icon.png" width="80" height="80" alt="Pinpoint icon">

# Pinpoint

**Talk, highlight, ship.**<br>
A native macOS QA recorder built for AI agents and Linear.

</div>

```sh
git clone https://github.com/saisharan221/pinpoint.git && cd pinpoint && ./scripts/install-local.sh
```

<div align="center">

Builds the app, puts it in Applications and opens it.<br>
Needs **macOS 14+ on Apple silicon** and Apple's free command line tools (`xcode-select --install`).

<sub>Prefer a download? Signed <code>.dmg</code> builds will be posted on <a href="https://github.com/saisharan221/pinpoint/releases">Releases</a>. There isn't one yet.</sub>

<img src="docs/images/hero-review.png" alt="Pinpoint's review window: three pins, a screenshot with boxes #1 and #2, one note, the page and React component, and buttons to copy the pins or ship them to Linear">

</div>

## How it works

1. **Start** · `⌘⇧R` · Use your app as usual. A small pill floats at the bottom of the screen.
2. **Talk and highlight** · `⌘⇧P` · The screen freezes. Drag boxes and say what's wrong; your words become the note.
3. **Review and ship** · `⌘⇧E` · Copy your pins, hand them to an AI agent, or send them to Linear.

<p align="center">
  <img src="docs/images/live-capture.png" alt="A frozen screen with highlight boxes #1 and #2 and a note filling in from dictation. Below it, the floating pill with Voice, Pin and End">
</p>

macOS asks for Screen Recording, which Pinpoint needs, and Accessibility, which adds the buttons you clicked to the repro steps. Every shortcut can be changed in Settings.

## Let your AI agent read your pins

<p align="center">
  <img src="docs/badges/claude-desktop.svg" height="32" alt="Claude Desktop">
  <img src="docs/badges/claude-code.svg" height="32" alt="Claude Code">
  <img src="docs/badges/codex.svg" height="32" alt="Codex">
  <img src="docs/badges/cursor.svg" height="32" alt="Cursor">
  <img src="docs/badges/antigravity.svg" height="32" alt="Antigravity">
  <img src="docs/badges/t3-code.svg" height="32" alt="T3 Code">
  <img src="docs/badges/vs-code.svg" height="32" alt="VS Code">
</p>

Click **Connect** in **Settings → AI Apps**, then ask: *"Fix the bugs in my latest Pinpoint session."* For T3 Code and other MCP apps, use **Copy Config** in the same place.

<p align="center">
  <img src="docs/images/settings-ai-apps.png" width="720" alt="Settings, AI Apps: Claude Desktop and Antigravity are connected; Claude Code, Codex, Cursor and VS Code each have a Connect button">
</p>

## Ship structured tickets to Linear

- **Everything needed to fix it:** uploaded screenshots, page URL and repro steps. Add the [Web Bridge](#more) for the React component, console errors and failed API calls.
- **Your choice of shape:** one issue per pin, or the whole session grouped into one.
- **No duplicates:** shipping again skips pins that already have an issue, and retrying after a failure picks up where it stopped.

Add your key once in **Settings → Linear**. It stays in your Keychain.

## More

<details>
<summary><b>Capture console errors, failed APIs and React components</b></summary>

<br>

Add the optional Web Bridge, [`web/pinpoint-bridge.js`](web/pinpoint-bridge.js), to your own web app. Click **Copy Snippet** in **Settings → Voice & Capture** and load it before your app, as a `<script>` or an import from client code.

- **On `localhost`** it just works.
- **On any other address** it stays off until you open the site once with `?pinpoint=1`, so visitors never see a permission prompt. `?pinpoint=0` turns it off again.
- **Chrome 142 and later** asks once whether the site may reach this device. Click **Allow**.

It talks only to Pinpoint on your Mac (`127.0.0.1:47892`), and only during a session. It never reads request headers, cookies, request or response bodies, or what you type.

</details>

<details>
<summary><b>Manual MCP config and CLI</b></summary>

<br>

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

Three read-only tools: `pinpoint_get_latest_session`, `pinpoint_get_session` and `pinpoint_list_sessions`. Pinpoint doesn't need to be open.

```sh
alias pinpoint=/Applications/Pinpoint.app/Contents/MacOS/Pinpoint

pinpoint --latest      # newest session as Markdown
pinpoint --list        # recent sessions as JSON
pinpoint --show <id>   # one session as Markdown
```

</details>

<details>
<summary><b>Privacy and performance</b></summary>

<br>

- **Small:** about 12 MB, native Swift. A 10-minute session is about 1–3 MB.
- **Offline dictation:** [WhisperKit](https://github.com/argmaxinc/WhisperKit) runs on the Apple Neural Engine. The model downloads once, about 218 MB.
- **Local:** there is no backend. Sessions stay in `~/.pinpoint/sessions/` until you copy, connect or ship them.
- **Secrets:** recognized tokens and keys are removed from URLs and text before saving. Keystrokes are never recorded.
- **Screenshots aren't redacted:** whatever is visible when you pin is in the image, so check it before you share.

</details>

<details>
<summary><b>Build a signed DMG and run the tests</b></summary>

<br>

You need an Apple Developer account with a *Developer ID Application* certificate in your Keychain.

```sh
# Once: saves your Apple ID, team ID and app-specific password
xcrun notarytool store-credentials pinpoint

DEVELOPER_ID="Developer ID Application: <Name> (<TEAMID>)" \
NOTARY_PROFILE=pinpoint VERSION=1.1.0 \
  ./scripts/notarize-dmg.sh   # → dist/Pinpoint-1.1.0.dmg
```

Run the tests with `swift test` if Xcode is selected. With only the command line tools:

```sh
D=/Library/Developer/CommandLineTools/Library/Developer
swift test -Xswiftc -F$D/Frameworks -Xlinker -rpath -Xlinker $D/Frameworks -Xlinker -rpath -Xlinker $D/usr/lib
```

Design notes and performance budgets are in [ARCHITECTURE.md](ARCHITECTURE.md).

</details>
