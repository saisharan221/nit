import CoreGraphics
import Foundation
import LocalAuthentication
import ImageIO
import Security
import Testing
import UniformTypeIdentifiers
@testable import PinpointKit

// MARK: - Fixtures

/// On disk, since exported asset links must resolve inside their session folder.
private let directory = makeFixtureDirectory("s1")

private func makeFixtureDirectory(_ name: String) -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("pinpoint-fixture/\(name)", isDirectory: true)
    try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

private func makePin(
    index: Int = 1,
    title: String = "Save button does nothing",
    annotated: String? = "pins/pin-001-annotated.png",
    cropped: String? = nil,
    selected: Bool = true
) -> PinItem {
    PinItem(
        index: index,
        title: title,
        note: "Clicked Save twice.",
        appName: "Google Chrome",
        annotatedImagePath: annotated,
        croppedImagePath: cropped,
        isSelectedForExport: selected
    )
}

private func makePNG(width: Int, height: Int) throws -> Data {
    let context = try #require(CGContext(
        data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
        space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ))
    context.setFillColor(CGColor(red: 1, green: 0.3, blue: 0.3, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    let data = NSMutableData()
    let destination = try #require(CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil))
    let image = try #require(context.makeImage())
    CGImageDestinationAddImage(destination, image, nil)
    #expect(CGImageDestinationFinalize(destination))
    return data as Data
}

/// Decodes an MCP image block, checking that the bytes really are a JPEG.
private func decodeJPEG(_ block: [String: Any]) throws -> CGImage {
    let base64 = try #require(block["data"] as? String)
    let jpeg = try #require(Data(base64Encoded: base64))
    let source = try #require(CGImageSourceCreateWithData(jpeg as CFData, nil))
    #expect(CGImageSourceGetType(source) as String? == UTType.jpeg.identifier)
    return try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
}

private func withStore<T>(_ body: (SessionStore) async throws -> T) async throws -> T {
    let base = FileManager.default.temporaryDirectory.appendingPathComponent("pinpoint-export-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: base) }
    return try await body(SessionStore(baseURL: base))
}

/// Creates and finalizes a session with one pin per PNG.
private func seedSession(in store: SessionStore, pngs: [Data]) async throws -> QASession {
    let session = try await store.createSession()
    for number in 1...pngs.count {
        try await store.addPin(
            makePin(title: "Pin title \(number)", annotated: nil),
            annotatedPNG: pngs[number - 1], croppedPNG: nil, sessionID: session.id
        )
    }
    return try await store.finalizeSession(id: session.id) {
        MarkdownExporter.renderSession($0, sessionDirectory: $1)
    }
}

// MARK: - Markdown

@Suite struct MarkdownExporterTests {
    @Test func rendersFullPin() {
        var pin = makePin(cropped: "pins/pin-001-crop.png")
        pin.type = .uxPolish
        pin.expectedBehavior = "A toast confirms the save."
        pin.beforeKeyframePath = "keyframes/kf-004.jpg"
        pin.reproSteps = [
            ActionEvent(kind: .appSwitch, appName: "Chrome", summary: "Switched to Chrome"),
            ActionEvent(kind: .click, appName: "Chrome", summary: "Clicked\n“Save”"),
        ]
        let markdown = MarkdownExporter.renderPin(pin, sessionDirectory: directory)

        #expect(markdown.hasPrefix("## Highlight #1 [UX Polish] — Save button does nothing\n"))
        #expect(markdown.contains("**Note / Observed:** Clicked Save twice."))
        #expect(markdown.contains("**Expected:** A toast confirms the save."))
        #expect(markdown.contains("- App: Google Chrome"))
        #expect(markdown.contains("![Annotated](\(directory.path)/pins/pin-001-annotated.png)"))
        #expect(markdown.contains("![Cropped](\(directory.path)/pins/pin-001-crop.png)"))
        #expect(markdown.contains("![Before](\(directory.path)/keyframes/kf-004.jpg)"))
        #expect(markdown.contains(/1\. `\d\d:\d\d:\d\d` • Switched to Chrome\n2\. `\d\d:\d\d:\d\d` • Clicked “Save”/))
    }

    @Test func omitsEmptySections() {
        let markdown = MarkdownExporter.renderPin(makePin(annotated: nil), sessionDirectory: directory)
        for absent in ["Expected", "Screenshots", "Repro Trail", "Console Errors", "Failed Requests", "Window", "URL"] {
            #expect(!markdown.contains(absent), "\(absent) should be omitted")
        }
    }

    @Test func rendersTelemetryWhenPresent() {
        var pin = makePin()
        pin.consoleErrors = ["TypeError: x is undefined"]
        pin.failedRequests = [
            FailedRequestSummary(
                method: "POST", url: "https://a.com/save?token=hunter2&id=1", statusCode: 500, timestamp: Date()
            ),
        ]
        let markdown = MarkdownExporter.renderPin(pin, sessionDirectory: directory)
        #expect(markdown.contains("**Console Errors:**\n\n````text\nTypeError: x is undefined\n````"))
        #expect(markdown.contains("`POST https://a.com/save?id=1` → 500"))
    }

    @Test func scrubsSecretsFromNotesAndURLs() {
        let pin = PinItem(
            note: "Pasted lin_api_AbC123dEf456 here", appName: "Chrome",
            url: "https://a.com/invite/[REDACTED]?tab=1"
        )
        let markdown = MarkdownExporter.renderPin(pin, sessionDirectory: directory)
        #expect(!markdown.contains("lin_api_"))
        #expect(markdown.contains("- URL: https://a.com/invite/[REDACTED]?tab=1"))
    }

    @Test func overridesReplaceOnlyMatchingAssets() {
        let pin = makePin(cropped: "pins/pin-001-crop.png")
        let markdown = MarkdownExporter.renderPin(
            pin, sessionDirectory: directory,
            assetURLOverrides: ["pins/pin-001-annotated.png": "https://uploads.linear.app/a"]
        )
        #expect(markdown.contains("![Annotated](https://uploads.linear.app/a)"))
        #expect(markdown.contains("![Cropped](\(directory.path)/pins/pin-001-crop.png)"))
    }

    @Test func wrapsPathsThatWouldBreakLinks() {
        let spaced = makeFixtureDirectory("my files")
        #expect(MarkdownExporter.renderPin(makePin(), sessionDirectory: spaced)
            .contains("![Annotated](<\(spaced.path)/pins/pin-001-annotated.png>)"))
    }

    @Test func sessionHeaderAndSelection() {
        let start = Date(timeIntervalSince1970: 1_780_000_000)
        let session = QASession(
            id: "20260528-abc", startedAt: start, endedAt: start.addingTimeInterval(252),
            pins: [makePin(title: "Kept"), makePin(index: 2, title: "Skipped", selected: false)]
        )
        let selected = MarkdownExporter.renderSession(session, sessionDirectory: directory)
        #expect(selected.hasPrefix("# Pinpoint QA Session `20260528-abc`\n"))
        #expect(selected.contains("- **Duration:** 4m 12s"))
        #expect(selected.contains("- **Highlights:** 1 selected of 2"))
        #expect(selected.contains("- **Session JSON:** `\(directory.path)/session.json`"))
        #expect(selected.contains("Kept"))
        #expect(!selected.contains("Skipped"))

        let all = MarkdownExporter.renderSession(session, sessionDirectory: directory, selectedOnly: false)
        #expect(all.contains("- **Highlights:** 2\n"))
        #expect(all.contains(/### Highlight #2 \[[\d:]+\] \[Bug\] — Skipped/))
    }
}

// MARK: - MCP

@Suite struct MCPServerTests {
    private func call(_ store: SessionStore, _ method: String, _ params: [String: Any] = [:]) async throws -> [String: Any] {
        let request: [String: Any] = ["jsonrpc": "2.0", "id": 7, "method": method, "params": params]
        let line = String(decoding: try JSONSerialization.data(withJSONObject: request), as: UTF8.self)
        let reply = await MCPServer.handleRequestLine(line, store: store)
        let response = try #require(reply)
        #expect(!response.contains("\n"))
        let object = try JSONSerialization.jsonObject(with: Data(response.utf8))
        let json = try #require(object as? [String: Any])
        #expect(json["jsonrpc"] as? String == "2.0")
        #expect(json["id"] as? Int == 7)
        return json
    }

    private func callTool(
        _ store: SessionStore, _ name: String, _ arguments: [String: Any] = [:]
    ) async throws -> (content: [[String: Any]], isError: Bool) {
        let json = try await call(store, "tools/call", ["name": name, "arguments": arguments])
        let result = try #require(json["result"] as? [String: Any])
        let content = try #require(result["content"] as? [[String: Any]])
        return (content, try #require(result["isError"] as? Bool))
    }

    @Test(arguments: [("2025-06-18", "2025-06-18"), ("2024-11-05", "2024-11-05"), ("1999-01-01", "2024-11-05")])
    func initializeNegotiatesVersion(requested: String, expected: String) async throws {
        try await withStore { store in
            let json = try await call(store, "initialize", ["protocolVersion": requested])
            let result = try #require(json["result"] as? [String: Any])
            #expect(result["protocolVersion"] as? String == expected)
            #expect((result["serverInfo"] as? [String: String]) == ["name": "pinpoint", "version": "0.1.0"])
            #expect((result["capabilities"] as? [String: Any])?["tools"] != nil)
        }
    }

    @Test func listsThreeToolsWithSchemas() async throws {
        try await withStore { store in
            let json = try await call(store, "tools/list")
            let tools = try #require((json["result"] as? [String: Any])?["tools"] as? [[String: Any]])
            #expect(tools.map { $0["name"] as? String } == [
                "pinpoint_list_sessions", "pinpoint_get_latest_session", "pinpoint_get_session",
            ])
            let schema = try #require(tools[2]["inputSchema"] as? [String: Any])
            #expect(schema["type"] as? String == "object")
            #expect(schema["required"] as? [String] == ["sessionId"])
        }
    }

    @Test func protocolEdgeCases() async throws {
        try await withStore { store in
            let initialized = #"{"jsonrpc":"2.0","method":"notifications/initialized"}"#
            #expect(await MCPServer.handleRequestLine(initialized, store: store) == nil)
            #expect(await MCPServer.handleRequestLine(#"{"jsonrpc":"2.0","id":"a","method":"ping"}"#, store: store)
                == #"{"id":"a","jsonrpc":"2.0","result":{}}"#)
            #expect(await MCPServer.handleRequestLine("{nope", store: store)?.contains("-32700") == true)
            #expect(await MCPServer.handleRequestLine("[]", store: store)?.contains("-32600") == true)

            let batch = #"[{"jsonrpc":"2.0","id":1,"method":"ping"},\#(initialized)]"#
            #expect(await MCPServer.handleRequestLine(batch, store: store)
                == #"[{"id":1,"jsonrpc":"2.0","result":{}}]"#)

            for (method, params, code) in [
                ("nope", [:], -32601),
                ("tools/call", ["name": "nope"], -32602),
                ("tools/call", ["name": "pinpoint_get_session"], -32602),
                ("tools/call", ["name": "pinpoint_list_sessions", "arguments": ["limit": "x"]], -32602),
            ] as [(String, [String: Any], Int)] {
                let error = try await call(store, method, params)["error"] as? [String: Any]
                #expect(error?["code"] as? Int == code)
            }
        }
    }

    @Test func listsSessions() async throws {
        try await withStore { store in
            let session = try await seedSession(in: store, pngs: [try makePNG(width: 4, height: 4)])
            let (content, _) = try await callTool(store, "pinpoint_list_sessions")
            let text = try #require(content[0]["text"] as? String)
            let summaries = try JSONDecoder.pinpoint.decode([SessionSummary].self, from: Data(text.utf8))
            #expect(summaries.map(\.id) == [session.id])
            #expect(summaries[0].pinTitles == ["Pin title 1"])
        }
    }

    @Test func latestSessionReturnsMarkdownAndDownscaledJPEG() async throws {
        try await withStore { store in
            let session = try await seedSession(in: store, pngs: [try makePNG(width: 2560, height: 1600)])
            let (content, isError) = try await callTool(store, "pinpoint_get_latest_session")
            #expect(!isError)
            #expect(content.count == 2)
            let markdown = try #require(content[0]["text"] as? String)
            let path = store.directory(for: session.id).appendingPathComponent("pins/pin-001-annotated.png").path
            #expect(markdown.contains("![Annotated](\(path))"))
            #expect(markdown.contains("**Attached images, in order:** Highlight #1\n"))

            #expect(content[1]["type"] as? String == "image")
            #expect(content[1]["mimeType"] as? String == "image/jpeg")
            let image = try decodeJPEG(content[1])
            #expect((image.width, image.height) == (1280, 800))

            let textOnly = try await callTool(store, "pinpoint_get_latest_session", ["includeImages": false])
            #expect(textOnly.content.count == 1)
        }
    }

    @Test func capsImagesAndNeverUpscales() async throws {
        try await withStore { store in
            let png = try makePNG(width: 20, height: 60)
            let session = try await seedSession(in: store, pngs: Array(repeating: png, count: 8))
            let (content, _) = try await callTool(store, "pinpoint_get_session", ["sessionId": session.id])
            #expect(content.count == 7)
            let text = try #require(content[0]["text"] as? String)
            #expect(text.contains("**Attached images, in order:** Highlight #1, Highlight #2, Highlight #3, Highlight #4, Highlight #5, Highlight #6\n"))
            #expect(text.contains("**2 more annotated screenshots are not attached (limit 6)."))
            let seventh = store.directory(for: session.id).appendingPathComponent("pins/pin-007-annotated.png").path
            #expect(text.contains("- Highlight #7: `\(seventh)`"))
            let image = try decodeJPEG(content[1])
            #expect((image.width, image.height) == (20, 60))
        }
    }

    @Test(arguments: ["../../etc", "..", "/etc/passwd", "a/b", "", "20260101-000000-abcdef"])
    func rejectsUnsafeOrUnknownSessionIDs(id: String) async throws {
        try await withStore { store in
            let (content, isError) = try await callTool(store, "pinpoint_get_session", ["sessionId": id])
            #expect(isError)
            #expect((content[0]["text"] as? String)?.contains("No session found") == true)
        }
    }

    @Test func emptyStoreIsNotAnError() async throws {
        try await withStore { store in
            let (content, isError) = try await callTool(store, "pinpoint_get_latest_session")
            #expect(!isError)
            #expect(content[0]["text"] as? String == "No finished Pinpoint sessions yet.")
        }
    }

    @Test func framerHandlesBothFramings() {
        func messages(_ chunks: [String]) -> [String] {
            var framer = MCPServer.MessageFramer()
            var result: [String] = []
            for chunk in chunks {
                framer.append(Data(chunk.utf8))
                while let message = framer.next() { result.append((message.hasLengthHeader ? "L" : "N") + message.text) }
            }
            framer.finish()
            while let message = framer.next() { result.append("E" + message.text) }
            return result
        }
        #expect(messages(["{\"a\"", ":1}\n\r\n{}\r\n", "{\"tail\":1}"]) == ["N{\"a\":1}", "N{}", "E{\"tail\":1}"])
        #expect(messages(["Content-Length: 4\r\nContent-Type: x\r\n\r\n{\"é", "", "Content-Length: 2\r\n\r\n{}{}\n"])
            == ["L{\"é", "L{}", "N{}"])
        #expect(messages(["Content-Type: x\r\nContent-Length: 2\r", "\n\r", "\n{", "}"]) == ["L{}"])
    }

    @Test func cliFallsThroughToGUIWithoutFlags() async throws {
        try await withStore { store in
            #expect(await MCPServer.runCLI(arguments: ["/path/Pinpoint", "-NSFoo", "YES"], store: store) == nil)
            #expect(await MCPServer.runCLI(arguments: ["Pinpoint", "--latest"], store: store) == 1)
            #expect(await MCPServer.runCLI(arguments: ["Pinpoint", "--show"], store: store) == 1)
            #expect(await MCPServer.runCLI(arguments: ["Pinpoint", "--show", "../x"], store: store) == 1)
        }
    }
}

