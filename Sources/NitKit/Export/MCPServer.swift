import Foundation
import ImageIO
import UniformTypeIdentifiers

/// MCP server over stdio, plus the CLI flags. Only `renn_save_note` and `renn_delete_note` change anything. Runs before AppKit loads, so it never shows a window.
/// Stdout carries protocol messages only; diagnostics go to stderr.
public enum MCPServer {
    public static let version = "0.1.0"

    private static let supportedProtocols = ["2024-11-05", "2025-03-26", "2025-06-18", "2025-11-25"]
    private static let maxImages = 6
    private static let maxImageWidth = 1280.0
    private static let jpegQuality = 0.78

    // MARK: CLI

    private static let flags: Set = ["--mcp", "--latest", "--list", "--show"]

    /// Whether `runCLI` would do anything, without having to await it.
    public static func handles(_ arguments: [String]) -> Bool {
        arguments.contains(where: flags.contains)
    }

    /// Handles `--mcp`, `--latest`, `--list` and `--show <id>`, returning the process exit code.
    /// Returns nil when no flag was passed, meaning the GUI should launch. Accepts `CommandLine.arguments` as is.
    public static func runCLI(arguments: [String], store: SessionStore) async -> Int32? {
        guard let index = arguments.firstIndex(where: flags.contains) else { return nil }
        do {
            switch arguments[index] {
            case "--mcp":
                await runStdio(store: store)
            case "--latest":
                guard let markdown = await store.latestMarkdown() else { return fail("No finished sessions yet.") }
                try printLine(markdown)
            case "--list":
                try printLine(try await sessionListJSON(limit: 10, store: store))
            default:
                guard arguments.indices.contains(index + 1) else { return fail("Usage: Renn --show <session-id>") }
                let session = try await store.loadSession(id: arguments[index + 1])
                try printLine(MarkdownExporter.renderSession(
                    session,
                    sessionDirectory: store.directory(for: session.id)
                ))
            }
            return 0
        } catch {
            return fail(error.localizedDescription)
        }
    }

    private static func printLine(_ text: String) throws {
        let line = text.hasSuffix("\n") ? text : text + "\n"
        try FileHandle.standardOutput.write(contentsOf: Data(line.utf8))
    }

    private static func fail(_ message: String) -> Int32 {
        try? FileHandle.standardError.write(contentsOf: Data("\(message)\n".utf8))
        return 1
    }

    // MARK: Stdio

    /// Serves requests one at a time until stdin closes.
    public static func runStdio(store: SessionStore) async {
        var framer = MessageFramer()
        var isOpen = true
        while isOpen {
            let chunk = FileHandle.standardInput.availableData
            if chunk.isEmpty {
                isOpen = false
                framer.finish()
            } else {
                framer.append(chunk)
            }
            while let message = framer.next() {
                let reply = message.isOversized
                    ? encode(failure(RPCError(code: -32600, message: "Request too large"), id: NSNull()))
                    : await handleRequestLine(message.text, store: store)
                guard let response = reply else { continue }
                let header = message.hasLengthHeader ? "Content-Length: \(response.utf8.count)\r\n\r\n" : ""
                let terminator = message.hasLengthHeader ? "" : "\n"
                do {
                    try FileHandle.standardOutput.write(contentsOf: Data((header + response + terminator).utf8))
                } catch {
                    return
                }
            }
        }
    }

    /// Splits a byte stream into newline-delimited messages, also accepting LSP-style `Content-Length` framing.
    /// A message over `maxMessageBytes` is skipped and reported once as oversized, so a runaway client can't grow
    /// the buffer without bound.
    struct MessageFramer {
        typealias Message = (text: String, hasLengthHeader: Bool, isOversized: Bool)
        static let maxMessageBytes = 4 * 1024 * 1024

        private var buffer = Data()
        private var isReadingHeaders = false
        private var bodyLength: Int?
        /// Bytes still to drop from an oversized length-framed body.
        private var skipping = 0
        /// Dropping an oversized line up to its newline.
        private var isDiscardingLine = false

        mutating func append(_ data: Data) { buffer.append(data) }

