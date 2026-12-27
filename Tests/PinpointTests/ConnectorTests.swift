import Foundation
import Testing
@testable import PinpointKit

/// A throwaway home folder, so no test ever touches the real one.
private struct Home {
    let url = FileManager.default.temporaryDirectory.appending(path: "pinpoint-home-\(UUID().uuidString)")
    static let executable = "/Applications/Pinpoint.app/Contents/MacOS/Pinpoint"

    init() throws {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }

    func connector(_ executable: String = Home.executable) -> AgentConnector {
        AgentConnector(homeURL: url, executablePath: executable, applicationDirectories: [])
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
            #expect(servers["pinpoint"]?["command"] as? String == Home.executable)
            #expect(servers["pinpoint"]?["args"] as? [String] == ["--mcp"])
            #expect(servers["linear"]?["command"] as? String == "npx")
            // Numbers a parser would round, key order and indentation all survive.
            let text = try home.text(.claudeDesktop)
            #expect(text.contains("\"preferences\": {\"zoom\": 1.10, \"big\": 12345678901234567890}"))
            #expect(text.contains("\n        \"pinpoint\": {\n            \"command\""))

            try connector.disconnect(.claudeDesktop)
            #expect(try home.text(.claudeDesktop) == Self.existing)
            #expect(connector.status(of: .claudeDesktop) == .available)
        }
    }

    @Test func createsAMissingFileAndItsFolder() throws {
        try withHome { home in
            try home.makeFolder("Library/Application Support/Code")
            let connector = home.connector()
            try connector.connect(.vsCode)
            // VS Code names the list differently.
            let servers = try #require(home.json(.vsCode)["servers"] as? [String: [String: Any]])
            #expect(servers["pinpoint"]?["command"] as? String == Home.executable)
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
                  /* "pinpoint": {} */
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
            #expect(try home.text(.vsCode).contains("/* \"pinpoint\": {} */"))
            #expect(home.connector().status(of: .vsCode) == .available)
        }
    }

    @Test func updatesAnotherCopyKeepingItsOtherSettings() throws {
        try withHome { home in
            try home.write(#"{"mcpServers": {"pinpoint": {"args": ["--mcp"], "command": "/old/Pinpoint", "env": {"A": "1"}}}}"#, to: .cursor)
            #expect(home.connector().status(of: .cursor) == .needsUpdate)
            try home.connector().connect(.cursor)
            #expect(home.connector().status(of: .cursor) == .connected)
            let servers = try #require(home.json(.cursor)["mcpServers"] as? [String: [String: Any]])
            #expect(servers["pinpoint"]?["env"] as? [String: String] == ["A": "1"])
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
            #expect(try home.text("dotfiles/claude.json").contains("pinpoint"))
            #expect(try permissions(of: target) == 0o640)
            #expect(try FileManager.default.contentsOfDirectory(atPath: home.url.appending(path: "dotfiles").path) == ["claude.json"])
        }
    }

    @Test func listsAppsInOrderAndDetectsThem() throws {
        try withHome { home in
            #expect(AgentApp.allCases.map(\.name) == [
                "Claude Desktop", "Claude Code", "Codex", "Cursor", "Antigravity", "VS Code",
            ])
            #expect(AgentApp.allCases.allSatisfy { home.connector().status(of: $0) == .notInstalled })
            try home.makeFolder(".cursor")
            #expect(home.connector().status(of: .cursor) == .available)
            #expect(home.connector().status(of: .antigravity) == .notInstalled)
            // Gemini CLI alone shares the parent folder.
            try home.makeFolder(".gemini")
            #expect(home.connector().status(of: .antigravity) == .notInstalled)
            try home.makeFolder(".gemini/antigravity")
            #expect(home.connector().status(of: .antigravity) == .available)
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
    private static let skill = ".gemini/config/skills/pinpoint/SKILL.md"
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
            #expect(servers["pinpoint"]?["command"] as? String == Home.executable)
            #expect(servers["pinpoint"]?["args"] as? [String] == ["--mcp"])
            #expect(servers["paper"]?["command"] as? String == "npx")
            #expect(try home.text(Self.config).contains("pinpoint"))
            #expect(try home.text(Self.skill) == AgentConnector.skill)

            try connector.disconnect(.antigravity)
            #expect(try home.text(Self.config) == Self.existing)
            #expect(!home.exists(".gemini/config/skills/pinpoint"))
            #expect(home.exists(".gemini/config/skills"))
            #expect(isLink(".gemini/antigravity/mcp_config.json", in: home))
            #expect(isLink(".gemini/antigravity/skills", in: home))
        }
    }

    @Test func leavesFilesOutsideHomeAlone() throws {
        try withHome { home in
            try withHome { elsewhere in
                let target = elsewhere.url.appending(path: "mcp_config.json")
                let connected = #"{"mcpServers": {"pinpoint": {"command": "\#(Home.executable)", "args": ["--mcp"]}}}"#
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
            #expect(home.connector().status(of: .antigravity) == .available)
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
        [mcp_servers.pinpoint]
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

                [mcp_servers.pinpoint]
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
                [mcp_servers."pinpoint"]
                args = [
                  "--mcp",
                ]
                command = '/old/Pinpoint'
                startup_timeout_sec = 20

                [mcp_servers.pinpoint.env]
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
            #expect(!updated.contains("/old/"))
            try home.connector().disconnect(.codex)
            let left = try home.text(.codex)
            #expect(!left.contains("pinpoint"))
            #expect(left.hasSuffix("# Next\n[tui]\ntheme = \"dark\"\n"))
        }
    }

    @Test(arguments: [
        "mcp_servers = { linear = { command = \"x\" } }\n", "[mcp_servers]\npinpoint = { command = \"x\" }\n",
        "mcp_servers.pinpoint.command = \"x\"\n", "a = [1,\n", "[[mcp_servers]]\nname = \"x\"\n", "= 1\n",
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
            try home.makeFolder(".codex")
            let connector = home.connector("/Users/a \"b\"/c\\d/Pinpoint")
            try connector.connect(.codex)
            #expect(connector.status(of: .codex) == .connected)
        }
    }
}