// MARK: - API key

@Suite struct KeychainHelperTests {
    private func resolve(_ keychain: KeychainRead, environment: String?) -> LinearKeyResolution {
        KeychainHelper.resolve(keychain: { keychain }, environment: environment.map { ["LINEAR_API_KEY": $0] } ?? [:])
    }

    @Test func resolvesInOrder() {
        #expect(resolve(.found("k"), environment: "e") == .found(key: "k", source: .keychain))
        #expect(resolve(.missing, environment: "e\n") == .found(key: "e", source: .environment))
        #expect(resolve(.missing, environment: "") == .missing)
        #expect(resolve(.missing, environment: nil) == .missing)
    }

    /// A denied Keychain read is reported, never silently replaced by the environment's key.
    @Test func deniedKeychainIsSurfacedInsteadOfFallingThrough() {
        let resolution = resolve(.denied, environment: "lin_api_other_account")
        #expect(resolution == .denied)
        #expect(resolution.key == nil)
        #expect(resolution.source == .keychainDenied)
        #expect(KeychainHelper.deniedStatuses == [errSecAuthFailed, errSecUserCanceled, errSecInteractionNotAllowed])
    }

    @Test func statusShowsOnlyTheEndOfALongKey() {
        #expect(APIKeyStatus.mask("lin_api_abcdefghijklmnop1a2b") == "lin_api_••••••••1a2b")
        #expect(APIKeyStatus.mask("short") == "••••••••")
    }

    @Test func statusNeverAsksForTheKeyItself() {
        let query = KeychainHelper.statusQuery(account: "a", service: "s")
        #expect(query[kSecReturnAttributes as String] as? Bool == true)
        #expect(query[kSecReturnData as String] == nil)
        #expect((query[kSecUseAuthenticationContext as String] as? LAContext)?.interactionNotAllowed == true)
    }

    @Test func linearStatusFallsBackToTheEnvironmentOnlyWithoutASavedKey() throws {
        let service = "com.videntic.pinpoint.tests.\(UUID().uuidString)"
        defer { try? KeychainHelper.deleteLinearAPIKey(service: service) }
        let environment = ["LINEAR_API_KEY": "lin_api_abcdefghijklmnop1a2b"]
        #expect(KeychainHelper.linearAPIKeyStatus(service: service, environment: [:]) == APIKeyStatus(source: .none))
        #expect(KeychainHelper.linearAPIKeyStatus(service: service, environment: environment)
            == APIKeyStatus(source: .environment, maskedKey: "lin_api_••••••••1a2b"))
        try KeychainHelper.saveLinearAPIKey("lin_api_saved", service: service)
        #expect(KeychainHelper.linearAPIKeyStatus(service: service, environment: environment) == APIKeyStatus(source: .keychain))
    }

    /// `security` stands in for an older build: macOS lets only the app that saved an item read it without a prompt.
    @Test(arguments: ["new", ""])
    func aKeySavedByAnotherAppIsSeenReplacedAndCleared(newKey: String) throws {
        let service = "com.videntic.pinpoint.tests.\(UUID().uuidString)"
        defer { try? KeychainHelper.deleteKey(account: "a", service: service) }
        let other = try Process.run(
            URL(filePath: "/usr/bin/security"), arguments: ["add-generic-password", "-s", service, "-a", "a", "-w", "old"]
        )
        other.waitUntilExit()
        try #require(other.terminationStatus == 0)
        #expect(KeychainHelper.status(account: "a", service: service) == APIKeyStatus(source: .keychain))

        try KeychainHelper.saveKey(newKey, account: "a", service: service)
        if newKey.isEmpty {
            #expect(KeychainHelper.status(account: "a", service: service) == APIKeyStatus(source: .none))
        } else {
            #expect(KeychainHelper.readKey(account: "a", service: service) == .found(newKey))
        }
        // Replacing a key of its own works too.
        try KeychainHelper.saveKey("newer", account: "a", service: service)
        #expect(KeychainHelper.readKey(account: "a", service: service) == .found("newer"))
    }
}

