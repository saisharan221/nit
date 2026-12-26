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
            for app in [AgentApp.claudeCode, .cursor, .windsurf, .geminiCLI] {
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
            try home.write(#"{"mcpServers": {"pinpoint": {"args": [], "command": "/old/Pinpoint", "env": {"A": "1"}}}}"#, to: .cursor)
            #expect(home.connector().status(of: .cursor) == .needsUpdate)
            try home.connector().connect(.cursor)
            #expect(home.connector().status(of: .cursor) == .connected)
            let servers = try #require(home.json(.cursor)["mcpServers"] as? [String: [String: Any]])
            #expect(servers["pinpoint"]?["env"] as? [String: String] == ["A": "1"])
        }
    }

    @Test(arguments: ["{\"mcpServers\": ", "[1, 2]", "{\"mcpServers\": []}", "{\"mcpServers\": {\"pinpoint\": 1}}", "not json"])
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

    @Test func listsClaudeDesktopFirstAndDetectsTheRest() throws {
        try withHome { home in
            #expect(AgentApp.allCases.first == .claudeDesktop)
            #expect(AgentApp.allCases.allSatisfy { home.connector().status(of: $0) == .notInstalled })
            try home.makeFolder(".cursor")
            #expect(home.connector().status(of: .cursor) == .available)
            #expect(home.connector().status(of: .windsurf) == .notInstalled)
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
                  "--old",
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
            #expect(!updated.contains("--old"))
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