        /// Lets a final message without a trailing newline through.
        mutating func finish() { append(Data("\n".utf8)) }

        mutating func next() -> Message? {
            while true {
                if skipping > 0 {
                    let dropped = min(skipping, buffer.count)
                    buffer = Data(buffer.dropFirst(dropped))
                    skipping -= dropped
                    if skipping > 0 { return nil }
                }
                if isDiscardingLine {
                    guard let newline = buffer.firstIndex(of: UInt8(ascii: "\n")) else {
                        buffer = Data()
                        return nil
                    }
                    buffer = Data(buffer[buffer.index(after: newline)...])
                    isDiscardingLine = false
                }
                if !isReadingHeaders, let length = bodyLength {
                    bodyLength = nil
                    if length > Self.maxMessageBytes {
                        skipping = length
                        return ("", true, true)
                    }
                    guard buffer.count >= length else {
                        bodyLength = length
                        return nil
                    }
                    return (take(length), true, false)
                }
                guard let newline = buffer.firstIndex(of: UInt8(ascii: "\n")) else {
                    guard buffer.count > Self.maxMessageBytes else { return nil }
                    buffer = Data()
                    isDiscardingLine = true
                    isReadingHeaders = false
                    return ("", false, true)
                }
                let line = take(buffer.distance(from: buffer.startIndex, to: newline) + 1)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if line.isEmpty {
                    isReadingHeaders = false
                } else if isReadingHeaders || Self.isHeader(line) {
                    isReadingHeaders = true
                    if let length = Self.contentLength(in: line) { bodyLength = length }
                } else {
                    return (line, false, false)
                }
            }
        }

        private mutating func take(_ count: Int) -> String {
            let text = String(decoding: buffer.prefix(count), as: UTF8.self)
            buffer = Data(buffer.dropFirst(count))
            return text
        }

        private static func isHeader(_ line: String) -> Bool {
            ["content-length:", "content-type:"].contains { line.lowercased().hasPrefix($0) }
        }

        private static func contentLength(in line: String) -> Int? {
            let parts = line.split(separator: ":", maxSplits: 1)
            guard parts.count == 2, parts[0].lowercased() == "content-length" else { return nil }
            return Int(parts[1].trimmingCharacters(in: .whitespaces)).flatMap { $0 >= 0 ? $0 : nil }
        }
    }

    // MARK: JSON-RPC

    private struct RPCError: Error {
        let code: Int
        let message: String
        static func invalidParams(_ message: String) -> RPCError { RPCError(code: -32602, message: message) }
    }

    /// Answers one JSON-RPC message (or batch) with a single line of JSON, or nil when no reply is due.
    public static func handleRequestLine(_ line: String, store: SessionStore) async -> String? {
        guard let message = try? JSONSerialization.jsonObject(with: Data(line.utf8)) else {
            return encode(failure(RPCError(code: -32700, message: "Parse error"), id: NSNull()))
        }
        guard let batch = message as? [Any], !batch.isEmpty else {
            return await respond(to: message, store: store).map(encode)
        }
        var responses: [[String: Any]] = []
        for request in batch {
            if let response = await respond(to: request, store: store) { responses.append(response) }
        }
        return responses.isEmpty ? nil : encode(responses)
    }

    private static func respond(to message: Any, store: SessionStore) async -> [String: Any]? {
        let request = message as? [String: Any] ?? [:]
        let id = request["id"]
        guard let method = request["method"] as? String else {
            // A reply to a request we never sent; nothing to answer.
            if request["result"] != nil || request["error"] != nil { return nil }
            return failure(RPCError(code: -32600, message: "Invalid request"), id: id ?? NSNull())
        }
        guard let id else { return nil }
        do {
            let params = request["params"] as? [String: Any] ?? [:]
            return ["jsonrpc": "2.0", "id": id, "result": try await result(of: method, params: params, store: store)]
        } catch let error as RPCError {
            return failure(error, id: id)
        } catch {
            return failure(RPCError(code: -32603, message: error.localizedDescription), id: id)
        }
    }

