import Foundation
import Testing
@testable import NitKit

/// A throwaway home folder, so no test ever touches the real one.
private struct Home {
    let url = FileManager.default.temporaryDirectory.appending(path: "nit-home-\(UUID().uuidString)")
    static let executable = "/Applications/Renn.app/Contents/MacOS/Renn"

    /// Of an app in this home's own Applications folder.
    func executable(_ name: String) -> String {
        url.appending(path: "Applications/\(name).app/Contents/MacOS/\(name)").path(percentEncoded: false)
    }

    init() throws {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }

    func connector(_ executable: String = Home.executable) -> AgentConnector {
        AgentConnector(homeURL: url, executablePath: executable, applicationDirectories: [url.appending(path: "Applications")])
    }

    /// As if dragged to Applications, but never opened.
    func install(_ app: AgentApp) throws { try makeFolder("Applications/\(try #require(app.bundleName))") }

    /// Renn itself, installed for good.
    func installNit() throws -> AgentConnector {
        try makeFolder("Applications/Renn.app/Contents/MacOS")
        let executable = url.appending(path: "Applications/Renn.app/Contents/MacOS/Renn").path(percentEncoded: false)
        FileManager.default.createFile(atPath: executable, contents: Data(), attributes: [.posixPermissions: 0o755])
        return connector(executable)
    }

    func write(_ text: String, to app: AgentApp) throws {
        let file = connector().configURL(for: app)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: file)
    }

    func text(_ app: AgentApp) throws -> String { try text(app.configPath) }

    func text(_ path: String) throws -> String { try String(contentsOf: url.appending(path: path), encoding: .utf8) }

    func json(_ app: AgentApp) throws -> [String: Any] {
        try #require(JSONSerialization.jsonObject(with: Data(text(app).utf8)) as? [String: Any])
    }

    func exists(_ path: String) -> Bool {
        FileManager.default.fileExists(atPath: url.appending(path: path).path(percentEncoded: false))
    }

    func makeFolder(_ path: String) throws {
        try FileManager.default.createDirectory(at: url.appending(path: path), withIntermediateDirectories: true)
    }

    func remove() { try? FileManager.default.removeItem(at: url) }
}

private func withHome(_ body: (Home) throws -> Void) throws {
    let home = try Home()
    defer { home.remove() }
    try body(home)
}

private func permissions(of url: URL) throws -> Int? {
    try FileManager.default.attributesOfItem(atPath: url.path(percentEncoded: false))[.posixPermissions] as? Int
}

private func connectError(_ home: Home, _ app: AgentApp) -> AgentConnectorError? {
    do { try home.connector().connect(app); return nil } catch { return error as? AgentConnectorError }
}

@Suite struct AgentConnectorJSONTests {
    private static let existing = """
        {
            "globalShortcut": "Alt+Space",
            "mcpServers": {
                "linear": {
                    "command": "npx",
                    "args": ["-y", "mcp-remote", "https://mcp.linear.app/sse"],
                    "env": {"TOKEN": "a\\"b"}
                }
            },
            "preferences": {"zoom": 1.10, "big": 12345678901234567890}
        }

        """

    @Test func addsClaudeDesktopWithoutTouchingAnythingElse() throws {
        try withHome { home in
            try home.write(Self.existing, to: .claudeDesktop)
            let connector = home.connector()
            #expect(connector.status(of: .claudeDesktop) == .available)
            try connector.connect(.claudeDesktop)
            #expect(connector.status(of: .claudeDesktop) == .connected)

            let servers = try #require(home.json(.claudeDesktop)["mcpServers"] as? [String: [String: Any]])
            #expect(servers["renn"]?["command"] as? String == Home.executable)
            #expect(servers["renn"]?["args"] as? [String] == ["--mcp"])
            #expect(servers["linear"]?["command"] as? String == "npx")
            // Numbers a parser would round, key order and indentation all survive.
            let text = try home.text(.claudeDesktop)
            #expect(text.contains("\"preferences\": {\"zoom\": 1.10, \"big\": 12345678901234567890}"))
            #expect(text.contains("\n        \"renn\": {\n            \"command\""))

            try connector.disconnect(.claudeDesktop)
            #expect(try home.text(.claudeDesktop) == Self.existing)
            #expect(connector.status(of: .claudeDesktop) == .available)
        }
    }

    @Test func createsAMissingFileAndItsFolder() throws {
        try withHome { home in
            try home.install(.vsCode)
            let connector = home.connector()
            try connector.connect(.vsCode)
            // VS Code names the list differently.
            let servers = try #require(home.json(.vsCode)["servers"] as? [String: [String: Any]])
            #expect(servers["renn"]?["command"] as? String == Home.executable)
            #expect(try permissions(of: connector.configURL(for: .vsCode)) == 0o600)
        }
    }

    @Test(arguments: ["", "\n", "{}", "{ }", "{\"mcpServers\":{}}", "{\"a\":1}", "{\n  \"mcpServers\": {\n  }\n}\n"])
    func handlesEmptyAndCompactFiles(_ text: String) throws {
        try withHome { home in
            for app in [AgentApp.claudeCode, .cursor, .antigravity] {
                try home.write(text, to: app)
                try home.connector().connect(app)
                #expect(home.connector().status(of: app) == .connected)
                let hasKey = try home.json(app)["a"] as? Int == 1
                #expect(hasKey == text.contains("\"a\""))
                try home.connector().disconnect(app)
                #expect(home.connector().status(of: app) == .available)
                _ = try home.json(app)
            }
        }
    }

    @Test func keepsCommentsAndTrailingCommas() throws {
        try withHome { home in
            let text = """
                {
                  // Shared with the team
                  "servers": {
                    "github": { "url": "https://api.githubcopilot.com/mcp/" }, // hosted
                  },
                  /* "renn": {} */
                }
                """
            try home.write(text, to: .vsCode)
            try home.connector().connect(.vsCode)
            let connected = try home.text(.vsCode)
            #expect(connected.contains("// Shared with the team"))
            #expect(connected.contains("// hosted"))
            #expect(home.connector().status(of: .vsCode) == .connected)
            try home.connector().disconnect(.vsCode)
            #expect(try home.text(.vsCode).contains("// hosted"))
            #expect(try home.text(.vsCode).contains("/* \"renn\": {} */"))
            #expect(home.connector().status(of: .vsCode) == .available)
        }
    }

