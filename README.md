# Pinpoint

A featherweight macOS menubar app for QA. Browse normally, pin what looks wrong, and hand the whole session to an agent
or Linear with screenshots, notes and repro steps attached. macOS 14+, Apple silicon, no third-party dependencies.

## Install locally

```sh
./scripts/install-local.sh   # builds, replaces /Applications/Pinpoint.app, opens it
```

Grant **Screen Recording** (required) and **Accessibility** (names the elements you click). Dictation asks for the
microphone the first time and runs entirely on-device; if your language has no on-device model, Pinpoint says so instead
of sending audio to Apple. Local builds are ad-hoc signed, so macOS may ask for permissions again after a rebuild.

## Use it

| Shortcut | Action |
| --- | --- |
| `⌘⇧R` | Start or end a session |
| `⌘⇧P` | Freeze the screen, drag one or more numbered boxes, type or dictate a note |
| `⌘⇧E` | End the session and review every pin |

`⌘⇧P` and `⌘⇧E` belong to Pinpoint only while a session is live; when idle, use **Quick Pin** in the menubar.

Turn on **Live Voice** in the floating pill to narrate while you browse. Your next pin starts with what you just said and
keeps listening while you draw. "It should…" becomes the expected behavior, and your exact words are kept alongside.

From review, **Copy for T3** puts the Markdown brief on your clipboard, or ship the selected pins to Linear.
Sessions live in `~/.pinpoint/sessions/` and never leave your Mac unless you export them.

## Connect T3 Code (MCP)

Add a stdio server; there is no daemon, and the app doesn't need to be open:

```json
{ "mcpServers": { "pinpoint": { "command": "/Applications/Pinpoint.app/Contents/MacOS/Pinpoint", "args": ["--mcp"] } } }
```

Then ask an agent to "fix the bugs in my latest Pinpoint session". Tools: `pinpoint_get_latest_session`,
`pinpoint_get_session` and `pinpoint_list_sessions`. The same binary works in a shell with `--latest`, `--list` and
`--show <id>`.

## Connect Linear

Paste a personal API key (Linear → Settings → Security & access) into Pinpoint's Settings; it is stored in your Keychain.
Without one, Pinpoint falls back to `LINEAR_API_KEY`, then Doppler, which it runs only when you click **Detect via
Doppler** or ship with no other key. The default team is `VID`.

## Release a DMG to the team

Needs an Apple Developer account with a *Developer ID Application* certificate in your Keychain.

```sh
xcrun notarytool store-credentials pinpoint   # once: Apple ID, team ID, app-specific password
DEVELOPER_ID="Developer ID Application: <Name> (<TEAMID>)" NOTARY_PROFILE=pinpoint VERSION=0.1.0 \
  ./scripts/notarize-dmg.sh                    # → dist/Pinpoint-0.1.0.dmg
```

## Develop

Run `swift test` with Xcode selected. For Command Line Tools only, use the flags at the top of
`Tests/PinpointTests/CoreTests.swift`. Design notes are in `ARCHITECTURE.md`.