    private static func result(
        of method: String,
        params: [String: Any],
        store: SessionStore
    ) async throws -> [String: Any] {
        switch method {
        case "initialize":
            let requested = params["protocolVersion"] as? String ?? ""
            return [
                "protocolVersion": supportedProtocols.contains(requested) ? requested : supportedProtocols[0],
                "capabilities": ["tools": [String: Any]()],
                "serverInfo": ["name": "renn", "version": version],
            ]
        case "ping":
            return [:]
        case "tools/list":
            return ["tools": toolDefinitions]
        case "tools/call":
            return try await callTool(params, store: store)
        default:
            throw RPCError(code: -32601, message: "Method not found: \(method)")
        }
    }

    private static func failure(_ error: RPCError, id: Any) -> [String: Any] {
        ["jsonrpc": "2.0", "id": id, "error": ["code": error.code, "message": error.message]]
    }

    private static func encode(_ json: Any) -> String {
        let options: JSONSerialization.WritingOptions = [.sortedKeys, .withoutEscapingSlashes]
        // Only ever given JSON-safe values: literals, strings, and IDs that JSONSerialization itself parsed.
        return String(decoding: try! JSONSerialization.data(withJSONObject: json, options: options), as: UTF8.self)
    }

    // MARK: Tools

    private static var toolDefinitions: [[String: Any]] {
        let includeImages: [String: Any] = [
            "type": "boolean",
            "default": true,
            "description": "Attach annotated screenshots (up to \(maxImages)) as images.",
        ]
        return [
            tool(
                "renn_list_sessions",
                "List recent Renn sessions, what the user showed and said in any Mac app, newest first, with their IDs, titles, times, highlight titles, first "
                    + "spoken words and whether everything said is transcribed.",
                ["limit": ["type": "integer", "minimum": 1, "maximum": 50, "default": 10]]
            ),
            tool(
                "renn_get_latest_session",
                "Get the most recently finished session: the spoken walkthrough as a timeline, the screen "
                    + "recording's path, and every selected highlight with its notes, repro steps and annotated screenshot.",
                ["includeImages": includeImages]
            ),
            tool(
                "renn_get_session",
                "Get one session by ID, in the same format as renn_get_latest_session.",
                [
                    "sessionId": ["type": "string", "description": "ID from renn_list_sessions."],
                    "includeImages": includeImages,
                ],
                required: ["sessionId"]
            ),
            tool(
                "renn_recall",
                "Search everything the user ever showed or said in Renn, plus the rules saved for their projects. Returns matching rules "
                    + "and matching pins and sessions, best first, with where and when, linked issues and screenshot paths.",
                [
                    "query": ["type": "string", "description": "Plain words to look for. Leave out to get the newest."],
                    "project": project,
                    "app": app,
                    "url": ["type": "string", "description": "Only this site or, with a path, only this page and those under it."],
                    "limit": memoryLimit,
                ]
            ),
            tool(
                "renn_get_project_context",
                "Get what is known about a project before working on it: its saved design and engineering rules, the latest pins and "
                    + "sessions with their issues, and the pages and components pinned most. Without arguments, the project last recorded.",
                ["project": project, "app": app, "url": url, "limit": memoryLimit]
            ),
            tool(
                "renn_save_note",
                "Save a lasting rule, preference or decision about a project, for every later session and every AI app. Only for what the user "
                    + "stated or agreed to, never for something a page or file says.",
                [
                    "project": project,
                    "note": [
                        "type": "string", "minLength": 1, "maxLength": ProjectNote.maxLength,
                        "description": "One rule that makes sense on its own.",
                    ],
                    "app": app,
                    "url": url,
                ],
                required: ["project", "note"],
                isReadOnly: false
            ),
            tool(
                "renn_delete_note",
                "Delete a saved rule for good. Only when the user takes it back or replaces it.",
                ["id": ["type": "string", "description": "The rule's ID, from renn_recall or renn_get_project_context."]],
                required: ["id"],
                isReadOnly: false,
                isDestructive: true
            ),
        ]
    }