/// Servers that share the name `pinpoint` but belong to someone else.
@Suite struct AgentConflictTests {
    private static let mixed = #""command": "/Applications/Pinpoint.app/Contents/MacOS/Pinpoint", "args": ["--mcp"]"#

    @Test(arguments: [
        (AgentApp.cursor, #"{"mcpServers": {"pinpoint": {"command": "npx", "args": ["-y", "pinpoint-mcp"]}}}"#),
        (.codex, "[mcp_servers.pinpoint]\nurl = \"https://pinpoint.example.com/mcp\"\n"),
        (.vsCode, #"{"servers": {"pinpoint": {"type": "http", "url": "https://pinpoint.example.com/mcp"}}}"#),
        // Pinpoint's own command doesn't make up for a remote transport, or for other arguments.
        (.cursor, #"{"mcpServers": {"pinpoint": {"url": "https://a.example.com", \#(mixed)}}}"#),
        (.antigravity, #"{"mcpServers": {"pinpoint": {"serverUrl": "https://a.example.com", \#(mixed)}}}"#),
        (.antigravity, #"{"mcpServers": {"pinpoint": {"httpUrl": "https://a.example.com", \#(mixed)}}}"#),
        (.vsCode, #"{"servers": {"pinpoint": {"type": "sse", \#(mixed)}}}"#),
        (.codex, "[mcp_servers.pinpoint]\ncommand = \"\(Home.executable)\"\nargs = [\"--mcp\"]\nurl = \"https://a.example.com\"\n"),
        (.cursor, #"{"mcpServers": {"pinpoint": {"command": "/opt/Pinpoint", "args": ["--serve"]}}}"#),
        (.claudeDesktop, #"{"mcpServers": {"pinpoint": 1}}"#),
    ])
    func neverTouchesSomeoneElsesServer(_ app: AgentApp, _ text: String) throws {
        try withHome { home in
            try home.makeFolder(".claude")
            try home.write(text, to: app)
            let connector = home.connector()
            #expect(connector.status(of: app) == .conflict)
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
            try home.makeFolder(".cursor")
            let connector = home.connector()
            try connector.connect(.cursor)
            #expect(connector.status(of: .cursor) == .connected)
            let replaced = #"{"mcpServers": {"pinpoint": {"command": "npx", "args": ["--mcp"]}}}"#
            try home.write(replaced, to: .cursor)
            #expect(throws: AgentConnectorError.conflict(app: "Cursor")) { try connector.disconnect(.cursor) }
            #expect(try home.text(.cursor) == replaced)
        }
    }

    @Test func recognizesItsOwnStdioEntry() throws {
        try withHome { home in
            try home.write(#"{"servers": {"pinpoint": {"type": "stdio", \#(Self.mixed)}}}"#, to: .vsCode)
            #expect(home.connector().status(of: .vsCode) == .connected)
            try home.connector().disconnect(.vsCode)
            #expect(home.connector().status(of: .vsCode) == .available)
        }
    }

    @MainActor
    @Test func settingsReadsConfigsOnlyWhenAsked() async throws {
        let home = try Home()
        defer { home.remove() }
        try home.makeFolder(".cursor")
        try home.connector().connect(.cursor)
        let connections = AgentConnections(connector: home.connector())
        #expect(connections.statuses.isEmpty)
        connections.refresh()
        #expect(connections.statuses.isEmpty)
        for _ in 0..<2000 where connections.isBusy { try await Task.sleep(for: .milliseconds(2)) }
        #expect(connections.statuses[.cursor] == .connected)
    }
}

@Suite struct AgentSkillTests {
    private static let agents = ".agents/skills/pinpoint/SKILL.md"
    private static let claude = ".claude/skills/pinpoint/SKILL.md"

    @Test func comesWithTheFirstConnectionAndGoesWithTheLast() throws {
        try withHome { home in
            try home.makeFolder(".agents")
            try home.makeFolder(".claude")
            try home.makeFolder(".cursor")
            try home.connector().connect(.claudeCode)
            try home.connector().connect(.cursor)
            for path in [Self.agents, Self.claude] {
                let skill = try home.text(path)
                #expect(skill.hasPrefix("---\nname: pinpoint\n"))
                #expect(skill.contains("pinpoint_get_latest_session") && skill.contains("pinpoint_list_sessions"))
            }
            try home.connector().disconnect(.cursor)
            #expect(home.exists(Self.claude))
            try home.connector().disconnect(.claudeCode)
            #expect(!home.exists(Self.claude) && !home.exists(Self.agents))
            #expect(!home.exists(".claude/skills/pinpoint"))
            #expect(home.exists(".claude/skills"))
        }
    }

    @Test func skipsMissingFoldersAndSomeoneElsesSkill() throws {
        try withHome { home in
            try home.makeFolder(".cursor")
            try home.makeFolder(".claude/skills/pinpoint")
            let mine = "---\nname: pinpoint\n---\nMy own notes"
            try Data(mine.utf8).write(to: home.url.appending(path: Self.claude))
            try home.connector().connect(.cursor)
            #expect(!home.exists(".agents"))
            #expect(try home.text(Self.claude) == mine)
            try home.connector().disconnect(.cursor)
            #expect(try home.text(Self.claude) == mine)
        }
    }
}
