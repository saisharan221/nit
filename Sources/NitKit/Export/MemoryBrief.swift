import Foundation

/// What the memory tools answer: short Markdown, with paths instead of pictures.
enum MemoryBrief {
    private static let maxBodyLength = 280

    static func recall(notes: [ProjectNote], entries: [MemoryEntry], store: SessionStore) throws -> String {
        guard !notes.isEmpty || !entries.isEmpty else { return try nothing(store) }
        return sections([rules(notes, count: notes.count), pins("Pins and sessions", entries, store)])
    }

    static func context(_ context: MemoryStore.Context, store: SessionStore) throws -> String {
        guard !context.notes.isEmpty || !context.entries.isEmpty else { return try nothing(store) }
        return sections([
            rules(context.notes, count: context.noteCount),
            pins("Latest pins and sessions", context.entries, store),
            ranking("Pages pinned most", context.routes),
            ranking("Components pinned most", context.components),
        ])
    }

    /// Agents often know a project by another name than its host.
    private static func nothing(_ store: SessionStore) throws -> String {
        let projects = try store.memory.knownProjects().map(MarkdownExporter.singleLine)
        return projects.isEmpty
            ? "Renn has no memory yet. It grows with every session."
            : "Nothing found. Renn knows about: \(projects.joined(separator: ", "))."
    }

    private static func sections(_ sections: [String?]) -> String {
        sections.compactMap(\.self).joined(separator: "\n\n") + "\n"
    }

    private static func rules(_ notes: [ProjectNote], count: Int) -> String? {
        guard !notes.isEmpty else { return nil }
        let lines = notes.map { note in
            "- \(MarkdownExporter.singleLine(note.note)) (\(details([note.projectKey, note.url, day(note.updatedAt)]))) ID: `\(note.id)`"
        }
        let rest = count > notes.count ? ["- \(count - notes.count) older rules left out. Find them with `renn_recall`."] : []
        return "## Rules\n\n" + (lines + rest).joined(separator: "\n")
    }

    private static func pins(_ heading: String, _ entries: [MemoryEntry], _ store: SessionStore) -> String? {
        entries.isEmpty ? nil : "## \(heading)\n\n" + entries.map { line($0, store) }.joined(separator: "\n")
    }

    private static func line(_ entry: MemoryEntry, _ store: SessionStore) -> String {
        let place = entry.place
        let app = place.appName.caseInsensitiveCompare(place.projectKey) == .orderedSame ? nil : place.appName
        let facts = details([
            entry.createdAt.formatted(localDay.time(includingFractionalSeconds: false).dateTimeSeparator(.space)),
            place.projectKey, place.routePath, app, entry.componentName, entry.linkedIssues,
        ])
        let body = MarkdownExporter.singleLine(entry.body)
        // Checked again, since the database is a file like any other.
        let screenshot = entry.screenshotPath
            .flatMap { SessionStore.safeAssetURL(relativePath: $0, in: store.directory(for: entry.sessionID)) }
            .map { "Screenshot: `\($0.path)`. " } ?? ""
        return [
            "- **\(MarkdownExporter.singleLine(entry.title))** (\(facts))",
            body.isEmpty || body == entry.title ? nil : body.count > maxBodyLength ? body.prefix(maxBodyLength) + "…" : body,
            "\(screenshot)Session: `\(entry.sessionID)`",
        ].compactMap(\.self).joined(separator: "\n  ")
    }

    private static func ranking(_ heading: String, _ items: [(name: String, count: Int)]) -> String? {
        guard !items.isEmpty else { return nil }
        return "## \(heading)\n\n" + items.map { "- \(MarkdownExporter.singleLine($0.name)) (\($0.count))" }.joined(separator: "\n")
    }

    private static func details(_ parts: [String?]) -> String {
        parts.compactMap { $0.map(MarkdownExporter.singleLine).flatMap(MarkdownExporter.nonEmpty) }.joined(separator: " · ")
    }

    private static let localDay = Date.ISO8601FormatStyle(timeZone: .current).year().month().day()
    private static func day(_ date: Date) -> String { date.formatted(localDay) }
}