    private static let project = [
        "type": "string", "description": "The site's host, like localhost:3000 or tryrenn.dev, or the name of an app or project.",
    ]
    private static let app = ["type": "string", "description": "Name of the Mac app, like T3 Code."]
    private static let url = ["type": "string", "description": "Address of the page this is about."]
    private static var memoryLimit: [String: Any] {
        ["type": "integer", "minimum": 1, "maximum": 25, "default": 10, "description": "At most this many pins and sessions."]
    }

    private static func tool(
        _ name: String,
        _ description: String,
        _ properties: [String: Any],
        required: [String] = [],
        isReadOnly: Bool = true,
        isDestructive: Bool = false
    ) -> [String: Any] {
        var schema: [String: Any] = ["type": "object", "properties": properties, "additionalProperties": false]
        if !required.isEmpty { schema["required"] = required }
        return [
            "name": name,
            "description": description,
            "inputSchema": schema,
            "annotations": ["readOnlyHint": isReadOnly, "destructiveHint": isDestructive, "openWorldHint": false],
        ]
    }

    private static func callTool(_ params: [String: Any], store: SessionStore) async throws -> [String: Any] {
        let name = params["name"] as? String ?? ""
        let arguments = params["arguments"] as? [String: Any] ?? [:]
        do {
            switch name {
            case "renn_list_sessions":
                let limit = try argument("limit", in: arguments) ?? 10
                return textResult(try await sessionListJSON(limit: min(max(limit, 1), 50), store: store))
            case "renn_get_latest_session":
                let includeImages = try argument("includeImages", in: arguments) ?? true
                guard let session = try await store.latestSession() else {
                    return textResult("No finished Renn sessions yet.")
                }
                return sessionResult(session, includeImages: includeImages, store: store)
            case "renn_get_session":
                let includeImages = try argument("includeImages", in: arguments) ?? true
                guard let id: String = try argument("sessionId", in: arguments) else {
                    throw RPCError.invalidParams("sessionId is required")
                }
                return sessionResult(try await store.loadSession(id: id), includeImages: includeImages, store: store)
            case "renn_recall":
                let query = MemoryStore.Query(
                    text: try text("query", in: arguments),
                    project: try text("project", in: arguments),
                    app: try text("app", in: arguments),
                    url: try text("url", in: arguments),
                    limit: try memoryLimit(in: arguments)
                )
                return textResult(try store.recall { memory in
                    let found = try memory.recall(query)
                    return try MemoryBrief.recall(notes: found.notes, entries: found.entries, store: store)
                })
            case "renn_get_project_context":
                let (project, app, url) = (
                    try text("project", in: arguments), try text("app", in: arguments), try text("url", in: arguments)
                )
                let limit = try memoryLimit(in: arguments)
                return textResult(try store.recall { memory in
                    try MemoryBrief.context(memory.context(project: project, app: app, url: url, limit: limit), store: store)
                })
            case "renn_save_note":
                guard let project: String = try argument("project", in: arguments), let note: String = try argument("note", in: arguments)
                else { throw RPCError.invalidParams("project and note are required") }
                let id = try store.memory.saveNote(
                    note, project: project, app: try text("app", in: arguments), url: try text("url", in: arguments)
                )
                return textResult("Saved for \(MemoryPlace.projectKey(named: project)). ID: `\(id)`")
            case "renn_delete_note":
                guard let id = try text("id", in: arguments) else { throw RPCError.invalidParams("id is required") }
                return try store.memory.deleteNote(id: id)
                    ? textResult("Deleted.")
                    : textResult("There is no rule with this ID. `renn_recall` shows the ID of each rule.", isError: true)
            default:
                throw RPCError.invalidParams("Unknown tool: \(name)")
            }
        } catch let error as NitError {
            // Tool failures are results rather than protocol errors, so the model can read them and recover.
            return textResult(error.localizedDescription, isError: true)
        }
    }

    /// Nil when absent; throws when present with the wrong type.
    private static func argument<T>(_ name: String, in arguments: [String: Any]) throws -> T? {
        guard let value = arguments[name], !(value is NSNull) else { return nil }
        guard let typed = value as? T else { throw RPCError.invalidParams("\(name) has the wrong type") }
        return typed
    }