    @Test func updatesAnotherCopyKeepingItsOtherSettings() throws {
        try withHome { home in
            try home.write(#"{"mcpServers": {"renn": {"args": ["--mcp"], "command": "\#(home.executable("Renn"))", "env": {"A": "1"}}}}"#, to: .cursor)
            #expect(home.connector().status(of: .cursor) == .needsUpdate)
            try home.connector().connect(.cursor)
            #expect(home.connector().status(of: .cursor) == .connected)
            let servers = try #require(home.json(.cursor)["mcpServers"] as? [String: [String: Any]])
            #expect(servers["renn"]?["env"] as? [String: String] == ["A": "1"])
        }
    }

    @Test(arguments: ["{\"mcpServers\": ", "[1, 2]", "{\"mcpServers\": []}", "not json"])
    func leavesFilesItCannotReadAlone(_ text: String) throws {
        try withHome { home in
            try home.write(text, to: .claudeDesktop)
            guard case .unreadableConfig = connectError(home, .claudeDesktop) else {
                Issue.record("expected unreadableConfig")
                return
            }
            #expect(try home.text(.claudeDesktop) == text)
        }
    }

    @Test func followsASymlinkAndKeepsPermissions() throws {
        try withHome { home in
            try home.makeFolder("dotfiles")
            let target = home.url.appending(path: "dotfiles/claude.json")
            try Data("{}".utf8).write(to: target)
            try FileManager.default.setAttributes([.posixPermissions: 0o640], ofItemAtPath: target.path(percentEncoded: false))
            let link = home.connector().configURL(for: .claudeCode)
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)

            try home.connector().connect(.claudeCode)
            #expect(try FileManager.default.destinationOfSymbolicLink(atPath: link.path(percentEncoded: false)).hasSuffix("claude.json"))
            #expect(try home.text("dotfiles/claude.json").contains("renn"))
            #expect(try permissions(of: target) == 0o640)
            #expect(try FileManager.default.contentsOfDirectory(atPath: home.url.appending(path: "dotfiles").path) == ["claude.json"])
        }
    }

    @Test func listsAppsInOrderAndDetectsThem() throws {
        try withHome { home in
            #expect(AgentApp.allCases.map(\.name) == [
                "Claude Desktop", "Claude Code", "Codex", "Grok", "Antigravity", "VS Code",
            ])
            #expect(AgentApp.allCases.allSatisfy { home.connector().status(of: $0) == .notInstalled })
            try home.makeFolder(".claude")
            #expect(home.connector().status(of: .claudeCode) == .available)
            for app in AgentApp.allCases where app != .claudeCode {
                // What an uninstalled app leaves behind isn't the app.
                try FileManager.default.createDirectory(
                    at: home.connector().configURL(for: app).deletingLastPathComponent(), withIntermediateDirectories: true
                )
                #expect(home.connector().status(of: app) == .notInstalled)
                try home.write("", to: app)
                #expect(home.connector().status(of: app) == .available)
                try FileManager.default.removeItem(at: home.connector().configURL(for: app))
                try home.install(app)
                #expect(home.connector().status(of: app) == .available)
            }
        }
    }

    @Test func detectsAntigravityFromItsAppAlone() throws {
        try withHome { home in
            try home.makeFolder("Apps/Antigravity.app")
            let connector = AgentConnector(
                homeURL: home.url,
                executablePath: Home.executable,
                applicationDirectories: [home.url.appending(path: "Apps")]
            )
            #expect(connector.status(of: .antigravity) == .available)
            try connector.connect(.antigravity)
            #expect(connector.status(of: .antigravity) == .connected)
            #expect(home.exists(".gemini/antigravity/mcp_config.json"))
        }
    }
}

/// Antigravity keeps its settings and skills in `~/.gemini/config` and links to them from its own folder.
@Suite struct AgentSymlinkTests {
    private static let config = ".gemini/config/mcp_config.json"
    private static let skill = ".gemini/config/skills/renn/SKILL.md"
    private static let existing = #"{"mcpServers": {"paper": {"command": "npx", "args": ["paper"]}}}"#

    private func link(_ path: String, to target: URL, in home: Home) throws {
        try FileManager.default.createSymbolicLink(at: home.url.appending(path: path), withDestinationURL: target)
    }

    private func isLink(_ path: String, in home: Home) -> Bool {
        (try? FileManager.default.destinationOfSymbolicLink(atPath: home.url.appending(path: path).path)) != nil
    }

    @Test func editsAntigravityThroughLinksInsideHome() throws {
        try withHome { home in
            try home.makeFolder(".gemini/antigravity")
            try home.makeFolder(".gemini/config/skills")
            try Data(Self.existing.utf8).write(to: home.url.appending(path: Self.config))
            try link(".gemini/antigravity/mcp_config.json", to: home.url.appending(path: Self.config), in: home)
            try link(".gemini/antigravity/skills", to: home.url.appending(path: ".gemini/config/skills"), in: home)

            let connector = home.connector()
            #expect(connector.status(of: .antigravity) == .available)
            try connector.connect(.antigravity)
            #expect(connector.status(of: .antigravity) == .connected)
            let servers = try #require(home.json(.antigravity)["mcpServers"] as? [String: [String: Any]])
            #expect(servers["renn"]?["command"] as? String == Home.executable)
            #expect(servers["renn"]?["args"] as? [String] == ["--mcp"])
            #expect(servers["paper"]?["command"] as? String == "npx")
            #expect(try home.text(Self.config).contains("renn"))
            #expect(try home.text(Self.skill) == AgentConnector.skill)

            try connector.disconnect(.antigravity)
            #expect(try home.text(Self.config) == Self.existing)
            #expect(!home.exists(".gemini/config/skills/renn"))
            #expect(home.exists(".gemini/config/skills"))
            #expect(isLink(".gemini/antigravity/mcp_config.json", in: home))
            #expect(isLink(".gemini/antigravity/skills", in: home))
        }
    }

    @Test func leavesFilesOutsideHomeAlone() throws {
        try withHome { home in
            try withHome { elsewhere in
                let target = elsewhere.url.appending(path: "mcp_config.json")
                let connected = #"{"mcpServers": {"renn": {"command": "\#(Home.executable)", "args": ["--mcp"]}}}"#
                try home.makeFolder(".gemini/antigravity")
                try link(".gemini/antigravity/mcp_config.json", to: target, in: home)
                for text in [Self.existing, connected] {
                    try Data(text.utf8).write(to: target)
                    #expect(home.connector().status(of: .antigravity) == .available)
                    guard case .unreadableConfig = connectError(home, .antigravity) else {
                        Issue.record("expected unreadableConfig")
                        return
                    }
                    #expect(throws: AgentConnectorError.self) { try home.connector().disconnect(.antigravity) }
                    #expect(try elsewhere.text("mcp_config.json") == text)
                }
            }
        }
    }

