import Foundation

/// `Renn --hook session-start`, which Claude Code runs at the start of every session. Prints the rules saved for the
/// project it starts in, which Claude Code adds to the agent's context.
///
/// Must never get in the way: whatever goes wrong, it prints nothing and exits with 0.
public enum SessionStartHook {
    static let arguments = ["--hook", "session-start"]
    /// Claude Code holds the first prompt back until the hook is done.
    private static let patience: TimeInterval = 2
    static let maxRules = 20
    static let maxLength = 2_000
    private static let maxRuleLength = 400

    /// Also true for hooks this version doesn't know, which must not open the app either.
    public static func handles(_ arguments: [String]) -> Bool { arguments.dropFirst().first == Self.arguments[0] }

    public static func run(arguments: [String], store: SessionStore = SessionStore()) -> Never {
        guard Array(arguments.dropFirst()) == Self.arguments else { exit(0) }
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + patience) { _exit(0) }
        if let input = try? FileHandle.standardInput.readToEnd(), let output = output(for: input, store: store) {
            try? FileHandle.standardOutput.write(contentsOf: output)
        }
        exit(0)
    }

    /// Nil when there is nothing to say.
    static func output(for input: Data, store: SessionStore) -> Data? {
        guard let event = try? JSONSerialization.jsonObject(with: input) as? [String: Any],
              let folder = event["cwd"] as? String, folder.hasPrefix("/"),
              // Looking something up would create it.
              FileManager.default.fileExists(atPath: store.baseURL.appending(path: MemoryStore.fileName).path)
        else { return nil }
        let keys = Workspace(containing: URL(filePath: folder)).projectKeys
        guard let rules = try? store.recall({ try $0.rules(for: keys) }), !rules.isEmpty else { return nil }
        return try? JSONSerialization.data(
            withJSONObject: ["hookSpecificOutput": ["hookEventName": "SessionStart", "additionalContext": context(rules)]],
            options: [.sortedKeys, .withoutEscapingSlashes]
        )
    }

    /// - Parameter rules: Newest first.
    static func context(_ rules: [ProjectNote]) -> String {
        var projects: [String] = []
        for key in rules.map({ MarkdownExporter.singleLine($0.projectKey) })
            where !projects.contains(where: { $0.caseInsensitiveCompare(key) == .orderedSame }) { projects.append(key) }
        let heading = "Renn saved rules for \(projects.joined(separator: ", ")):"
        let ending = "(Use renn_recall if you need screenshots or full walkthroughs.)"
        func rest(_ count: Int) -> String { "- \(count) older rules left out. Find them with renn_recall." }

        var room = maxLength - heading.count - ending.count - rest(rules.count).count - 3
        var lines: [String] = []
        for rule in rules.prefix(maxRules) {
            let text = MarkdownExporter.singleLine(rule.note)
            let line = "- " + (text.count > maxRuleLength ? text.prefix(maxRuleLength) + "…" : text)
            guard line.count + 1 <= room else { break }
            room -= line.count + 1
            lines.append(line)
        }
        if lines.count < rules.count { lines.append(rest(rules.count - lines.count)) }
        return ([heading] + lines + [ending]).joined(separator: "\n")
    }
}

/// The project a folder belongs to. Reads git's files itself, as `git` may be missing, slow, or ask to be installed.
struct Workspace {
    /// What rules about it may be saved under. Exact names only, so no project ever gets the rules of another. A rule for
    /// `localhost:3000` could be about any of them, so it is never here.
    let projectKeys: [String]

    init(containing folder: URL) {
        let folder = folder.standardizedFileURL
        var root = folder
        while !Self.exists(root.appending(path: ".git")), root.path != "/" { root.deleteLastPathComponent() }
        guard let git = Self.gitFolder(of: root) else {
            projectKeys = Self.keys([folder.lastPathComponent, Self.homepage(in: folder)])
            return
        }
        // A linked worktree can be called anything, so the repository it belongs to counts.
        let main = git.lastPathComponent == ".git" ? git.deletingLastPathComponent() : root
        projectKeys = Self.keys([main.lastPathComponent, Self.remoteName(in: git), Self.homepage(in: root)])
    }

    private static func keys(_ names: [String?]) -> [String] {
        names.compactMap(\.self).map(MemoryPlace.projectKey).filter { !$0.isEmpty && $0 != "/" }
    }

    /// Where the repository keeps its config. Worktrees and submodules have a file that points there.
    private static func gitFolder(of root: URL) -> URL? {
        let git = root.appending(path: ".git")
        guard let pointer = text(git) else { return exists(git) ? git : nil }
        guard let path = pointer.firstMatch(of: /^gitdir: (.+)/)?.1 else { return nil }
        let own = resolve(String(path), from: root)
        return text(own.appending(path: "commondir")).map { resolve($0, from: own) } ?? own
    }

    private static func resolve(_ path: String, from folder: URL) -> URL {
        let path = path.trimmingCharacters(in: .whitespacesAndNewlines)
        return (path.hasPrefix("/") ? URL(filePath: path) : folder.appending(path: path)).standardizedFileURL
    }

    /// `renn` for `git@github.com:owner/renn.git`.
    private static func remoteName(in git: URL) -> String? {
        var isOrigin = false
        for line in text(git.appending(path: "config"))?.split(whereSeparator: \.isNewline) ?? [] {
            let line = line.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("[") { isOrigin = line == "[remote \"origin\"]"; continue }
            guard isOrigin, let url = line.wholeMatch(of: /url\s*=\s*(.+?)\/?/)?.1 else { continue }
            let name = url.split { "/:".contains($0) }.last.map(String.init) ?? ""
            return name.hasSuffix(".git") ? String(name.dropLast(4)) : name
        }
        return nil
    }

    /// The site that package.json says the project is. One with a path is a page about it on someone else's site.
    private static func homepage(in root: URL) -> String? {
        guard let package = text(root.appending(path: "package.json")),
              let json = try? JSONSerialization.jsonObject(with: Data(package.utf8)) as? [String: Any],
              let homepage = json["homepage"] as? String, homepage.contains("://"),
              let address = MemoryAddress(homepage), address.route == nil, let host = address.host,
              host.wholeMatch(of: /(localhost|127\.0\.0\.1|\[::1\])(:\d+)?/) == nil
        else { return nil }
        return host
    }

    private static func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }

    /// Nil for anything but a regular file of a sensible size. Reading a pipe would hang.
    private static func text(_ url: URL) -> String? {
        guard let values = try? url.resolvingSymlinksInPath().resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
              values.isRegularFile == true, values.fileSize ?? 0 < 1 << 20 else { return nil }
        return try? String(contentsOf: url, encoding: .utf8)
    }
}