// MARK: - Linear

/// Scripted Linear backend. Each `session` gets its own handler and call log, so tests can run in parallel.
private final class LinearStub: URLProtocol, @unchecked Sendable {
    struct Call: Sendable {
        let method: String
        let url: String
        let headers: [String: String]
        let body: Data

        var variables: [String: Any] {
            let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any]
            return json?["variables"] as? [String: Any] ?? [:]
        }
        var input: [String: Any] { variables["input"] as? [String: Any] ?? [:] }
        func isOperation(_ name: String) -> Bool { String(decoding: body, as: UTF8.self).contains("\(name)(") }
    }
    typealias Handler = @Sendable (Call, _ priorCalls: [Call]) -> (Int, String)

    private static let lock = NSLock()
    nonisolated(unsafe) private static var handlers: [String: Handler] = [:]
    nonisolated(unsafe) private static var recorded: [String: [Call]] = [:]

    static func session(_ handler: @escaping Handler) -> (session: URLSession, calls: @Sendable () -> [Call]) {
        let id = UUID().uuidString
        lock.withLock { handlers[id] = handler }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [LinearStub.self]
        configuration.httpAdditionalHeaders = ["X-Stub": id]
        return (URLSession(configuration: configuration), { lock.withLock { recorded[id] ?? [] } })
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        let headers = request.allHTTPHeaderFields ?? [:]
        let id = headers["X-Stub"] ?? ""
        let call = Call(
            method: request.httpMethod ?? "", url: request.url!.absoluteString, headers: headers,
            body: request.httpBody ?? request.httpBodyStream.map(Self.read) ?? Data()
        )
        let (status, body) = Self.lock.withLock {
            let prior = Self.recorded[id] ?? []
            Self.recorded[id] = prior + [call]
            return Self.handlers[id]!(call, prior)
        }
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    private static func read(_ stream: InputStream) -> Data {
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while case let count = stream.read(&buffer, maxLength: buffer.count), count > 0 { data.append(buffer, count: count) }
        return data
    }

    static let happyPath: Handler = { call, prior in
        if call.method == "PUT" { return (200, "") }
        if call.isOperation("teams") {
            return (200, #"{"data":{"teams":{"nodes":[{"id":"team-1","key":"VID","name":"Videntic"}]}}}"#)
        }
        if call.isOperation("issues") { return (200, #"{"data":{"issues":{"nodes":[]}}}"#) }
        if call.isOperation("fileUpload") {
            let name = call.variables["filename"] as? String ?? ""
            return (200, """
                {"data":{"fileUpload":{"success":true,"uploadFile":{
                "uploadUrl":"https://storage.example.com/\(name)?sig=1",
                "assetUrl":"https://uploads.linear.app/\(name)",
                "headers":[{"key":"x-goog-content-length-range","value":"1,99"},{"key":"Content-Disposition","value":"inline"}]
                }}}}
                """)
        }
        if call.isOperation("commentCreate") {
            return (200, #"{"data":{"commentCreate":{"success":true,"comment":{"id":"c"}}}}"#)
        }
        let number = prior.operations("issueCreate").count + 1
        return (200, """
            {"data":{"issueCreate":{"success":true,"issue":{"id":"i\(number)","identifier":"VID-\(number)",
            "url":"https://linear.app/x/issue/VID-\(number)","title":"T\(number)"}}}}
            """)
    }
}

extension LinearStub {
    static func workspace(teams: [String]) -> Handler {
        let nodes = teams.map { #"{"id":"team-\#($0)","key":"\#($0)","name":"\#($0)"}"# }.joined(separator: ",")
        return { call, prior in
            call.isOperation("teams")
                ? (200, #"{"data":{"teams":{"nodes":[\#(nodes)]}}}"#)
                : LinearStub.happyPath(call, prior)
        }
    }
}

extension LinearStub {
    /// The second `issueCreate` fails; everything else succeeds.
    static let failingSecondIssue: Handler = { call, prior in
        call.isOperation("issueCreate") && !prior.operations("issueCreate").isEmpty
            ? (400, #"{"data":{"issueCreate":null},"errors":[{"message":"Rate limited"}]}"#)
            : LinearStub.happyPath(call, prior)
    }
}

extension LinearStub {
    /// Like `happyPath`, but the issue lookup finds any issue this session already filed with that marker.
    static let findingFiledIssues: Handler = finding(comments: "")

    /// - Parameter comments: What the lookup says about context comments, as JSON.
    static func finding(comments: String) -> Handler {{ call, prior in
        guard call.isOperation("issues") else { return LinearStub.happyPath(call, prior) }
        let marker = call.variables["marker"] as? String ?? "?"
        let filed = prior.operations("issueCreate").firstIndex { ($0.input["description"] as? String)?.contains(marker) == true }
        guard let filed else { return (200, #"{"data":{"issues":{"nodes":[]}}}"#) }
        let number = filed + 1
        return (200, """
            {"data":{"issues":{"nodes":[{"id":"i\(number)","identifier":"VID-\(number)",
            "url":"https://linear.app/x/issue/VID-\(number)","title":"T\(number)"\(comments)}]}}}
            """)
    }}
}

extension LinearStub {
    /// A team with more statuses than fit on a page, so only a lookup by name finds one, in a workspace whose label
    /// lookup answers with `labels`.
    static func workspace(labels: (Int, String)) -> Handler {
        { call, prior in
            if call.isOperation("issueLabels") { return labels }
            guard call.isOperation("teams") else { return LinearStub.happyPath(call, prior) }
            let query = String(decoding: call.body, as: UTF8.self)
            let isFiltered = query.contains("states(filter: { name: { eqIgnoreCase: $stateName } })")
            let wanted = (call.variables["stateName"] as? String)?.lowercased()
            let states = (1...60).map { "Step \($0)" } + ["Todo", "Triage"]
            let nodes = states.filter { !isFiltered || $0.lowercased() == wanted }.prefix(50)
                .map { #"{"id":"state-\#($0.lowercased())","name":"\#($0)"}"# }.joined(separator: ",")
            return (200, """
                {"data":{"teams":{"nodes":[{"id":"team-1","key":"VID","name":"Videntic","states":{"nodes":[\(nodes)]}}]}}}
                """)
        }
    }

    /// What the label lookup answers with: labels the team can use, then those of the workspace.
    static func labels(team: String = "", workspace: String = "") -> String {
        #"{"data":{"team":{"labels":{"nodes":[\#(team)]}},"issueLabels":{"nodes":[\#(workspace)]}}}"#
    }
}

/// Saves every step except a created issue, as when the disk fails right after Linear filed it.
private func failingToSaveCreatedIssues(
    _ save: @escaping @Sendable (LinearShipEvent) async throws -> Void
) -> @Sendable (LinearShipEvent) async throws -> Void {
    { event in
        if case .created = event { throw PinpointError.storageFailed("disk full") }
        try await save(event)
    }
}

private func identifiers(_ session: QASession) -> [String?] {
    session.pins.map(\.linearIssueIdentifier)
}

/// What `SessionController` does with ship progress: save each step immediately.
private func persisting(to store: SessionStore, sessionID: String) -> @Sendable (LinearShipEvent) async throws -> Void {
    { event in _ = try await store.updateSession(sessionID) { $0.record(event) } }
}

private func uploadedPaths(_ session: QASession) -> [String] {
    session.pins.flatMap(\.uploadedAssetURLs.keys).sorted()
}

private func uploadedFilenames(_ calls: [LinearStub.Call]) -> [String] {
    calls.operations("fileUpload").compactMap { $0.variables["filename"] as? String }.sorted()
}

// Named helpers rather than inline closures: with several closures next to `#expect` in one test body, Swift 6.3.3 was
// seen running the wrong one, so a filter silently returned another filter's result.
extension [LinearStub.Call] {
    fileprivate func operations(_ name: String) -> [LinearStub.Call] { filter { $0.isOperation(name) } }
    fileprivate func using(_ method: String) -> [LinearStub.Call] { filter { $0.method == method } }
}

@Suite struct LinearClientTests {
    /// Two selected pins (the first with a crop) around one deselected pin, with real files on disk.
    private func withSession<T>(_ body: (QASession, URL) async throws -> T) async throws -> T {
        try await withStore { store in
            let session = try await store.createSession()
            let png = try makePNG(width: 4, height: 4)
            for (title, crop, selected) in [("First", png, true), ("Hidden", nil, false), ("Third", nil, true)] as [(String, Data?, Bool)] {
                try await store.addPin(
                    makePin(title: title, annotated: nil, selected: selected),
                    annotatedPNG: png, croppedPNG: crop, sessionID: session.id
                )
            }
            return try await body(try await store.loadSession(id: session.id), store.directory(for: session.id))
        }
    }

    @Test func shipsOneIssuePerSelectedPin() async throws {
        try await withSession { session, directory in
            let (urlSession, calls) = LinearStub.session(LinearStub.happyPath)
            let results = try await LinearClient(urlSession: urlSession).shipSession(
                session, directory: directory, apiKey: " Bearer lin_api_abc\n", teamKey: "vid", grouped: false
            )
            #expect(results.map(\.identifier) == ["VID-1", "VID-2"])

            let graphQL = calls().using("POST")
            // A team lookup, three uploads, two issues, and a comment for the only pin with a crop.
            #expect(graphQL.count == 7)
            for call in graphQL {
                #expect(call.url == "https://api.linear.app/graphql")
                #expect(call.headers["Authorization"] == "lin_api_abc")
            }
            #expect(graphQL[0].variables["key"] as? String == "VID")

            let png = try makePNG(width: 4, height: 4)
            var uploadedNames: Set<String> = []
            for upload in graphQL.operations("fileUpload") {
                uploadedNames.insert(upload.variables["filename"] as? String ?? "")
                #expect(upload.variables["size"] as? Int == png.count)
                #expect(upload.variables["contentType"] as? String == "image/png")
            }
            #expect(uploadedNames == ["pin-001-annotated.png", "pin-001-crop.png", "pin-003-annotated.png"])

            let puts = calls().using("PUT")
            #expect(puts.count == 3)
            for put in puts {
                #expect(put.url.hasPrefix("https://storage.example.com/pin-"))
                #expect(put.headers["Content-Type"] == "image/png")
                #expect(put.headers["x-goog-content-length-range"] == "1,99")
                #expect(put.headers["Content-Disposition"] == "inline")
                #expect(put.headers["Authorization"] == nil)
                #expect(put.body == png)
            }

            let issues = graphQL.operations("issueCreate").map(\.input)
            try #require(issues.count == 2)
            #expect(issues[0]["title"] as? String == "First")
            #expect(issues[1]["title"] as? String == "Third")
            #expect(issues[0]["teamId"] as? String == "team-1")
            let description = try #require(issues[0]["description"] as? String)
            #expect(description.contains("![Annotated](https://uploads.linear.app/pin-001-annotated.png)"))
            #expect(!description.contains("pin-001-crop.png"))
            #expect(!description.contains(directory.path))
        }
    }

    @Test func shipsOneGroupedIssue() async throws {
        try await withSession { session, directory in
            let (urlSession, calls) = LinearStub.session(LinearStub.happyPath)
            let results = try await LinearClient(urlSession: urlSession).shipSession(
                session, directory: directory, apiKey: "lin_api_abc", teamKey: "VID", grouped: true
            )
            #expect(results.map(\.identifier) == ["VID-1"])
            let issues = calls().operations("issueCreate").map(\.input)
            #expect(issues.count == 1)
            #expect(issues[0]["title"] as? String == "QA session: First (+1 more)")
            let description = try #require(issues[0]["description"] as? String)
            #expect(description.contains("uploads.linear.app/pin-001-annotated.png"))
            #expect(description.contains("uploads.linear.app/pin-003-annotated.png"))
            #expect(!description.contains("Hidden"))
            #expect(!description.contains(directory.path))
        }
    }

    /// A generated title covers the whole walkthrough, so it only names an issue that has all of it.
    @Test(arguments: [true, false])
    func aGroupedIssueIsNamedAfterTheSession(hasEverything: Bool) async throws {
        try await withSession { session, directory in
            var session = session
            session.title = "Vidcode inbox cleanup & replies"
            session.isAutoGeneratedTitle = true
            if hasEverything { session.pins.removeAll { !$0.isSelectedForExport } }
            let (urlSession, calls) = LinearStub.session(LinearStub.happyPath)
            _ = try await LinearClient(urlSession: urlSession).shipSession(
                session, directory: directory, apiKey: "lin_api_abc", teamKey: "VID", grouped: true
            )
            let title = calls().operations("issueCreate").first?.input["title"] as? String
            #expect(title == (hasEverything ? session.title : "QA session: First (+1 more)"))
        }
    }

    @Test(arguments: [false, true])
    func newIssuesStartWithTheDefaultStatusAndLabel(grouped: Bool) async throws {
        // The last one is inherited from a parent team.
        let labels = LinearStub.labels(team: """
            {"id":"old","name":"pinpoint","isGroup":false,"retiredBy":{"id":"u"}},\
            {"id":"group","name":"pinpoint","isGroup":true,"retiredBy":null},\
            {"id":"label-1","name":"Pinpoint","isGroup":false,"retiredBy":null}
            """)
        try await withSession { session, directory in
            let (urlSession, calls) = LinearStub.session(LinearStub.workspace(labels: (200, labels)))
            _ = try await LinearClient(urlSession: urlSession).shipSession(
                session, directory: directory, apiKey: "k", teamKey: "VID", grouped: grouped,
                defaultStateName: " triage ", defaultLabelName: " pinpoint "
            )
            let issues = calls().operations("issueCreate").map(\.input)
            #expect(issues.count == (grouped ? 1 : 2))
            for issue in issues {
                #expect(issue["stateId"] as? String == "state-triage")
                #expect(issue["labelIds"] as? [String] == ["label-1"])
            }
            // The statuses come with the team, and the label is looked up once.
            #expect(calls().operations("teams").count == 1)
            let lookups = calls().operations("issueLabels")
            #expect(lookups.count == 1)
            #expect(lookups.first?.variables["labelName"] as? String == "pinpoint")
            #expect(lookups.first?.variables["teamId"] as? String == "team-1")
        }
    }

    @Test func aWalkthroughStartsWithTheDefaultStatusAndLabel() async throws {
        let labels = LinearStub.labels(workspace: #"{"id":"label-1","name":"pinpoint","isGroup":false}"#)
        try await withWalkthrough([]) { _, session, directory in
            let (urlSession, calls) = LinearStub.session(LinearStub.workspace(labels: (200, labels)))
            _ = try await LinearClient(urlSession: urlSession).shipSession(
                session, directory: directory, apiKey: "k", teamKey: "", grouped: false,
                defaultStateName: "TODO", defaultLabelName: "pinpoint"
            )
            let issue = try #require(calls().operations("issueCreate").first?.input)
            #expect(issue["stateId"] as? String == "state-todo")
            #expect(issue["labelIds"] as? [String] == ["label-1"])
        }
    }

    @Test(arguments: [
        (200, LinearStub.labels()),
        (400, #"{"errors":[{"message":"Label lookup failed"}]}"#),
    ])
    func anUnknownStatusOrLabelNeverStopsAShip(status: Int, body: String) async throws {
        try await withSession { session, directory in
            let (urlSession, calls) = LinearStub.session(LinearStub.workspace(labels: (status, body)))
            let results = try await LinearClient(urlSession: urlSession).shipSession(
                session, directory: directory, apiKey: "k", teamKey: "VID", grouped: false,
                defaultStateName: "Nope", defaultLabelName: "nope"
            )
            #expect(results.map(\.identifier) == ["VID-1", "VID-2"])
            for issue in calls().operations("issueCreate").map(\.input) {
                #expect(issue["stateId"] == nil && issue["labelIds"] == nil)
            }
        }
    }

    @Test(arguments: [false, true])
    func onlyAGroupedIssueShortensLaterTrails(grouped: Bool) async throws {
        try await withSession { session, directory in
            var session = session
            let start = session.startedAt
            let save = ActionEvent(timestamp: start + 5, kind: .click, appName: "Chrome", summary: "Clicked Save")
            let menu = ActionEvent(timestamp: start + 15, kind: .click, appName: "Chrome", summary: "Clicked Menu")
            session.pins = [
                PinItem(index: 1, createdAt: start + 10, title: "One", appName: "Chrome", reproSteps: [save]),
                PinItem(index: 2, createdAt: start + 20, title: "Two", appName: "Chrome", reproSteps: [save, menu]),
            ]
            let (urlSession, calls) = LinearStub.session(LinearStub.happyPath)
            _ = try await LinearClient(urlSession: urlSession).shipSession(
                session, directory: directory, apiKey: "k", teamKey: "VID", grouped: grouped
            )
            let bodies = calls().operations("commentCreate").compactMap { $0.input["body"] as? String }
            func count(_ text: String, in body: String) -> Int { body.components(separatedBy: text).count - 1 }
            if grouped {
                let body = try #require(bodies.first)
                #expect(count("**Repro Trail:**", in: body) == 1)
                #expect(count("**Steps since Highlight #1:**\n\n1. ", in: body) == 1)
                #expect(count("Clicked Save", in: body) == 1 && count("Clicked Menu", in: body) == 1)
            } else {
                try #require(bodies.count == 2)
                #expect(!bodies[1].contains("Steps since"))
                #expect(bodies[1].contains("Clicked Save") && bodies[1].contains("Clicked Menu"))
            }
        }
    }

    @Test func missingScreenshotIsCalledOutInsteadOfLinkingLocally() async throws {
        try await withSession { session, directory in
            try FileManager.default.removeItem(at: directory.appendingPathComponent("pins/pin-003-annotated.png"))
            let (urlSession, calls) = LinearStub.session(LinearStub.happyPath)
            _ = try await LinearClient(urlSession: urlSession).shipSession(
                session, directory: directory, apiKey: "k", teamKey: "VID", grouped: false
            )
            let last = try #require(calls().operations("issueCreate").last?.input["description"] as? String)
            #expect(last.contains("screenshot file was missing"))
            #expect(!last.contains("![Annotated]"))
        }
    }

    @Test func unknownTeamStopsBeforeUploading() async throws {
        try await withSession { session, directory in
            let (urlSession, calls) = LinearStub.session { _, _ in (200, #"{"data":{"teams":{"nodes":[]}}}"#) }
            await #expect(throws: PinpointError.linearTeamNotFound("NOPE")) {
                try await LinearClient(urlSession: urlSession).shipSession(
                    session, directory: directory, apiKey: "k", teamKey: "nope", grouped: false
                )
            }
            #expect(calls().count == 1)
        }
    }

    @Test func failedUploadCreatesNoIssues() async throws {
        try await withSession { session, directory in
            let (urlSession, calls) = LinearStub.session { call, prior in
                call.method == "PUT" ? (403, "denied") : LinearStub.happyPath(call, prior)
            }
            await #expect(throws: PinpointError.self) {
                try await LinearClient(urlSession: urlSession).shipSession(
                    session, directory: directory, apiKey: "k", teamKey: "VID", grouped: false
                )
            }
            #expect(calls().operations("issueCreate").isEmpty)
        }
    }

    @Test func picksTheOnlyTeamWhenNoneIsSet() async throws {
        try await withSession { session, directory in
            let (urlSession, calls) = LinearStub.session(LinearStub.workspace(teams: ["ENG"]))
            let results = try await LinearClient(urlSession: urlSession).shipSession(
                session, directory: directory, apiKey: "k", teamKey: "  ", grouped: true
            )
            #expect(results.count == 1)
            #expect(calls().operations("issueCreate").first?.input["teamId"] as? String == "team-ENG")
        }
    }

    @Test(arguments: [[], ["ENG", "OPS"]])
    func asksForATeamKeyWhenTheChoiceIsNotObvious(_ teams: [String]) async throws {
        try await withSession { session, directory in
            let (urlSession, calls) = LinearStub.session(LinearStub.workspace(teams: teams))
            let error = await #expect(throws: PinpointError.linearTeamKeyRequired(teams)) {
                try await LinearClient(urlSession: urlSession).shipSession(
                    session, directory: directory, apiKey: "k", teamKey: "", grouped: false
                )
            }
            #expect(error?.errorDescription?.contains("Settings") == true)
            #expect(calls().operations("fileUpload").isEmpty)
        }
    }

    @Test func partialFailureNamesCreatedIssues() async throws {
        try await withSession { session, directory in
            let (urlSession, _) = LinearStub.session { call, prior in
                call.isOperation("issueCreate") && !prior.operations("issueCreate").isEmpty
                    ? (400, #"{"data":{"issueCreate":null},"errors":[{"message":"Bad","extensions":{"userPresentableMessage":"Rate limited"}}]}"#)
                    : LinearStub.happyPath(call, prior)
            }
            let error = await #expect(throws: PinpointError.self) {
                try await LinearClient(urlSession: urlSession).shipSession(
                    session, directory: directory, apiKey: "k", teamKey: "VID", grouped: false
                )
            }
            let message = try #require(error?.errorDescription)
            #expect(message.contains("Created VID-1, then pin #3 failed"))
            #expect(message.contains("Rate limited"))
        }
    }

    @Test func partialShipKeepsCreatedIssuesAndUploadsSoRetryFilesOnlyTheRest() async throws {
        try await withStore { store in
            let created = try await store.createSession()
            let png = try makePNG(width: 4, height: 4)
            for title in ["First", "Second"] {
                try await store.addPin(makePin(title: title, annotated: nil), annotatedPNG: png, croppedPNG: nil, sessionID: created.id)
            }
            let directory = store.directory(for: created.id)
            let loaded = try await store.loadSession(id: created.id)
            let pinIDs = loaded.pins.map(\.id)

            let (failing, _) = LinearStub.session(LinearStub.failingSecondIssue)
            await #expect(throws: PinpointError.self) {
                try await LinearClient(urlSession: failing).shipSession(
                    LinearClient.unshipped(loaded, pinIDs: pinIDs), directory: directory, apiKey: "k", teamKey: "VID",
                    grouped: false, onProgress: persisting(to: store, sessionID: created.id)
                )
            }
            let afterFailure = try await store.loadSession(id: created.id)
            #expect(afterFailure.pins.map(\.linearIssueIdentifier) == ["VID-1", nil])
            #expect(uploadedPaths(afterFailure) == ["pins/pin-001-annotated.png", "pins/pin-002-annotated.png"])

            let (retrySession, retryCalls) = LinearStub.session(LinearStub.happyPath)
            let results = try await LinearClient(urlSession: retrySession).shipSession(
                LinearClient.unshipped(afterFailure, pinIDs: pinIDs), directory: directory, apiKey: "k", teamKey: "VID",
                grouped: false, onProgress: persisting(to: store, sessionID: created.id)
            )
            #expect(results.count == 1)
            #expect(retryCalls().operations("fileUpload").isEmpty)
            #expect(retryCalls().using("PUT").isEmpty)
            let description = try #require(retryCalls().operations("issueCreate").first?.input["description"] as? String)
            #expect(description.contains("![Annotated](https://uploads.linear.app/pin-002-annotated.png)"))
            #expect(try await store.loadSession(id: created.id).pins.map(\.linearIssueIdentifier) == ["VID-1", "VID-1"])
        }
    }

    /// H3: `issueCreate` filed VID-1 but saving that failed. The retry finds VID-1 by its submission key and files
    /// nothing new.
    @Test(arguments: [false, true])
    func retryAfterUnsavedCreateReconcilesInsteadOfFilingTwice(grouped: Bool) async throws {
        try await withStore { store in
            let created = try await store.createSession()
            try await store.addPin(makePin(title: "Only", annotated: nil), annotatedPNG: nil, croppedPNG: nil, sessionID: created.id)
            let directory = store.directory(for: created.id)
            let loaded = try await store.loadSession(id: created.id)
            let pinIDs = loaded.pins.map(\.id)
            let (urlSession, calls) = LinearStub.session(LinearStub.findingFiledIssues)
            let client = LinearClient(urlSession: urlSession)
            let save = persisting(to: store, sessionID: created.id)

            await #expect(throws: PinpointError.self) {
                try await client.shipSession(
                    LinearClient.unshipped(loaded, pinIDs: pinIDs), directory: directory, apiKey: "k", teamKey: "VID",
                    grouped: grouped, onProgress: failingToSaveCreatedIssues(save)
                )
            }
            let afterFailure = try await store.loadSession(id: created.id)
            #expect(identifiers(afterFailure) == [nil])
            let key = try #require(afterFailure.pins[0].linearSubmissionKey)
            #expect(afterFailure.groupedLinearSubmissionKey == (grouped ? key : nil))
            let filed = try #require(calls().operations("issueCreate").first?.input["description"] as? String)
            #expect(filed.hasSuffix("<!-- pinpoint-id: \(key) -->"))

            let results = try await client.shipSession(
                LinearClient.unshipped(afterFailure, pinIDs: pinIDs), directory: directory, apiKey: "k", teamKey: "VID",
                grouped: grouped, onProgress: save
            )
            #expect(results.map(\.identifier) == ["VID-1"])
            #expect(calls().operations("issueCreate").count == 1)
            let lookup = try #require(calls().operations("issues").last)
            #expect(lookup.variables["marker"] as? String == "<!-- pinpoint-id: \(key) -->")
            #expect(lookup.variables["teamId"] as? String == "team-1")
            let reconciled = try await store.loadSession(id: created.id)
            #expect(identifiers(reconciled) == ["VID-1"])
            #expect(reconciled.groupedLinearSubmissionKey == nil)
        }
    }

    /// M3: the first try filed the issue but not its comment. The retry adds it, and only when Linear says it is missing.
    @Test(arguments: [false, true], [(#","comments":{"nodes":[]}"#, true), (#","comments":{"nodes":[{"id":"c"}]}"#, false), ("", false)])
    func aRetryAddsTheContextCommentThatIsMissing(grouped: Bool, comments: (json: String, areMissing: Bool)) async throws {
        try await withStore { store in
            let created = try await store.createSession()
            var pin = makePin(title: "Only", annotated: nil)
            pin.windowTitle = "Checkout"
            try await store.addPin(pin, annotatedPNG: nil, croppedPNG: nil, sessionID: created.id)
            let (urlSession, calls) = LinearStub.session { call, prior in
                call.isOperation("commentCreate") && prior.operations("commentCreate").isEmpty
                    ? (500, "") : LinearStub.finding(comments: comments.json)(call, prior)
            }
            let save = persisting(to: store, sessionID: created.id)
            func ship(_ onProgress: @escaping @Sendable (LinearShipEvent) async throws -> Void) async throws {
                let session = try await store.loadSession(id: created.id)
                _ = try await LinearClient(urlSession: urlSession).shipSession(
                    LinearClient.unshipped(session, pinIDs: session.pins.map(\.id)), directory: store.directory(for: created.id),
                    apiKey: "k", teamKey: "VID", grouped: grouped, onProgress: onProgress
                )
            }
            await #expect(throws: PinpointError.self) { try await ship(failingToSaveCreatedIssues(save)) }
            let key = try #require(try await store.loadSession(id: created.id).pins[0].linearSubmissionKey)
            try await ship(save)

            #expect(calls().operations("issueCreate").count == 1)
            let bodies = calls().operations("commentCreate").compactMap { $0.input["body"] as? String }
            try #require(!bodies.isEmpty)
            #expect(bodies.count == (comments.areMissing ? 2 : 1))
            #expect(Set(bodies).count == 1 && bodies[0].contains("Checkout") && bodies[0].hasSuffix("<!-- pinpoint-context: \(key) -->"))
            #expect(calls().operations("commentCreate").allSatisfy { $0.input["issueId"] as? String == "i1" })
            let lookup = try #require(calls().operations("issues").last)
            #expect(lookup.variables["contextMarker"] as? String == "<!-- pinpoint-context: \(key) -->")
            #expect(try await store.loadSession(id: created.id).pins[0].linearIssueIdentifier == "VID-1")
        }
    }

    /// C3: a password in a window title, a control's name or a sentence, and a Groq key, wherever text can go.
    @Test func labelledPasswordsAndGroqKeysNeverLeaveInAnyForm() async throws {
        let leaks = ["DemoBlue", "gsk_DEMOabc1234567890"]
        let window = "Window: Password: DemoBlue | Videntic", key = "Key gsk_DEMOabc1234567890"
        try await withStore { store in
            let id = try await store.createSession().id
            let step = ActionEvent(kind: .click, appName: window, windowTitle: window, elementTitle: key, summary: "Clicked \(window)")
            var pin = PinItem(title: window, isAutoGeneratedTitle: true, note: key, appName: window, rawVoiceTranscript: window)
            pin.windowTitle = window
            pin.reproSteps = [step]
            try await store.addPin(pin, annotatedPNG: nil, croppedPNG: nil, sessionID: id)
            try await store.saveKeyframe(CapturedFrame(jpegData: Data([1]), appName: window, url: nil), sessionID: id)
            try await store.updateSession(id) {
                $0.recentEvents = [step]
                $0.transcriptSegments = [.init(offsetSeconds: 1, text: window), .init(offsetSeconds: 2, text: key)]
                $0.title = window
                $0.isAutoGeneratedTitle = true
            }
            let session = try await store.finalizeSession(id: id) { MarkdownExporter.renderSession($0, sessionDirectory: $1) }
            var texts = try ["sessions/\(id)/session.json", "sessions/\(id)/bundle.md", "latest.json", "latest.md"].map {
                try String(contentsOf: store.baseURL.appending(path: $0), encoding: .utf8)
            }
            for call in [#""pinpoint_list_sessions""#, #""pinpoint_get_latest_session""#, #""pinpoint_get_session","arguments":{"sessionId":"\#(id)"}"#] {
                let request = #"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":\#(call)}}"#
                texts.append(try #require(await MCPServer.handleRequestLine(request, store: store)))
            }

            // As it was in memory, before anything was saved.
            var raw = session
            raw.pins = [pin]
            raw.pins[0].index = 1
            raw.title = window
            raw.transcriptSegments = [.init(offsetSeconds: 1, text: window), .init(offsetSeconds: 2, text: key)]
            raw.recentEvents = [step]
            texts.append(MarkdownExporter.renderSession(raw, sessionDirectory: store.directory(for: id)))
            for title in [window, nil] {
                raw.title = title
                let summary = SessionSummary(session: raw, directory: store.directory(for: id), totalBytes: 0)
                texts += [summary.displayTitle, String(decoding: try JSONEncoder.pinpoint.encode(summary), as: UTF8.self)]
                texts += [LinearClient.walkthroughTitle(of: raw), LinearClient.groupedTitle(for: raw.pins)]
                for (pins, grouped) in [(raw.pins, true), (raw.pins, false), ([], false)] {
                    var shipped = raw
                    shipped.pins = pins
                    let (urlSession, calls) = LinearStub.session(LinearStub.happyPath)
                    _ = try await LinearClient(urlSession: urlSession).shipSession(
                        shipped, directory: store.directory(for: id), apiKey: "k", teamKey: "VID", grouped: grouped
                    )
                    #expect(calls().operations("issueCreate").count == 1 && calls().operations("commentCreate").count == 1)
                    texts += calls().map { String(decoding: $0.body, as: UTF8.self) }
                }
            }
            for text in texts { for leak in leaks { #expect(!text.contains(leak), "\(text)") } }
            #expect(texts[0].contains("Videntic"))
        }
        let clip = AudioClip(startedAt: Date(), url: URL(fileURLWithPath: "/tmp/none.wav"))
        for spoken in [window, key] {
            let passage = try #require(SpokenPassage(TimedSpeech(start: 0, end: 1, text: spoken), in: clip))
            #expect(leaks.allSatisfy { !passage.text.contains($0) })
        }
    }

    /// C3: the label in one segment, the password in the next.
    @Test(arguments: [
        ["Password:", "DemoBlue"], ["The API", "key: DemoBlue works."], ["Password:", " ", "DemoBlue"],
        ["Password: 'my DemoBlue", "Demo’s DemoBlue' works."], ["Password: \"my DemoBlue", "or DemoBlue\" works."],
    ])
    func aPasswordInTheSegmentAfterItsLabelNeverLeaves(spoken: [String]) async throws {
        let clip = AudioClip(startedAt: Date(), url: URL(fileURLWithPath: "/tmp/none.wav"))
        let passages = SessionTranscriber.passages(spoken.enumerated().map {
            (TimedSpeech(start: Double($0.offset), end: Double($0.offset) + 1, text: $0.element), clip)
        })
        #expect(passages.allSatisfy { !$0.text.contains("DemoBlue") && $0.heard.count == SentenceEnd.words($0.text).count })
        // Frozen between the two, so the title and the note are made from either side.
        let pin = PinItem(isAutoGeneratedTitle: true, appName: "Arc")
        let transcript = SessionTranscript(passages, startedAt: clip.startedAt, windows: [
            pin.id: NarrationWindow(start: clip.startedAt, pinnedAt: clip.startedAt + 1, end: clip.startedAt + 5),
        ])

        try await withStore { store in
            let id = try await store.createSession().id
            try await store.addPin(pin, annotatedPNG: nil, croppedPNG: nil, sessionID: id)
            try await store.updateSession(id) { $0.take(transcript, except: []) }
            // Typed in Review, so it never went through the transcriber.
            try await store.updateSession(id) {
                $0.transcriptSegments = spoken.enumerated().map { .init(offsetSeconds: Double($0.offset), text: $0.element) }
            }
            let session = try await store.finalizeSession(id: id) { MarkdownExporter.renderSession($0, sessionDirectory: $1) }
            #expect(session.transcriptSegments.count == spoken.count)
            var texts = try ["session.json", "bundle.md"].map {
                try String(contentsOf: store.directory(for: id).appending(path: $0), encoding: .utf8)
            }
            let request = #"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"pinpoint_get_session","arguments":{"sessionId":"\#(id)"}}}"#
            texts.append(try #require(await MCPServer.handleRequestLine(request, store: store)))
            let (urlSession, calls) = LinearStub.session(LinearStub.happyPath)
            _ = try await LinearClient(urlSession: urlSession).shipSession(
                session, directory: store.directory(for: id), apiKey: "k", teamKey: "VID", grouped: true
            )
            #expect(calls().operations("issueCreate").count == 1)
            texts += calls().map { String(decoding: $0.body, as: UTF8.self) }
            for text in texts { #expect(!text.contains("DemoBlue"), "\(text)") }
            #expect(texts[0].contains("[REDACTED]"))
        }
    }

    @Test func neverUploadsFilesOutsideTheSession() async throws {
        try await withSession { session, directory in
            var tampered = session
            try makePNG(width: 4, height: 4).write(to: directory.deletingLastPathComponent().appendingPathComponent("outside.png"))
            tampered.pins[0].annotatedImagePath = "../outside.png"
            tampered.pins[0].croppedImagePath = nil
            let (urlSession, calls) = LinearStub.session(LinearStub.happyPath)
            _ = try await LinearClient(urlSession: urlSession).shipSession(
                tampered, directory: directory, apiKey: "k", teamKey: "VID", grouped: false
            )
            #expect(uploadedFilenames(calls()) == ["pin-003-annotated.png"])
        }
    }

    @Test func uploadsManyScreenshotsAFewAtATime() async throws {
        try await withStore { store in
            let created = try await store.createSession()
            let png = try makePNG(width: 4, height: 4)
            for number in 1...9 {
                try await store.addPin(makePin(title: "P\(number)", annotated: nil), annotatedPNG: png, croppedPNG: png, sessionID: created.id)
            }
            let (urlSession, calls) = LinearStub.session(LinearStub.happyPath)
            let results = try await LinearClient(urlSession: urlSession).shipSession(
                try await store.loadSession(id: created.id), directory: store.directory(for: created.id),
                apiKey: "k", teamKey: "VID", grouped: true
            )
            #expect(results.count == 1)
            #expect(calls().using("PUT").count == 18)
        }
    }

    // MARK: Description and comment

    /// A pin with everything a highlight can carry.
    private static func richPin(_ index: Int, at start: Date) -> PinItem {
        PinItem(
            index: index, createdAt: start + Double(index * 10), type: .uxPolish, title: "Actions feel clumped \(index)",
            note: "Too much at once, lin_api_AbC123dEf456.", expectedBehavior: "Show less.", appName: "Strawberry",
            windowTitle: "Project | Videntic", url: "https://app.videntic.com/clients/1844?tab=actions&token=hunter2",
            rawVoiceTranscript: "um so there is way too much here ghp_voice123456",
            annotatedImagePath: "pins/pin-00\(index)-annotated.png", croppedImagePath: "pins/pin-00\(index)-crop.png",
            reproSteps: [
                ActionEvent(timestamp: start + Double(index), kind: .click, appName: "Strawberry", summary: "Clicked Tab \(index)"),
            ],
            consoleErrors: ["TypeError: x sk-console12345678"],
            failedRequests: [.init(method: "GET", url: "https://a.com/api?token=hunter2", statusCode: 500, timestamp: start)],
            componentHint: "ActionList (div)",
            uploadedAssetURLs: [
                "pins/pin-00\(index)-annotated.png": "https://uploads.linear.app/\(index)-annotated",
                "pins/pin-00\(index)-crop.png": "https://uploads.linear.app/\(index)-crop",
            ]
        )
    }

    private static func richSession() -> QASession {
        let start = Date(timeIntervalSince1970: 1_798_000_000)
        return QASession(
            id: "20261227-rich", startedAt: start, endedAt: start + 112, pins: [richPin(1, at: start), richPin(2, at: start)],
            recentEvents: [.init(timestamp: start + 2, kind: .navigation, appName: "Strawberry", summary: "Navigated to https://a.com")],
            transcriptSegments: [.init(offsetSeconds: 1, text: "Um..."), .init(offsetSeconds: 3, text: "The inbox is clumped.")]
        )
    }

    /// Titles, notes, one screenshot and the page belong in the description; everything else in the comment.
    @Test(arguments: [true, false])
    func splitsAnIssueIntoACleanDescriptionAndATechnicalComment(grouped: Bool) async throws {
        let (urlSession, calls) = LinearStub.session(LinearStub.happyPath)
        let results = try await LinearClient(urlSession: urlSession).shipSession(
            Self.richSession(), directory: directory, apiKey: "k", teamKey: "VID", grouped: grouped
        )
        let descriptions = calls().operations("issueCreate").compactMap { $0.input["description"] as? String }
        let comments = calls().operations("commentCreate").map(\.input)
        try #require(descriptions.count == (grouped ? 1 : 2) && comments.count == descriptions.count)
        #expect(comments.map { $0["issueId"] as? String } == results.map(\.id))

        for description in descriptions {
            for present in [
                "**Observed:** Too much at once, [REDACTED].", "**Expected:** Show less.",
                "**Page:** [app.videntic.com/clients/1844](https://app.videntic.com/clients/1844?tab=actions)",
                "![Annotated](https://uploads.linear.app/1-annotated)", "<!-- pinpoint-id: pinpoint-",
            ] where grouped || description == descriptions[0] { #expect(description.contains(present), "\(present)") }
            for absent in [
                "Strawberry", "Cropped", "-crop", "Raw voice", "Timeline", "Um", "[00:", "Clicked", "Console", "Component",
                "Failed", "20261227-rich`", "hunter2", "lin_api",
            ] { #expect(!description.contains(absent), "\(absent)") }
        }
        #expect(descriptions[0].contains("## Overview\n\n- **UX Polish:** Actions feel clumped 1\n- ") == grouped)
        #expect(descriptions[0].contains("### 1. [UX Polish] Actions feel clumped 1\n\n**Observed:**") == grouped)

        for (index, comment) in comments.enumerated() {
            let body = try #require(comment["body"] as? String)
            #expect(body.hasPrefix("## Full Walkthrough & Technical Context\n\n"))
            for present in [
                "> **Raw voice:** um so there is way too much here [REDACTED]", "![Cropped](https://uploads.linear.app/\(index + 1)-crop)",
                "Clicked Tab \(index + 1)", "**Component:** ActionList (div)", "**Console Errors:**", "`GET https://a.com/api` → 500",
                "**Window:** Project | Videntic (Strawberry)", "_Session `20261227-rich` • 1m 52s_", "<!-- pinpoint-context: pinpoint-",
            ] { #expect(body.contains(present), "\(present)") }
            for secret in ["hunter2", "ghp_voice", "sk-console"] { #expect(!body.contains(secret)) }
            #expect(body.contains("- [00:03] “The inbox is clumped.”") == grouped)
            #expect(body.contains("→ **Highlight #2**") == grouped)
        }
    }

    @Test func aHighlightWithNothingMoreToSayGetsNoComment() async throws {
        for grouped in [true, false] {
            let (urlSession, calls) = LinearStub.session(LinearStub.happyPath)
            let pin = PinItem(index: 1, title: "Broken", note: "Broken", appName: "Figma", rawVoiceTranscript: "um broken")
            _ = try await LinearClient(urlSession: urlSession).shipSession(
                QASession(id: "s", pins: [pin]), directory: directory, apiKey: "k", teamKey: "VID", grouped: grouped
            )
            #expect(calls().operations("commentCreate").isEmpty)
            let description = calls().operations("issueCreate").first?.input["description"] as? String
            #expect(description?.contains("**App:** Figma") == true && description?.contains("Overview") == false)
        }
    }

    @Test(arguments: [(500, "oops"), (200, #"{"data":{"commentCreate":{"success":false}}}"#)])
    func aFailedCommentNeverLosesTheIssue(status: Int, body: String) async throws {
        try await withStore { store in
            let id = try await store.createSession().id
            for index in 1...2 {
                var pin = Self.richPin(index, at: Date())
                pin.annotatedImagePath = nil
                pin.croppedImagePath = nil
                try await store.addPin(pin, annotatedPNG: nil, croppedPNG: nil, sessionID: id)
            }
            let (urlSession, calls) = LinearStub.session { call, prior in
                call.isOperation("commentCreate") ? (status, body) : LinearStub.happyPath(call, prior)
            }
            let results = try await LinearClient(urlSession: urlSession).shipSession(
                try await store.loadSession(id: id), directory: store.directory(for: id), apiKey: "k", teamKey: "VID",
                grouped: false, onProgress: persisting(to: store, sessionID: id)
            )
            #expect(results.map(\.identifier) == ["VID-1", "VID-2"])
            #expect(calls().operations("commentCreate").count == 2)
            let shipped = try await store.loadSession(id: id)
            #expect(identifiers(shipped) == ["VID-1", "VID-2"])
            #expect(LinearClient.unshipped(shipped, pinIDs: shipped.pins.map(\.id)).pins.isEmpty)
        }
    }

    /// The issue is all a retry finds, so its comment goes up even when saving the link failed.
    @Test func theCommentIsPostedEvenIfTheLinkCannotBeSaved() async throws {
        let (urlSession, calls) = LinearStub.session(LinearStub.happyPath)
        await #expect(throws: PinpointError.storageFailed("disk full")) {
            try await LinearClient(urlSession: urlSession).shipSession(
                Self.richSession(), directory: directory, apiKey: "k", teamKey: "VID", grouped: true,
                onProgress: failingToSaveCreatedIssues { _ in }
            )
        }
        #expect(calls().operations("commentCreate").count == 1)
    }

    @Test func aWalkthroughWithoutHighlightsReadsAsProse() async throws {
        try await withWalkthrough([]) { _, session, directory in
            var session = session
            session.transcriptSegments += [.init(offsetSeconds: 6, text: "Um..."), .init(offsetSeconds: 8, text: "And, um, it never stops.")]
            let (urlSession, calls) = LinearStub.session(LinearStub.happyPath)
            _ = try await LinearClient(urlSession: urlSession).shipSession(
                session, directory: directory, apiKey: "k", teamKey: "VID", grouped: false
            )
            let description = try #require(calls().operations("issueCreate").first?.input["description"] as? String)
            #expect(description.hasPrefix("""
                ## Recording

                ![Session recording](https://uploads.linear.app/recording.mp4)

                ## Summary

                The loader is really choppy. And, it never stops.

                <!-- pinpoint-id: pinpoint-walkthrough-
                """))
            let comment = try #require(calls().operations("commentCreate").first?.input["body"] as? String)
            #expect(comment.contains("- [00:06] “Um...”") && comment.contains("- [00:08] “And, um, it never stops.”"))
        }
    }

    @Test func longNarrationIsCutBetweenParagraphs() {
        let sentence = "The chart jumps around whenever I scroll the page."
        let session = QASession(id: "s", transcriptSegments: (0..<100).map { .init(offsetSeconds: Double($0), text: sentence) })
        let text = LinearTicket.description(of: session, pins: [], video: .none, assetURLs: [:])
        #expect(text.hasSuffix("page.\n\n…") && text.count < LinearTicket.narrationLimit + 500)
    }

    // MARK: Walkthroughs

    private static let narration = TranscriptSegment(offsetSeconds: 3, text: "The loader is really choppy.")

    /// A narrated session with a recording of `videoBytes`, and one highlight per title.
    private func withWalkthrough(
        _ titles: [String], videoBytes: Int = 64,
        _ body: (SessionStore, QASession, URL) async throws -> Void
    ) async throws {
        try await withStore { store in
            let id = try await store.createSession().id
            for title in titles {
                try await store.addPin(
                    makePin(title: title, annotated: nil),
                    annotatedPNG: try makePNG(width: 4, height: 4), croppedPNG: nil, sessionID: id
                )
            }
            try await store.addTranscriptSegment(Self.narration, sessionID: id)
            let video = try await store.videoURL(sessionID: id)
            try Data([1]).write(to: video)
            // Sparse, so a large one costs nothing.
            let file = try FileHandle(forWritingTo: video)
            try file.truncate(atOffset: UInt64(videoBytes))
            try file.close()
            try await store.attachVideo(sessionID: id)
            try await body(store, try await store.loadSession(id: id), store.directory(for: id))
        }
    }

    @Test func aGroupedIssueCarriesTheRecordingAndTheStory() async throws {
        try await withWalkthrough(["First", "Second"]) { store, session, directory in
            let (urlSession, calls) = LinearStub.session(LinearStub.happyPath)
            let client = LinearClient(urlSession: urlSession)
            _ = try await client.shipSession(
                LinearClient.unshipped(session, pinIDs: session.pins.map(\.id)), directory: directory,
                apiKey: "k", teamKey: "VID", grouped: true, onProgress: persisting(to: store, sessionID: session.id)
            )
            let upload = try #require(calls().operations("fileUpload").first { $0.variables["filename"] as? String == "recording.mp4" })
            #expect(upload.variables["contentType"] as? String == "video/mp4")
            #expect(upload.variables["size"] as? Int == 64)
            let put = try #require(calls().using("PUT").first { $0.url.contains("recording.mp4") })
            #expect(put.headers["Content-Type"] == "video/mp4")
            #expect(put.body.count == 64)
            let description = try #require(calls().operations("issueCreate").first?.input["description"] as? String)
            #expect(description.contains("https://uploads.linear.app/recording.mp4"))
            #expect(description.contains("\n\n### 2. [Bug] Second\n\n"))
            #expect(!description.contains("Timeline") && !description.contains("choppy"))
            let comment = try #require(calls().operations("commentCreate").first?.input["body"] as? String)
            #expect(comment.contains("### Walkthrough Timeline\n\n"))
            #expect(comment.contains("- [00:03] “The loader is really choppy.”"))
            #expect(!comment.contains(directory.path))
            #expect(!description.contains(directory.path))
            #expect(try await store.loadSession(id: session.id).uploadedVideoURL == "https://uploads.linear.app/recording.mp4")
        }
    }

    /// One of the two turns out to be filed already, so the other goes alone.
    @Test func whatIsLeftAfterARetryDoesNotTellTheWholeStory() async throws {
        try await withWalkthrough(["First", "Second"]) { _, session, directory in
            var session = session
            session.summary = "Both are broken."
            session.pins[0].linearSubmissionKey = "filed-before"
            let (urlSession, calls) = LinearStub.session { call, prior in
                call.isOperation("issues")
                    ? (200, #"{"data":{"issues":{"nodes":[{"id":"i","identifier":"VID-9","url":"https://linear.app/VID-9","title":"First","comments":{"nodes":[{"id":"c"}]}}]}}}"#)
                    : LinearStub.happyPath(call, prior)
            }
            let results = try await LinearClient(urlSession: urlSession).shipSession(
                session, directory: directory, apiKey: "k", teamKey: "VID", grouped: true
            )
            #expect(results.map(\.identifier) == ["VID-9", "VID-1"])
            let description = try #require(calls().operations("issueCreate").first?.input["description"] as? String)
            #expect(description.contains("Second") && !description.contains("Both are broken") && !description.contains("recording.mp4"))
            #expect(!calls().operations("commentCreate").contains { ($0.input["body"] as? String)?.contains("choppy") == true })
        }
    }

    @Test func separateIssuesAndPartialSelectionsLeaveTheRecordingOut() async throws {
        try await withWalkthrough(["First", "Second"]) { _, session, directory in
            var partial = session
            partial.pins[1].isSelectedForExport = false
            for (session, grouped) in [(session, false), (partial, true)] {
                let (urlSession, calls) = LinearStub.session(LinearStub.happyPath)
                let pinIDs = session.pins.filter(\.isSelectedForExport).map(\.id)
                _ = try await LinearClient(urlSession: urlSession).shipSession(
                    LinearClient.unshipped(session, pinIDs: pinIDs), directory: directory,
                    apiKey: "k", teamKey: "VID", grouped: grouped
                )
                #expect(!uploadedFilenames(calls()).contains("recording.mp4"))
                for issue in calls().operations("issueCreate") {
                    #expect((issue.input["description"] as? String)?.contains("choppy") == false)
                }
                for comment in calls().operations("commentCreate") {
                    #expect((comment.input["body"] as? String)?.contains("choppy") == false)
                }
            }
        }
    }

    @Test func aRecordingTooLargeForLinearIsMentionedInstead() async throws {
        try await withWalkthrough(["First"], videoBytes: LinearClient.maxVideoBytes + 1) { _, session, directory in
            let (urlSession, calls) = LinearStub.session(LinearStub.happyPath)
            _ = try await LinearClient(urlSession: urlSession).shipSession(
                session, directory: directory, apiKey: "k", teamKey: "VID", grouped: true
            )
            #expect(uploadedFilenames(calls()) == ["pin-001-annotated.png"])
            let description = try #require(calls().operations("issueCreate").first?.input["description"] as? String)
            #expect(description.contains("_The recording (45 MB) was too large to attach._"))
        }
    }

    /// Filing the issue worked but saving that didn't: the retry finds it, and uploads nothing again.
    @Test func aWalkthroughWithoutHighlightsIsFiledExactlyOnce() async throws {
        try await withWalkthrough([]) { store, session, directory in
            let (urlSession, calls) = LinearStub.session(LinearStub.findingFiledIssues)
            let client = LinearClient(urlSession: urlSession)
            let save = persisting(to: store, sessionID: session.id)
            await #expect(throws: PinpointError.self) {
                try await client.shipSession(
                    LinearClient.unshipped(session, pinIDs: []), directory: directory, apiKey: "k", teamKey: "VID",
                    grouped: false, onProgress: failingToSaveCreatedIssues(save)
                )
            }
            let retried = try await client.shipSession(
                LinearClient.unshipped(try await store.loadSession(id: session.id), pinIDs: []), directory: directory,
                apiKey: "k", teamKey: "VID", grouped: false, onProgress: save
            )
            #expect(retried.map(\.identifier) == ["VID-1"])
            #expect(uploadedFilenames(calls()) == ["recording.mp4"])
            let issues = calls().operations("issueCreate").map(\.input)
            #expect(issues.count == 1)
            #expect(issues[0]["title"] as? String == "Walkthrough: The loader is really choppy")
            #expect((issues[0]["description"] as? String)?.contains("uploads.linear.app/recording.mp4") == true)
            let shipped = try await store.loadSession(id: session.id)
            #expect(shipped.walkthroughIssueIdentifier == "VID-1")
            #expect(shipped.groupedLinearSubmissionKey == nil && shipped.walkthroughLinearSubmissionKey == nil)
        }
    }

    /// M1: a walkthrough whose issue was never saved, and a group of highlights in the same state, are both found again.
    @Test func theWalkthroughAndAGroupNeverShareASubmissionKey() throws {
        let pin = makePin(title: "First")
        var session = QASession(id: "s", pins: [pin])
        session.record(.submitting(pinIDs: [], key: "walkthrough", grouped: false))
        session.record(.submitting(pinIDs: [pin.id], key: "group", grouped: true))
        #expect(session.walkthroughLinearSubmissionKey == "walkthrough" && session.groupedLinearSubmissionKey == "group")
        let loaded = try JSONDecoder.pinpoint.decode(QASession.self, from: JSONEncoder.pinpoint.encode(session))
        #expect(loaded.walkthroughLinearSubmissionKey == "walkthrough")

        let issue = LinearIssueResult(id: "i", identifier: "VID-1", url: "u", title: "T")
        session.record(.created(pinIDs: [pin.id], issue: issue))
        #expect(session.walkthroughLinearSubmissionKey == "walkthrough" && session.groupedLinearSubmissionKey == nil)
        session.record(.created(pinIDs: [], issue: issue))
        #expect(session.walkthroughLinearSubmissionKey == nil && session.walkthroughIssueIdentifier == "VID-1")
    }

    /// M2: whatever the caller passes in, unchecked highlights take the story and the recording with them.
    @Test func shipSessionItselfKeepsAWalkthroughWithUncheckedHighlightsPrivate() async throws {
        try await withWalkthrough(["First", "Second"]) { _, session, directory in
            var partial = session
            partial.pins[1].isSelectedForExport = false
            let (urlSession, calls) = LinearStub.session(LinearStub.happyPath)
            let client = LinearClient(urlSession: urlSession)
            _ = try await client.shipSession(partial, directory: directory, apiKey: "k", teamKey: "VID", grouped: true)
            #expect(uploadedFilenames(calls()) == ["pin-001-annotated.png"])
            let description = try #require(calls().operations("issueCreate").first?.input["description"] as? String)
            #expect(!description.contains("choppy") && !description.contains("recording"))
        }
        try await withWalkthrough(["Only"]) { _, session, directory in
            var unchecked = session
            unchecked.pins[0].isSelectedForExport = false
            var shipped = session
            shipped.pins[0].linearIssueIdentifier = "VID-1"
            let (urlSession, calls) = LinearStub.session(LinearStub.happyPath)
            for session in [unchecked, LinearClient.unshipped(unchecked, pinIDs: []), LinearClient.unshipped(shipped, pinIDs: [])] {
                let results = try await LinearClient(urlSession: urlSession).shipSession(
                    session, directory: directory, apiKey: "k", teamKey: "VID", grouped: true
                )
                #expect(results.isEmpty)
            }
            #expect(calls().isEmpty)
        }
    }

    /// M7: nothing was said, and Linear can't take the recording.
    @Test(arguments: [LinearClient.maxVideoBytes + 1, nil])
    func aSilentWalkthroughWithoutAnAttachableRecordingIsNotFiled(videoBytes: Int?) async throws {
        try await withWalkthrough([], videoBytes: videoBytes ?? 64) { store, session, directory in
            var silent = session
            silent.transcriptSegments = []
            if videoBytes == nil { try FileManager.default.removeItem(at: directory.appendingPathComponent("recording.mp4")) }
            let (urlSession, calls) = LinearStub.session(LinearStub.happyPath)
            let error = await #expect(throws: PinpointError.self) {
                try await LinearClient(urlSession: urlSession).shipSession(
                    silent, directory: directory, apiKey: "k", teamKey: "VID", grouped: false,
                    onProgress: persisting(to: store, sessionID: session.id)
                )
            }
            #expect(error?.errorDescription?.contains(videoBytes == nil ? "missing" : "too large") == true)
            #expect(calls().operations("issueCreate").isEmpty && calls().operations("fileUpload").isEmpty)
            #expect(try await store.loadSession(id: session.id).walkthroughLinearSubmissionKey == nil)
        }
    }

    @Test func nothingSelectedMakesNoRequests() async throws {
        let (urlSession, calls) = LinearStub.session(LinearStub.happyPath)
        let session = QASession(id: "s1", pins: [makePin(selected: false)])
        let results = try await LinearClient(urlSession: urlSession).shipSession(
            session, directory: directory, apiKey: "k", teamKey: "VID", grouped: true
        )
        #expect(results.isEmpty)
        #expect(calls().isEmpty)
    }

    @Test(arguments: [
        ("lin_api_x", "lin_api_x"), ("Bearer lin_api_x", "lin_api_x"),
        ("bearer lin_oauth_x", "Bearer lin_oauth_x"), ("lin_oauth_x", "Bearer lin_oauth_x"),
    ])
    func formatsAuthorization(key: String, expected: String) throws {
        #expect(try LinearClient.authorization(for: key) == expected)
    }

    @Test(arguments: ["", "  \n", "Bearer "])
    func rejectsBlankKey(key: String) {
        #expect(throws: PinpointError.linearAPIKeyMissing) { try LinearClient.authorization(for: key) }
    }

    @Test(arguments: [(401, "{}", "rejected the API key"), (502, "<html>", "HTTP 502"), (200, "{}", "Unexpected response")])
    func reportsBadResponses(status: Int, body: String, expected: String) throws {
        let error = #expect(throws: PinpointError.self) {
            let _: LinearClient.TeamsData = try LinearClient.parse(Data(body.utf8), status: status)
        }
        #expect(error?.errorDescription?.contains(expected) == true)
    }
}