    /// A sibling whose name starts like the home folder's isn't inside it, and neither is a linked parent folder.
    @Test func leavesLinkedFoldersOutsideHomeAlone() throws {
        try withHome { home in
            let sibling = URL(filePath: home.url.path(percentEncoded: false) + "-backup")
            defer { try? FileManager.default.removeItem(at: sibling) }
            try FileManager.default.createDirectory(at: sibling, withIntermediateDirectories: true)
            try home.makeFolder(".gemini")
            try link(".gemini/antigravity", to: sibling, in: home)
            guard case .unreadableConfig = connectError(home, .antigravity) else {
                Issue.record("expected unreadableConfig")
                return
            }
            #expect(try FileManager.default.contentsOfDirectory(atPath: sibling.path).isEmpty)
        }
    }

    @Test func connectsWithoutTheSkillWhenItsFolderIsOutsideHome() throws {
        try withHome { home in
            try withHome { elsewhere in
                try home.makeFolder(".gemini/antigravity")
                try link(".gemini/antigravity/skills", to: elsewhere.url, in: home)
                try home.connector().connect(.antigravity)
                #expect(home.connector().status(of: .antigravity) == .connected)
                #expect(try FileManager.default.contentsOfDirectory(atPath: elsewhere.url.path).isEmpty)
            }
        }
    }

    /// Opening a pipe would hang, so this also proves none of them is opened.
    @Test(arguments: ["pipe", "folder", "nowhere"])
    func leavesAnythingButARegularFileAlone(_ kind: String) throws {
        try withHome { home in
            try home.makeFolder(".gemini/antigravity")
            let target = home.url.appending(path: "target")
            switch kind {
            case "pipe": #expect(mkfifo(target.path, 0o600) == 0)
            case "folder": try home.makeFolder("target")
            default: break
            }
            try link(".gemini/antigravity/mcp_config.json", to: target, in: home)
            #expect(home.connector().status(of: .antigravity) == (kind == "nowhere" ? .notInstalled : .available))
            guard case .unreadableConfig = connectError(home, .antigravity) else {
                Issue.record("expected unreadableConfig")
                return
            }
            #expect(isLink(".gemini/antigravity/mcp_config.json", in: home))
            #expect(home.exists("target") == (kind != "nowhere"))
        }
    }
}

@Suite struct AgentConnectorCodexTests {
    private static let existing = """
        model = "gpt-6.2" # keep
        notes = \"\"\"
        [mcp_servers.renn]
        not a table
        \"\"\"

        [mcp_servers.linear]
        url = "https://mcp.linear.app/mcp"
        args = [
          "a", # one
          "]",
        ]

        # About projects
        [projects."/Users/me/app"]
        trust_level = "trusted"

        """