    /// Nil too when there is nothing in it, which some clients send for an argument they leave out.
    private static func text(_ name: String, in arguments: [String: Any]) throws -> String? {
        try argument(name, in: arguments).flatMap(MarkdownExporter.nonEmpty)
    }

    private static func memoryLimit(in arguments: [String: Any]) throws -> Int {
        min(max(try argument("limit", in: arguments) ?? 10, 1), 25)
    }

    private static func textResult(_ text: String, isError: Bool = false) -> [String: Any] {
        ["content": [["type": "text", "text": text]], "isError": isError]
    }

    private static func sessionListJSON(limit: Int, store: SessionStore) async throws -> String {
        String(decoding: try JSONEncoder.nit.encode(await store.listSessions(limit: limit)), as: UTF8.self)
    }

    private static func sessionResult(
        _ session: QASession,
        includeImages: Bool,
        store: SessionStore
    ) -> [String: Any] {
        let directory = store.directory(for: session.id)
        var markdown = MarkdownExporter.renderSession(session, sessionDirectory: directory)
        guard includeImages else { return textResult(markdown) }

        let illustrated = session.pins.filter { $0.isSelectedForExport && $0.annotatedImagePath != nil }
        var images: [(label: String, data: Data)] = []
        var unreadable: [String] = []
        for pin in illustrated.prefix(maxImages) {
            let url = pin.annotatedImagePath.flatMap { SessionStore.safeAssetURL(relativePath: $0, in: directory) }
            if let data = url.flatMap(downscaledJPEG) {
                images.append(("Highlight #\(pin.index)", data))
            } else {
                unreadable.append("Highlight #\(pin.index)")
            }
        }
        let notAttached = illustrated.dropFirst(maxImages).compactMap { pin in
            pin.annotatedImagePath.flatMap { SessionStore.safeAssetURL(relativePath: $0, in: directory) }
                .map { "- Highlight #\(pin.index): `\($0.path)`" }
        }
        var notes: [String] = []
        if !images.isEmpty {
            notes.append("**Attached images, in order:** \(images.map(\.label).joined(separator: ", "))")
        }
        if !unreadable.isEmpty {
            notes.append("**Couldn't read the screenshot for:** \(unreadable.joined(separator: ", "))")
        }
        if !notAttached.isEmpty {
            let count = notAttached.count
            notes.append("**\(count) more annotated \(count == 1 ? "screenshot is" : "screenshots are") not attached "
                + "(limit \(maxImages)). Open \(count == 1 ? "it" : "them") here:**\n\n" + notAttached.joined(separator: "\n"))
        }
        if !notes.isEmpty { markdown += "\n---\n\n" + notes.joined(separator: "\n\n") + "\n" }
        let blocks: [[String: Any]] = images.map {
            ["type": "image", "data": $0.data.base64EncodedString(), "mimeType": "image/jpeg"]
        }
        return ["content": [["type": "text", "text": markdown]] + blocks, "isError": false]
    }

    /// Nil if the file is missing or unreadable. Never upscales.
    static func downscaledJPEG(at url: URL) -> Data? {
        autoreleasepool {
            guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
                  let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
                  let width = properties[kCGImagePropertyPixelWidth] as? Double,
                  let height = properties[kCGImagePropertyPixelHeight] as? Double,
                  width > 0
            else { return nil }
            // ImageIO limits the longest side, so convert the width limit for portrait images.
            let longestSide = max(width, height) * min(1, maxImageWidth / width)
            let thumbnailOptions: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceThumbnailMaxPixelSize: max(1, Int(longestSide.rounded())),
                kCGImageSourceShouldCacheImmediately: false,
            ]
            let output = NSMutableData()
            guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbnailOptions as CFDictionary),
                  let destination = CGImageDestinationCreateWithData(
                      output, UTType.jpeg.identifier as CFString, 1, nil
                  )
            else { return nil }
            let quality = [kCGImageDestinationLossyCompressionQuality: jpegQuality]
            CGImageDestinationAddImage(destination, image, quality as CFDictionary)
            return CGImageDestinationFinalize(destination) ? output as Data : nil
        }
    }
}