    @Test func addsAndRemovesOnlyItsOwnTable() throws {
        try withHome { home in
            try home.write(Self.existing, to: .codex)
            #expect(home.connector().status(of: .codex) == .available)
            try home.connector().connect(.codex)
            let text = try home.text(.codex)
            #expect(text == Self.existing + """

                [mcp_servers.renn]
                command = "\(Home.executable)"
                args = ["--mcp"]

                """)
            #expect(home.connector().status(of: .codex) == .connected)
            // Connecting twice changes nothing.
            try home.connector().connect(.codex)
            #expect(try home.text(.codex) == text)
            try home.connector().disconnect(.codex)
            #expect(try home.text(.codex) == Self.existing)
        }
    }

    @Test func updatesInTheMiddleAndRemovesSubtables() throws {
        try withHome { home in
            try home.write("""
                [mcp_servers."renn"]
                args = [
                  "--mcp",
                ]
                command = '\(home.executable("Renn"))'
                startup_timeout_sec = 20

                [mcp_servers.renn.env]
                A = "1"

                # Next
                [tui]
                theme = "dark"

                """, to: .codex)
            #expect(home.connector().status(of: .codex) == .needsUpdate)
            try home.connector().connect(.codex)
            let updated = try home.text(.codex)
            #expect(home.connector().status(of: .codex) == .connected)
            #expect(updated.contains("startup_timeout_sec = 20"))
            #expect(!updated.contains(home.executable("Renn")))
            try home.connector().disconnect(.codex)
            let left = try home.text(.codex)
            #expect(!left.contains("renn"))
            #expect(left.hasSuffix("# Next\n[tui]\ntheme = \"dark\"\n"))
        }
    }

    @Test(arguments: [
        "mcp_servers = { linear = { command = \"x\" } }\n", "[mcp_servers]\nrenn = { command = \"x\" }\n",
        "mcp_servers.renn.command = \"x\"\n", "a = [1,\n", "[[mcp_servers]]\nname = \"x\"\n", "= 1\n",
    ])
    func leavesFormsItCannotEditAlone(_ text: String) throws {
        try withHome { home in
            try home.write(text, to: .codex)
            guard case .unreadableConfig = connectError(home, .codex) else {
                Issue.record("expected unreadableConfig")
                return
            }
            #expect(try home.text(.codex) == text)
        }
    }

    @Test func escapesUnusualPaths() throws {
        try withHome { home in
            try home.install(.codex)
            let connector = home.connector("/Users/a \"b\"/c\\d/Renn")
            try connector.connect(.codex)
            #expect(connector.status(of: .codex) == .connected)
        }
    }
}

/// Servers that share the name `renn` but belong to someone else.
@Suite struct AgentConflictTests {
    private static let mixed = #""command": "/Applications/Renn.app/Contents/MacOS/Renn", "args": ["--mcp"]"#

    @Test(arguments: [
        (AgentApp.cursor, #"{"mcpServers": {"renn": {"command": "npx", "args": ["-y", "renn-mcp"]}}}"#),
        (.codex, "[mcp_servers.renn]\nurl = \"https://renn.example.com/mcp\"\n"),
        (.vsCode, #"{"servers": {"renn": {"type": "http", "url": "https://renn.example.com/mcp"}}}"#),
        // Renn's own command doesn't make up for a remote transport, or for other arguments.
        (.cursor, #"{"mcpServers": {"renn": {"url": "https://a.example.com", \#(mixed)}}}"#),
        (.antigravity, #"{"mcpServers": {"renn": {"serverUrl": "https://a.example.com", \#(mixed)}}}"#),
        (.antigravity, #"{"mcpServers": {"renn": {"httpUrl": "https://a.example.com", \#(mixed)}}}"#),
        (.vsCode, #"{"servers": {"renn": {"type": "sse", \#(mixed)}}}"#),
        (.codex, "[mcp_servers.renn]\ncommand = \"\(Home.executable)\"\nargs = [\"--mcp\"]\nurl = \"https://a.example.com\"\n"),
        (.cursor, #"{"mcpServers": {"renn": {"command": "/opt/Renn", "args": ["--serve"]}}}"#),
        (.cursor, #"{"mcpServers": {"renn": {"command": "/opt/tools/Renn", "args": ["--mcp"]}}}"#),
        (.codex, "[mcp_servers.renn]\ncommand = \"/opt/tools/Renn\"\nargs = [\"--mcp\"]\n"),
        (.cursor, #"{"mcpServers": {"renn": {"command": "/x/NotRenn.app/Contents/MacOS/Renn", "args": ["--mcp"]}}}"#),
        // A copy that isn't in one of the two Applications folders isn't known to be Renn.
        (.cursor, #"{"mcpServers": {"renn": {"command": "/old/Renn.app/Contents/MacOS/Renn", "args": ["--mcp"]}}}"#),
        // Neither does another program that is only called something similar.
        (.cursor, #"{"mcpServers": {"renn": {"command": "/usr/local/bin/renn", "args": ["--mcp"]}}}"#),
        (.claudeDesktop, #"{"mcpServers": {"renn": 1}}"#),
    ])
    func neverTouchesSomeoneElsesServer(_ app: AgentApp, _ text: String) throws {
        try withHome { home in
            try home.makeFolder(".claude")
            try home.write(text, to: app)
            let connector = home.connector()
            #expect(connector.status(of: app) == .conflict)
            #expect(connector.connectAllDetected(excluding: [.claudeCode]).skippedConflict == [app])
            #expect(throws: AgentConnectorError.conflict(app: app.name)) { try connector.connect(app) }
            #expect(try home.text(app) == text)
            #expect(throws: AgentConnectorError.conflict(app: app.name)) { try connector.disconnect(app) }
            #expect(try home.text(app) == text)
            #expect(!home.exists(".claude/skills"))
        }
    }

    /// Settings still shows Connected when the entry was replaced a moment ago.
    @Test func disconnectChecksAgainWhoOwnsTheEntry() throws {
        try withHome { home in
            try home.install(.cursor)
            let connector = home.connector()
            try connector.connect(.cursor)
            #expect(connector.status(of: .cursor) == .connected)
            let replaced = #"{"mcpServers": {"renn": {"command": "npx", "args": ["--mcp"]}}}"#
            try home.write(replaced, to: .cursor)
            #expect(throws: AgentConnectorError.conflict(app: "Grok")) { try connector.disconnect(.cursor) }
            #expect(try home.text(.cursor) == replaced)
        }
    }

    @Test func recognizesItsOwnStdioEntry() throws {
        try withHome { home in
            try home.write(#"{"servers": {"renn": {"type": "stdio", \#(Self.mixed)}}}"#, to: .vsCode)
            #expect(home.connector().status(of: .vsCode) == .connected)
            try home.connector().disconnect(.vsCode)
            #expect(home.connector().status(of: .vsCode) == .available)
        }
    }

    @MainActor
    @Test func settingsReadsConfigsOnlyWhenAsked() async throws {
        let home = try Home()
        defer { home.remove() }
        try home.install(.cursor)
        try home.connector().connect(.cursor)
        let defaults = try #require(UserDefaults(suiteName: home.url.lastPathComponent))
        let connections = AgentConnections(connector: home.connector(), settingsStore: SettingsStore(defaults: defaults))
        #expect(connections.statuses.isEmpty)
        connections.refresh()
        #expect(connections.statuses.isEmpty)
        for _ in 0..<2000 where connections.isBusy { try await Task.sleep(for: .milliseconds(2)) }
        #expect(connections.statuses[.cursor] == .connected)
    }
}

@Suite struct AgentSkillTests {
    private static let agents = ".agents/skills/renn/SKILL.md"
    private static let claude = ".claude/skills/renn/SKILL.md"

    @Test func comesWithTheFirstConnectionAndGoesWithTheLast() throws {
        try withHome { home in
            try home.makeFolder(".agents")
            try home.makeFolder(".claude")
            try home.install(.cursor)
            try home.connector().connect(.claudeCode)
            try home.connector().connect(.cursor)
            for path in [Self.agents, Self.claude] {
                let skill = try home.text(path)
                #expect(skill.hasPrefix("---\nname: renn\n"))
                #expect(skill.contains("renn_get_latest_session") && skill.contains("renn_list_sessions"))
            }
            try home.connector().disconnect(.cursor)
            #expect(home.exists(Self.claude))
            try home.connector().disconnect(.claudeCode)
            #expect(!home.exists(Self.claude) && !home.exists(Self.agents))
            #expect(!home.exists(".claude/skills/renn"))
            #expect(home.exists(".claude/skills"))
        }
    }

    @Test func skipsMissingFoldersAndSomeoneElsesSkill() throws {
        try withHome { home in
            try home.install(.cursor)
            try home.makeFolder(".claude/skills/renn")
            let mine = "---\nname: renn\n---\nMy own notes"
            try Data(mine.utf8).write(to: home.url.appending(path: Self.claude))
            try home.connector().connect(.cursor)
            #expect(!home.exists(".agents"))
            #expect(try home.text(Self.claude) == mine)
            try home.connector().disconnect(.cursor)
            #expect(try home.text(Self.claude) == mine)
        }
    }
}

/// The command Claude Code runs at the start of every session.
@Suite struct ClaudeCodeHookTests {
    private static let path = ".claude/settings.json"
    private static let command = "\"\(Home.executable)\" --hook session-start"
    private static let ours = #"{"type": "command", "command": "\"/Applications/Renn.app/Contents/MacOS/Renn\" --hook session-start", "timeout": 5}"#
    private static let existing = """
        {
          // keep me
          "model": "opus",
          "hooks": {
            "PreToolUse": [{"matcher": "Bash", "hooks": [{"type": "command", "command": "check.sh"}]}],
            "SessionStart": [
              { "matcher": "startup", "hooks": [{ "type": "command", "command": "mine.sh --hook session-start", "timeout": 1.50 }] }
            ]
          },
          "big": 12345678901234567890,
        }

        """

    private func save(_ text: String, in home: Home) throws {
        try home.makeFolder(".claude")
        try Data(text.utf8).write(to: home.url.appending(path: Self.path))
    }

    private func commands(_ home: Home) throws -> [String] {
        let root = try JSONSerialization.jsonObject(with: Data(home.text(Self.path).utf8), options: .json5Allowed) as? [String: Any]
        let groups = (root?["hooks"] as? [String: Any])?["SessionStart"] as? [[String: Any]] ?? []
        return groups.flatMap { $0["hooks"] as? [[String: Any]] ?? [] }.compactMap { $0["command"] as? String }
    }

    @Test(arguments: [existing, "{\n  \"model\": \"opus\"\n}\n", "{\"a\":1}", "{\"hooks\":{\"Stop\":[]}}"])
    func comesOnceAndGoesWithoutATrace(_ before: String) throws {
        try withHome { home in
            try save(before, in: home)
            let others = try commands(home)
            try home.connector().connect(.claudeCode)
            #expect(try commands(home) == others + [Self.command])
            let connected = try home.text(Self.path)
            try home.connector().connect(.claudeCode)
            #expect(home.connector().connectAllDetected().skillError == nil)
            #expect(try home.text(Self.path) == connected)
            try home.connector().disconnect(.claudeCode)
            #expect(try home.text(Self.path) == before)
        }
    }

    /// Someone may have put it next to a hook of theirs, more than once, or have another copy of Renn there.
    @Test func leavesExactlyOneAndRemovesOnlyItsOwn() throws {
        try withHome { home in
            let other = Self.ours.replacing("/Applications", with: home.url.path + "/Applications")
            let theirs = #"{"type": "command", "command": "mine.sh"}"#
            func settings(_ groups: String...) -> String { "{\"hooks\": {\"SessionStart\": [\(groups.joined(separator: ", "))]}}" }
            try save(settings("{\"hooks\": [\(other), \(theirs), \(Self.ours)]}", "{\"hooks\": [\(Self.ours)]}"), in: home)
            try home.connector().connect(.claudeCode)
            #expect(try commands(home) == ["mine.sh", Self.command])
            try home.connector().disconnect(.claudeCode)
            #expect(try home.text(Self.path).replacing(" ", with: "") == settings("{\"hooks\": [\(theirs)]}").replacing(" ", with: ""))

            let custom = settings("{\"matcher\": \"startup\", \"hooks\": [\(Self.ours.replacing("5}", with: "9}"))]}")
            try save(custom, in: home)
            try home.connector().connect(.claudeCode)
            #expect(try home.text(Self.path) == custom)
        }
    }

    @Test(arguments: ["{\"hooks\": ", "{\"hooks\": []}", "{\"hooks\": {\"SessionStart\": {}}}", "{\"hooks\": {\"SessionStart\": [1]}}"])
    func leavesSettingsItCannotReadAlone(_ text: String) throws {
        try withHome { home in
            try save(text, in: home)
            #expect(connectError(home, .claudeCode) == .unreadableConfig(app: "Claude Code", path: "~/.claude/settings.json"))
            #expect(home.connector().status(of: .claudeCode) == .connected)
            #expect(home.connector().connectAllDetected().skillError != nil)
            #expect(try home.text(Self.path) == text)
            try home.connector().disconnect(.claudeCode)
            #expect(home.connector().status(of: .claudeCode) == .available)
        }
    }

    /// Those who connected before the hook existed get it at launch, and a removal that failed is made up for.
    @Test func launchBringsTheHookInLine() throws {
        try withHome { home in
            try home.connector().connect(.claudeCode)
            #expect(!home.exists(".claude"))
            try home.makeFolder(".claude")
            try home.connector().connect(.cursor)
            #expect(!home.exists(Self.path))
            _ = home.connector().connectAtLaunch(disconnected: [])
            #expect(try commands(home) == [Self.command])
            let connected = try home.text(Self.path)
            try home.connector().disconnect(.claudeCode)
            try save(connected, in: home)
            _ = home.connector().connectAtLaunch(disconnected: [.claudeCode])
            #expect(try commands(home) == [])
        }
    }

    @Test func aShellRunsUnusualPathsAsTheyAre() {
        #expect(AgentConnector.hookCommand("/A \"b\" $c `d`\\/Renn") == #""/A \"b\" \$c \`d\`\\/Renn" --hook session-start"#)
    }
}

/// Renn was called Nit, whose server and skill it replaces.
@Suite struct FormerServerTests {
    private static let nit = "/Applications/Nit.app/Contents/MacOS/Nit"
    private static let formerSkill = "---\nname: nit\n---\n\(AgentConnector.formerSkillMarker)\n"

    @Test func replacesWhatAnInstalledNitLeft() throws {
        try withHome { home in
            try home.makeFolder(".claude/skills/nit")
            try Data(Self.formerSkill.utf8).write(to: home.url.appending(path: ".claude/skills/nit/SKILL.md"))
            let other = #""linear": {"command": "npx", "args": []}"#
            try home.write(#"{"mcpServers": {"nit": {"command": "\#(Self.nit)", "args": ["--mcp"]}, \#(other)}}"#, to: .claudeCode)
            try home.write(#"{"servers": {"nit": {"command": "\#(home.executable("Nit"))", "args": ["--mcp"]}}}"#, to: .vsCode)
            try home.write("""
                [mcp_servers.nit]
                command = "\(Self.nit)"
                args = ["--mcp"]

                [mcp_servers.nit.env]
                A = "1"

                [tui]
                theme = "dark"

                """, to: .codex)
            let connector = home.connector()
            #expect(connector.connectAllDetected() == AgentConnectionResult(connected: [.claudeCode, .codex, .vsCode]))
            for app in [AgentApp.claudeCode, .codex, .vsCode] {
                #expect(connector.status(of: app) == .connected)
                #expect(try !home.text(app).contains("nit"))
            }
            #expect(try home.text(.claudeCode).contains(other) && home.text(.codex).contains("[tui]\ntheme = \"dark\""))
            #expect(home.exists(".claude/skills/renn/SKILL.md") && !home.exists(".claude/skills/nit"))

            // Nit was opened once more and connected itself again.
            try home.write(#"{"mcpServers": {"nit": {"command": "\#(Self.nit)", "args": ["--mcp"]}, "renn": {"command": "\#(Home.executable)", "args": ["--mcp"]}}}"#, to: .claudeCode)
            #expect(connector.connectAllDetected().connected == [.claudeCode])
            #expect(try !home.text(.claudeCode).contains("nit"))
        }
    }

    @Test(arguments: [
        #""command": "/old/Nit.app/Contents/MacOS/Nit", "args": ["--mcp"]"#, #""command": "npx", "args": ["nit-mcp"]"#,
        #""command": "/Applications/Nit.app/Contents/MacOS/Nit", "args": ["--serve"]"#,
        #""command": "/Applications/../Applications/Nit.app/Contents/MacOS/Nit", "args": ["--mcp"]"#,
        #""command": "/Applications/Nit.app/Contents/MacOS/Nit", "args": ["--mcp"], "url": "https://a.example.com""#,
    ])
    func neverTouchesAnotherServerOfThatName(entry: String) throws {
        try withHome { home in
            try home.makeFolder(".claude/skills/nit")
            let skill = "---\nname: nit\n---\nMy own notes"
            try Data(skill.utf8).write(to: home.url.appending(path: ".claude/skills/nit/SKILL.md"))
            try home.write("{\"mcpServers\": {\"nit\": {\(entry)}}}", to: .cursor)
            #expect(home.connector().connectAllDetected().connected == [.claudeCode, .cursor])
            #expect(home.connector().status(of: .cursor) == .connected)
            #expect(try home.text(.cursor).contains("\"nit\": {\(entry)}"))
            #expect(try home.text(".claude/skills/nit/SKILL.md") == skill)
        }
    }

    /// Turned off in Codex is a no, which the new name must not turn into a yes.
    @Test func aNitTurnedOffKeepsRennOffUntilConnectedByHand() throws {
        try withHome { home in
            let text = "[mcp_servers.nit]\ncommand = \"\(Self.nit)\"\nargs = [\"--mcp\"]\nenabled = false\n"
            try home.write(text, to: .codex)
            #expect(home.connector().status(of: .codex) == .disabled)
            #expect(home.connector().connectAllDetected() == AgentConnectionResult())
            #expect(try home.text(.codex) == text)
            try home.connector().connect(.codex)
            #expect(home.connector().status(of: .codex) == .connected)
            #expect(try !home.text(.codex).contains("nit"))
        }
    }
}

extension FormerServerTests {
    /// Disconnected in Nit or Renn, so neither may stay, even next to someone else's `renn`.
    @Test func removesNitFromDisconnectedAppsAtLaunch() throws {
        try withHome { home in
            let nit = #""nit": {"command": "/Applications/Nit.app/Contents/MacOS/Nit", "args": ["--mcp"]}"#
            let other = #""linear": {"command": "npx", "args": []}"#, foreign = #""renn": {"command": "npx", "args": ["renn-mcp"]}"#
            let custom = #"{"mcpServers": {"nit": {"command": "npx", "args": ["nit-mcp"]}}}"#
            try home.write("{\"mcpServers\": {\(nit), \(other)}}", to: .claudeCode)
            try home.write("{\"mcpServers\": {\(nit), \(foreign)}}", to: .cursor)
            try home.write(custom, to: .claudeDesktop)
            try home.write("[mcp_servers.nit]\ncommand = \"/Applications/Nit.app/Contents/MacOS/Nit\"\nargs = [\"--mcp\"]\nenabled = false\n", to: .codex)
            try home.makeFolder(".claude/skills/nit")
            try Data("\(AgentConnector.formerSkillMarker)\n".utf8).write(to: home.url.appending(path: ".claude/skills/nit/SKILL.md"))
            #expect(home.connector().connectAtLaunch(disconnected: Set(AgentApp.allCases)) == AgentConnectionResult())
            #expect(try !home.text(.claudeCode).contains("nit") && home.text(.claudeCode).contains(other))
            #expect(try !home.text(.cursor).contains("Nit.app") && home.text(.cursor).contains(foreign))
            #expect(try home.text(.claudeDesktop) == custom && !home.text(.codex).contains("nit"))
            #expect(!home.exists(".claude/skills/nit") && !home.exists(".claude/skills/renn"))
        }
    }
}

@Suite struct ConnectAllDetectedTests {
    private static let conflict = #"{"mcpServers": {"renn": {"command": "npx", "args": ["renn-mcp"]}}}"#

    @Test func connectsWhatIsHereAndCreatesNothingForTheRest() throws {
        try withHome { home in
            try home.makeFolder(".claude")
            try home.install(.codex)
            try home.write(#"{"mcpServers": {"renn": {"command": "\#(home.executable("Renn"))", "args": ["--mcp"]}}}"#, to: .cursor)
            #expect(home.connector().status(of: .cursor) == .needsUpdate)

            let result = home.connector().connectAllDetected()
            #expect(result == AgentConnectionResult(connected: [.claudeCode, .codex, .cursor]))
            for app in result.connected { #expect(home.connector().status(of: app) == .connected) }
            #expect(try permissions(of: home.connector().configURL(for: .codex)) == 0o600)
            #expect(home.exists(".claude/skills/renn/SKILL.md"))
            for app in [AgentApp.claudeDesktop, .antigravity, .vsCode] { #expect(home.connector().status(of: app) == .notInstalled) }
            #expect(try FileManager.default.contentsOfDirectory(atPath: home.url.path).sorted()
                == [".claude", ".claude.json", ".codex", ".cursor", "Applications"])

            // Nothing is left to do, so nothing is written.
            let text = try home.text(.cursor)
            #expect(home.connector().connectAllDetected() == AgentConnectionResult())
            #expect(try home.text(.cursor) == text)
        }
    }

    @Test func leavesAnEmptyHomeEmpty() throws {
        try withHome { home in
            #expect(home.connector().connectAllDetected() == AgentConnectionResult())
            let files = try FileManager.default.contentsOfDirectory(atPath: home.url.path)
            #expect(files.isEmpty)
        }
    }

    @Test func troubleWithOneAppNeverStopsTheOthers() throws {
        try withHome { home in
            try home.write("{\"mcpServers\": ", to: .claudeDesktop)
            try home.write("a = [1,\n", to: .codex)
            try home.write(Self.conflict, to: .cursor)
            try home.install(.antigravity)
            try home.install(.vsCode)

            let result = home.connector().connectAllDetected()
            #expect(result.connected == [.antigravity, .vsCode])
            #expect(result.skippedConflict == [.cursor])
            #expect(Set(result.failed.keys) == [.claudeDesktop, .codex])
            #expect(try home.text(.claudeDesktop) == "{\"mcpServers\": ")
            #expect(try home.text(.codex) == "a = [1,\n")
            #expect(try home.text(.cursor) == Self.conflict)
        }
    }

    @Test func installsNoSkillWhenNothingWasConnected() throws {
        try withHome { home in
            try home.makeFolder(".agents")
            try home.write(Self.conflict, to: .cursor)
            #expect(home.connector().connectAllDetected().connected.isEmpty)
            #expect(!home.exists(".agents/skills"))
        }
    }

    @Test func leavesExcludedAppsAlone() throws {
        try withHome { home in
            try home.install(.cursor)
            try home.install(.codex)
            #expect(home.connector().connectAllDetected(excluding: [.cursor]).connected == [.codex])
            #expect(!home.exists(".cursor/mcp.json"))
        }
    }
}

/// What Settings, the welcome guide and every launch share.
@MainActor
@Suite struct AgentConnectionsTests {
    private func withConnections(
        claudeOpenedAt: @escaping @MainActor () -> Date? = { nil },
        _ body: @MainActor (Home, SettingsStore, _ launch: @MainActor () -> AgentConnections) async throws -> Void
    ) async throws {
        let home = try Home()
        let suite = home.url.lastPathComponent
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer {
            home.remove()
            defaults.removePersistentDomain(forName: suite)
        }
        let store = SettingsStore(defaults: defaults)
        let connector = try home.installNit()
        try await body(home, store) {
            AgentConnections(connector: connector, settingsStore: store, claudeOpenedAt: claudeOpenedAt)
        }
    }

    @Test func aDisconnectedAppStaysThatWayUntilTheUserConnectsIt() async throws {
        try await withConnections { home, store, launch in
            try home.install(.cursor)
            try home.install(.codex)
            var connections = launch()
            await connections.connectDetected().value
            #expect(connections.connectedCount == 2 && !connections.canConnectMore)

            await connections.disconnect(.cursor).value
            #expect(store.load().disconnectedAgentApps == ["cursor"])

            connections = launch()
            await connections.connectDetected().value
            #expect(connections.statuses[.cursor] == .available && connections.statuses[.codex] == .connected)
            #expect(connections.canConnectMore)

            await connections.connect(.cursor).value
            #expect(store.load().disconnectedAgentApps.isEmpty)

            // The other installed copy took over; the next launch takes it back, since the user reconnected it.
            try home.write(#"{"mcpServers": {"renn": {"command": "\#(Home.executable)", "args": ["--mcp"]}}}"#, to: .cursor)
            connections = launch()
            await connections.connectDetected().value
            #expect(connections.statuses[.cursor] == .connected)
        }
    }

    @Test func connectAllIncludesDisconnectedAppsButForgetsOnlyWhatItConnected() async throws {
        try await withConnections { home, store, launch in
            try home.install(.cursor)
            try home.write("a = [1,\n", to: .codex)
            var settings = NitSettings()
            settings.disconnectedAgentApps = ["cursor", "codex", "someFutureApp"]
            try store.save(settings)
            let connections = launch()
            await connections.connectAll().value
            #expect(connections.statuses[.cursor] == .connected)
            #expect(store.load().disconnectedAgentApps == ["codex", "someFutureApp"])
            #expect(connections.errorMessage?.contains("Codex") == true)
        }
    }

    /// Clicked while the launch is still connecting.
    @Test func disconnectingWinsOverALaunchUnderWay() async throws {
        try await withConnections { home, store, launch in
            try home.install(.cursor)
            let connections = launch()
            connections.connectDetected()
            #expect(connections.isBusy)
            connections.connect(.cursor)
            await connections.disconnect(.cursor).value
            #expect(!connections.isBusy && connections.statuses[.cursor] == .available)
            #expect(store.load().disconnectedAgentApps == ["cursor"])
        }
    }

    @Test func asksToRestartClaudeOnlyWhileTheOldOneIsOpen() async throws {
        var openedAt: Date? = .distantPast
        try await withConnections(claudeOpenedAt: { openedAt }) { home, _, launch in
            try home.install(.claudeDesktop)
            let connections = launch()
            await connections.connectDetected().value
            #expect(connections.needsClaudeRestart)
            openedAt = Date()
            connections.refresh()
            while connections.isBusy { await Task.yield() }
            #expect(!connections.needsClaudeRestart)
        }
    }

    /// Settings saves its own copy, from before the click.
    @Test func anOpenSettingsWindowDoesNotUndoADisconnect() async throws {
        try await withController(SessionEnvironment()) { controller, _, _ in
            var stale = controller.settingsStore.load()
            await controller.agents.disconnect(.cursor).value
            stale.linearTeamKey = "ENG"
            try controller.applySettings(stale)
            #expect(controller.settingsStore.load().disconnectedAgentApps == ["cursor"])
            #expect(controller.settingsStore.load().linearTeamKey == "ENG")
        }
    }

    @Test func settingsFromBeforeLoadWithNothingDisconnected() throws {
        let older = try JSONDecoder().decode(NitSettings.self, from: Data(#"{"linearTeamKey":"ENG"}"#.utf8))
        #expect(older.disconnectedAgentApps.isEmpty && older.linearTeamKey == "ENG")
        var settings = older
        settings.disconnectedAgentApps = ["cursor"]
        #expect(try JSONDecoder().decode(NitSettings.self, from: JSONEncoder().encode(settings)) == settings)
    }

    // MARK: Launch

    /// A build folder, a mounted disk image, or a copy still in Downloads.
    @Test func onlyAnInstalledNitConnectsAppsByItself() async throws {
        try await withConnections { home, store, launch in
            try home.install(.cursor)
            try home.connector().connect(.cursor)
            let before = try home.text(.cursor)
            for path in ["dist/Renn.app", "Applications/tools/Renn.app", "Applications/../dist/Renn.app"] {
                try home.makeFolder("\(path)/Contents/MacOS")
                let executable = home.url.path(percentEncoded: false) + "/\(path)/Contents/MacOS/Renn"
                FileManager.default.createFile(atPath: executable, contents: Data(), attributes: [.posixPermissions: 0o755])
                let build = AgentConnections(connector: home.connector(executable), settingsStore: store, claudeOpenedAt: { nil })
                await build.connectDetected().value
                #expect(try home.text(.cursor) == before)
                #expect(build.statuses[.cursor] == .needsUpdate)
            }
            let missing = AgentConnector(
                homeURL: home.url, executablePath: Home.executable, applicationDirectories: [home.url.appending(path: "Elsewhere")]
            )
            #expect(!missing.isInstalledForGood)
            let connections = launch()
            await connections.connectDetected().value
            #expect(connections.statuses[.cursor] == .connected)
        }
    }

    /// macOS runs it from a path that won't last, so the connector hands out the installed copy's, which is there.
    @Test func aTranslocatedCopyChangesNothingByItself() async throws {
        try await withConnections { home, store, launch in
            for app in [AgentApp.cursor, .codex] { try home.install(app) }
            try launch().connector.connect(.codex)
            var settings = NitSettings()
            settings.disconnectedAgentApps = ["codex"]
            try store.save(settings)
            let before = try home.text(.codex)

            let connector = launch().connector
            #expect(connector.isInstalledForGood)
            let translocated = AgentConnections(
                connector: connector, settingsStore: store,
                bundleURL: URL(filePath: "/private/var/folders/a/T/AppTranslocation/B-C/d/Renn.app"), claudeOpenedAt: { nil }
            )
            await translocated.connectDetected().value
            #expect(translocated.statuses[.cursor] == .available && translocated.statuses[.codex] == .connected)
            #expect(try !home.exists(AgentApp.cursor.configPath) && home.text(.codex) == before)

            let moved = launch()
            await moved.connectDetected().value
            #expect(moved.statuses[.cursor] == .connected && moved.statuses[.codex] == .available)
        }
    }

    /// "Keep Here", then Connect All, and only later moved to Applications, by which time the disk image is gone.
    @Test(arguments: ["/Volumes/Renn \(UUID().uuidString)/Renn.app", "~/Downloads/Renn.app", "~/Downloads/Renn 2.app"], [false, true])
    func movingTakesOverWhatATemporaryCopyConnected(bundle: String, isDisconnected: Bool) async throws {
        try await withConnections { home, store, launch in
            for app in [AgentApp.cursor, .codex] { try home.install(app) }
            try home.makeFolder(".claude")
            let bundle = bundle.replacing("~", with: home.url.path)
            let temporary = AgentConnections(
                connector: home.connector("\(bundle)/Contents/MacOS/Renn"), settingsStore: store, claudeOpenedAt: { nil }
            )
            // Not by itself.
            await temporary.connectDetected().value
            #expect(temporary.connectedCount == 0 && temporary.canConnectMore && !home.exists(AgentApp.cursor.configPath))
            await temporary.connectAll().value
            #expect(temporary.connectedCount == 3)
            for path in [AgentApp.cursor.configPath, AgentApp.codex.configPath, AgentApp.claudeCode.configPath, ".claude/settings.json"] {
                #expect(try home.text(path).replacing("\\/", with: "/").contains(bundle))
            }

            if isDisconnected {
                var settings = store.load()
                settings.disconnectedAgentApps = Set(AgentApp.allCases.map(\.rawValue))
                try store.save(settings)
            }
            let moved = launch()
            #expect(moved.connector.status(of: .cursor) == .needsUpdate)
            await moved.connectDetected().value
            #expect(moved.errorMessage == nil && moved.connectedCount == (isDisconnected ? 0 : 3))
            for path in [AgentApp.cursor.configPath, AgentApp.codex.configPath, AgentApp.claudeCode.configPath, ".claude/settings.json"] {
                let text = try home.text(path).replacing("\\/", with: "/")
                #expect(!text.contains(bundle))
                #expect(text.components(separatedBy: moved.connector.executablePath).count == (isDisconnected ? 1 : 2))
            }
        }
    }

    /// Quit, or crashed, between remembering the choice and changing the app's settings.
    @Test(arguments: [true, false])
    func launchFinishesADisconnectThatWasCutShort(fromAnotherCopy: Bool) async throws {
        try await withConnections { home, store, launch in
            try home.install(.cursor)
            try home.install(.codex)
            try (fromAnotherCopy ? home.connector() : launch().connector).connect(.cursor)
            var settings = NitSettings()
            settings.disconnectedAgentApps = ["cursor"]
            try store.save(settings)
            let connections = launch()
            await connections.connectDetected().value
            #expect(connections.statuses[.cursor] == .available && connections.statuses[.codex] == .connected)
            #expect(try !home.text(.cursor).contains("Renn.app"))
            #expect(store.load().disconnectedAgentApps == ["cursor"])
        }
    }

    @Test func quittingWaitsForADisconnectUnderWay() async throws {
        try await withController(SessionEnvironment()) { controller, _, _ in
            let connector = controller.agents.connector
            let config = connector.configURL(for: .cursor)
            try FileManager.default.createDirectory(at: config.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data().write(to: config)
            try connector.connect(.cursor)
            controller.agents.disconnect(.cursor)
            #expect(await controller.prepareToQuit())
            #expect(!controller.agents.isBusy && connector.status(of: .cursor) == .available)
            #expect(controller.settingsStore.load().disconnectedAgentApps == ["cursor"])
        }
    }

    /// Whatever the user had disconnected is in there, so nothing is connected, not even after a later save replaced it.
    @Test func unreadableSettingsConnectNothingAtLaunch() async throws {
        try await withConnections { home, store, launch in
            try home.install(.cursor)
            let defaults = try #require(UserDefaults(suiteName: home.url.lastPathComponent))
            defaults.set(["disconnectedAgentApps": ["cursor"], "webBridgePort": "not a number"], forKey: "renn.settings")
            var connections = launch()
            await connections.connectDetected().value
            #expect(connections.statuses[.cursor] == .available)
            #expect(defaults.dictionary(forKey: "renn.settings")?["webBridgePort"] as? String == "not a number")

            try store.save(store.load())
            connections = launch()
            await connections.connectDetected().value
            #expect(connections.statuses[.cursor] == .available)
            // Still theirs to connect by hand.
            await connections.connectAll().value
            #expect(connections.statuses[.cursor] == .connected)
        }
    }

    @Test func onlyConnectingByHandTurnsADisabledCodexServerOn() async throws {
        try await withConnections { home, _, launch in
            for command in [Home.executable, launch().connector.executablePath] {
                let text = "[mcp_servers.renn]\nenabled = false # not now\ncommand = \"\(command)\"\nargs = [\"--mcp\"]\nstartup_timeout_sec = 9\n"
                try home.write(text, to: .codex)
                let connections = launch()
                await connections.connectDetected().value
                #expect(connections.statuses[.codex] == .disabled && connections.connectedCount == 0)
                #expect(!connections.canConnectMore)
                await connections.connectAll().value
                #expect(try home.text(.codex) == text)

                await connections.connect(.codex).value
                #expect(connections.statuses[.codex] == .connected && connections.errorMessage == nil)
                let on = try home.text(.codex)
                #expect(on.contains("enabled = true") && !on.contains("false") && on.contains("startup_timeout_sec = 9"))
            }
        }
    }

    @Test func aSkillThatCouldNotBeSavedIsSavedAtTheNextLaunch() async throws {
        try await withConnections { home, _, launch in
            try home.makeFolder(".agents")
            try home.install(.cursor)
            // A file where the folder should go.
            let blocker = home.url.appending(path: ".agents/skills/renn")
            try home.makeFolder(".agents/skills")
            try Data().write(to: blocker)
            #expect(launch().connector.connectAllDetected().connected == [.cursor])
            #expect(!home.exists(".agents/skills/renn/SKILL.md"))

            try FileManager.default.removeItem(at: blocker)
            await launch().connectDetected().value
            #expect(try home.text(".agents/skills/renn/SKILL.md") == AgentConnector.skill)
            // From then on it is left as it is.
            let path = home.url.appending(path: ".agents/skills/renn/SKILL.md").path
            let saved = try FileManager.default.attributesOfItem(atPath: path)[.systemFileNumber] as? Int
            await launch().connectDetected().value
            #expect(try FileManager.default.attributesOfItem(atPath: path)[.systemFileNumber] as? Int == saved)
        }
    }
}
