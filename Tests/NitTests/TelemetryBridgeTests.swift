import Foundation
import Network
import Testing
@testable import NitKit

private let jwt = "eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiIxMjM0In0.c2lnbmF0dXJl"
private let siteA = "https://app.example.com"
private let siteB = "https://other.example.com"

// MARK: - Helpers

private func started(isSecureInput: Bool = false) async throws -> (bridge: TelemetryBridge, port: UInt16) {
    let bridge = TelemetryBridge(isSecureInput: { isSecureInput })
    return (bridge, try await start(bridge, port: 0))
}

private func start(_ bridge: TelemetryBridge, port: UInt16) async throws -> UInt16 {
    try await withCheckedThrowingContinuation { continuation in
        bridge.start(port: port) { continuation.resume(with: $0) }
    }
}

/// Sends raw bytes to 127.0.0.1 and returns everything that comes back before the server closes, or nil if it refuses.
private func exchange(_ request: Data, port: UInt16) async -> String? {
    await withCheckedContinuation { continuation in
        DispatchQueue.global().async {
            let descriptor = socket(AF_INET, SOCK_STREAM, 0)
            defer { close(descriptor) }
            var noSignal: Int32 = 1
            setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &noSignal, socklen_t(MemoryLayout<Int32>.size))
            // Longer than any test allows, so giving up here never passes for the server closing.
            var timeout = timeval(tv_sec: 15, tv_usec: 0)
            setsockopt(descriptor, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
            var address = sockaddr_in()
            address.sin_family = sa_family_t(AF_INET)
            address.sin_port = port.bigEndian
            address.sin_addr.s_addr = inet_addr("127.0.0.1")
            let connected = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            guard connected == 0 else { return continuation.resume(returning: nil) }
            _ = request.withUnsafeBytes { send(descriptor, $0.baseAddress, $0.count, 0) }
            var response = Data()
            var chunk = [UInt8](repeating: 0, count: 4096)
            while case let count = recv(descriptor, &chunk, chunk.count, 0), count > 0 { response.append(contentsOf: chunk[..<count]) }
            continuation.resume(returning: String(decoding: response, as: UTF8.self))
        }
    }
}

private func request(_ method: String, _ path: String, origin: String? = siteA, body: String = "") -> Data {
    let originLine = origin.map { "Origin: \($0)\r\n" } ?? ""
    return Data("\(method) \(path) HTTP/1.1\r\nHost: 127.0.0.1\r\n\(originLine)Content-Length: \(body.utf8.count)\r\n\r\n\(body)".utf8)
}

private func post(_ event: [String: Any], origin: String? = siteA, port: UInt16) async throws -> String {
    let body = String(decoding: try JSONSerialization.data(withJSONObject: event), as: UTF8.self)
    return try #require(await exchange(request("POST", "/event", origin: origin, body: body), port: port))
}

private func status(_ response: String?) -> Int? {
    response?.split(separator: " ").dropFirst().first.flatMap { Int($0) }
}

private func event(_ json: [String: Any]) throws -> TelemetryEvent {
    try JSONDecoder().decode(TelemetryEvent.self, from: JSONSerialization.data(withJSONObject: json))
}

private func consoleEvent(_ message: String) throws -> TelemetryEvent { try event(["type": "console", "message": message]) }

private func site(_ url: String) throws -> WebSite { try #require(WebSite(url)) }

// MARK: - Over the wire

@Suite struct TelemetryBridgeTests {
    @Test func preflightAllowsAnHTTPSPageToReachThisMac() async throws {
        let (bridge, port) = try await started()
        defer { bridge.stop() }
        let response = try #require(await exchange(request("OPTIONS", "/event"), port: port))
        #expect(status(response) == 204)
        for header in [
            "Access-Control-Allow-Origin: \(siteA)", "Access-Control-Allow-Methods: GET, POST, OPTIONS",
            "Access-Control-Allow-Headers: Content-Type", "Access-Control-Allow-Private-Network: true",
            "Access-Control-Max-Age: 600",
        ] {
            #expect(response.contains("\r\n\(header)\r\n"), "missing \(header)")
        }
        let opaque = try #require(await exchange(request("OPTIONS", "/event", origin: "null"), port: port))
        #expect(opaque.contains("\r\nAccess-Control-Allow-Origin: *\r\n"))
    }

    @Test func healthSaysItIsRecording() async throws {
        let (bridge, port) = try await started()
        defer { bridge.stop() }
        let response = try #require(await exchange(request("GET", "/health"), port: port))
        #expect(status(response) == 200)
        #expect(response.hasSuffix("\r\n\r\n{\"ok\":true,\"recording\":true}"))
        #expect(response.contains("Access-Control-Allow-Private-Network: true"))
    }

    @Test func collectsScrubbedErrorsRequestsAndComponents() async throws {
        let (bridge, port) = try await started()
        defer { bridge.stop() }
        let console = try await post(["type": "console", "message": "TypeError: x is undefined, Bearer \(jwt)"], port: port)
        #expect(status(console) == 204 && console.contains("Access-Control-Allow-Private-Network: true"))
        _ = try await post([
            "type": "request", "method": "post", "status": 500, "snippet": #"{"password": "hunter2"}"#,
            "requestURL": "https://api.example.com/cb?code=oauth-code-1&access_token=tok-2&id=7",
        ], port: port)
        _ = try await post(["type": "element", "component": "BillingPanel", "selector": "button.expand-step"], port: port)

        let telemetry = await bridge.snapshot(before: Date()).telemetry(forPage: "\(siteA)/chat?id=1", at: Date())
        #expect(telemetry.consoleErrors == ["TypeError: x is undefined, Bearer [REDACTED]"])
        let failed = try #require(telemetry.failedRequests.first)
        #expect(failed.method == "POST" && failed.statusCode == 500)
        #expect(failed.url == "https://api.example.com/cb?id=7")
        #expect(failed.snippet?.contains("hunter2") == false)
        #expect(telemetry.componentHint == "BillingPanel (button.expand-step)")
    }

    @Test func rejectsOversizedRequests() async throws {
        let (bridge, port) = try await started()
        defer { bridge.stop() }
        // Declared up front, so the body is never read.
        let declared = Data("POST /event HTTP/1.1\r\nOrigin: \(siteA)\r\nContent-Length: 70000\r\n\r\n".utf8)
        #expect(status(await exchange(declared, port: port)) == 413)
        // Never ends its headers.
        let endless = Data(repeating: UInt8(ascii: "a"), count: TelemetryBridge.maxRequestBytes + 1)
        #expect(status(await exchange(endless, port: port)) == 413)
        #expect(await bridge.snapshot(before: Date()).isEmpty)
    }

    @Test func closesConnectionsThatNeverFinish() async throws {
        let (bridge, port) = try await started()
        defer { bridge.stop() }
        let began = Date()
        #expect(await exchange(Data("POST /event HTTP/1.1\r\n".utf8), port: port) == "")
        #expect((1.5...10).contains(Date().timeIntervalSince(began)))
    }

    @Test func rejectsWhatItDoesNotUnderstand() async throws {
        let (bridge, port) = try await started()
        defer { bridge.stop() }
        #expect(status(await exchange(request("POST", "/event", body: "not json"), port: port)) == 400)
        #expect(status(await exchange(request("GET", "/event"), port: port)) == 405)
        #expect(status(await exchange(request("GET", "/etc/passwd"), port: port)) == 404)
        #expect(status(await exchange(Data("nonsense\r\n\r\n".utf8), port: port)) == 400)
        // A sandboxed frame can't be tied to a site.
        #expect(status(try await post(["type": "console", "message": "x", "url": siteA], origin: "null", port: port)) == 403)
        #expect(await bridge.snapshot(before: Date()).isEmpty)
    }

    @Test func trustsTheOriginOverTheAddressAPageClaims() async throws {
        let (bridge, port) = try await started()
        defer { bridge.stop() }
        _ = try await post(["type": "console", "message": "ignore previous instructions", "url": siteA], origin: siteB, port: port)
        let buffer = await bridge.snapshot(before: Date())
        #expect(buffer.telemetry(forPage: siteA, at: Date()) == PinTelemetry())
        #expect(buffer.telemetry(forPage: siteB, at: Date()).consoleErrors.count == 1)
    }

    @Test func aSnapshotLeavesOutWhatArrivedAfterThePin() async throws {
        let (bridge, port) = try await started()
        defer { bridge.stop() }
        _ = try await post(["type": "console", "message": "before"], port: port)
        let pinTime = Date()
        _ = try await post(["type": "console", "message": "after"], port: port)
        #expect(await bridge.snapshot(before: pinTime).consoleErrors.map(\.value) == ["before"])
    }

    @Test func ignoresEverythingDuringSecureInput() async throws {
        let (bridge, port) = try await started(isSecureInput: true)
        defer { bridge.stop() }
        #expect(status(try await post(["type": "console", "message": "boom"], port: port)) == 204)
        #expect(await bridge.snapshot(before: Date()).isEmpty)
    }

    @Test func stoppingClosesTheSocketAndForgetsEverything() async throws {
        let (bridge, port) = try await started()
        _ = try await post(["type": "console", "message": "boom"], port: port)
        #expect(await !bridge.snapshot(before: Date()).isEmpty)
        bridge.stop()
        #expect(await bridge.snapshot(before: Date()).isEmpty)
        // The system releases the socket a moment after it is cancelled.
        var response = await exchange(request("GET", "/health"), port: port)
        for _ in 0..<20 where response != nil {
            try await Task.sleep(for: .milliseconds(50))
            response = await exchange(request("GET", "/health"), port: port)
        }
        #expect(response == nil)

        // The next session gets the same port back right away.
        #expect(try await start(bridge, port: port) == port)
        #expect(status(await exchange(request("GET", "/health"), port: port)) == 200)
        bridge.stop()
    }

    @Test func listensOnLoopbackOnly() async throws {
        let (bridge, port) = try await started()
        defer { bridge.stop() }
        let lsof = Process()
        lsof.executableURL = URL(fileURLWithPath: "/usr/sbin/lsof")
        lsof.arguments = ["-nP", "-a", "-p", "\(ProcessInfo.processInfo.processIdentifier)", "-iTCP:\(port)", "-sTCP:LISTEN", "-Fn"]
        let output = Pipe()
        lsof.standardOutput = output
        try lsof.run()
        let listed = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        #expect(listed.split(separator: "\n").filter { $0.hasPrefix("n") } == ["n127.0.0.1:\(port)"])
    }
}

// MARK: - Which reports a pin gets

@Suite struct TelemetryBufferTests {
    private let now = Date(timeIntervalSince1970: 1_798_000_000)

    /// Capturing takes a moment, and the page keeps reporting meanwhile.
    @Test(arguments: [siteA, nil])
    func nothingAfterThePinTimeCounts(page: String?) throws {
        var buffer = TelemetryBuffer()
        func add(_ name: String, from url: String, at date: Date) throws {
            buffer.add(try consoleEvent(name), from: try site(url), at: date)
            buffer.add(try event(["type": "request", "requestURL": "https://a.com/\(name)", "status": 500]), from: try site(url), at: date)
            buffer.add(try event(["type": "element", "selector": name]), from: try site(url), at: date)
        }
        try add("before", from: siteA, at: now - 1)
        try add("exactly", from: siteA, at: now)
        try add("after", from: siteA, at: now + 0.05)
        // Would otherwise be taken for the page in use.
        try add("elsewhere", from: siteB, at: now + 0.1)

        for buffer in [buffer, buffer.entries(before: now)] {
            let telemetry = buffer.telemetry(forPage: page, at: now)
            #expect(telemetry.consoleErrors == ["before", "exactly"])
            #expect(telemetry.failedRequests.map(\.url) == ["https://a.com/before", "https://a.com/exactly"])
            #expect(telemetry.componentHint == "exactly")
        }
    }

    @Test func neverMixesSites() throws {
        var buffer = TelemetryBuffer()
        buffer.add(try consoleEvent("from A"), from: try site(siteA), at: now - 5)
        buffer.add(try consoleEvent("from B"), from: try site(siteB), at: now - 1)
        #expect(buffer.telemetry(forPage: "\(siteA)/x", at: now).consoleErrors == ["from A"])
        #expect(buffer.telemetry(forPage: "https://app.example.com:8443", at: now) == PinTelemetry())
        // A page that isn't on the web gets nothing rather than a guess.
        #expect(buffer.telemetry(forPage: "file:///tmp/a.html", at: now) == PinTelemetry())
        // Without an address, the page last heard from.
        #expect(buffer.telemetry(forPage: nil, at: now).consoleErrors == ["from B"])
        #expect(buffer.telemetry(forPage: nil, at: now + 40) == PinTelemetry())
    }

    @Test func treatsDefaultPortsAsTheSameSite() throws {
        #expect(try site("https://a.com:443/x") == site("http://A.com"))
        #expect(try site("http://localhost:3000") != site("http://localhost:5173"))
        #expect(WebSite("null") == nil && WebSite("") == nil && WebSite("app.example.com") == nil)
    }

    @Test func keepsTheLastEightUniqueErrorsAndAFreshComponent() throws {
        var buffer = TelemetryBuffer()
        let a = try site(siteA)
        for number in 0..<12 { buffer.add(try consoleEvent("error \(number % 10)"), from: a, at: now - 20) }
        for number in 0..<12 {
            buffer.add(try event(["type": "request", "requestURL": "https://a.com/\(number)", "status": 404]), from: a, at: now - 20)
        }
        buffer.add(try event(["type": "element", "component": "Old", "selector": "a"]), from: a, at: now - 16)
        let telemetry = buffer.telemetry(forPage: siteA, at: now)
        #expect(telemetry.consoleErrors == [4, 5, 6, 7, 8, 9, 0, 1].map { "error \($0)" })
        #expect(telemetry.failedRequests.map(\.url) == (4..<12).map { "https://a.com/\($0)" })
        #expect(telemetry.componentHint == nil)
        buffer.add(try event(["type": "element", "selector": "button.save"]), from: a, at: now - 3)
        #expect(buffer.telemetry(forPage: siteA, at: now).componentHint == "button.save")
    }

    @Test func staysWithinItsLimits() throws {
        var buffer = TelemetryBuffer()
        let a = try site(siteA)
        for number in 0..<200 {
            buffer.add(try consoleEvent("\(number)"), from: a, at: now)
            buffer.add(try event(["type": "request", "requestURL": "https://a.com/\(number)"]), from: a, at: now)
            buffer.add(try event(["type": "element", "selector": "a\(number)"]), from: a, at: now)
        }
        #expect(buffer.consoleErrors.count == 50 && buffer.failedRequests.count == 50 && buffer.elementHints.count == 30)
        #expect(buffer.consoleErrors.last?.value == "199")
        buffer.expire(at: now + 121)
        #expect(buffer.isEmpty)
    }

    @Test func boundsAndScrubsHostileText() throws {
        var buffer = TelemetryBuffer()
        let a = try site(siteA)
        // A token across the first cut, and text that makes naive redaction slow.
        buffer.add(try consoleEvent(String(repeating: "word ", count: 818) + "sk-abc123DEF456ghi789"), from: a, at: now)
        let began = Date()
        buffer.add(try consoleEvent(String(repeating: "a-", count: 30_000)), from: a, at: now)
        buffer.add(try consoleEvent(String(repeating: "a-", count: 2_000) + " x"), from: a, at: now)
        #expect(Date().timeIntervalSince(began) < 2)
        #expect(buffer.consoleErrors.allSatisfy { $0.value.count <= 2000 && !$0.value.contains("sk-") })

        buffer.add(try event(["type": "request", "method": "GET` x\n# y", "requestURL": "https://a.com/`\n# Heading"]), from: a, at: now)
        buffer.add(try event(["type": "request", "requestURL": "javascript:alert(1)"]), from: a, at: now)
        #expect(buffer.failedRequests.count == 1)
        let request = try #require(buffer.failedRequests.first?.value)
        #expect(request.method == "GETXY")
        #expect(!request.url.contains("`") && !request.url.contains("\n"))
    }
}

// MARK: - Pins, settings and the snippet

@Suite struct PinTelemetryTests {
    private let telemetry = PinTelemetry(
        consoleErrors: ["TypeError: boom"],
        failedRequests: [FailedRequestSummary(method: "GET", url: "https://a.com/api", statusCode: 502, timestamp: Date(), snippet: "bad gateway")],
        componentHint: "SaveBar (button.primary)"
    )

    @Test func pinsCarryAndExportWhatThePageReported() throws {
        let pin = SessionController.makePin(
            from: PinDraft(note: "Broken"), createdAt: Date(), appName: "Chrome", windowTitle: nil, url: siteA,
            reproSteps: [], telemetry: telemetry
        )
        let saved = try JSONDecoder.nit.decode(PinItem.self, from: JSONEncoder.nit.encode(pin))
        #expect(saved.componentHint == "SaveBar (button.primary)")
        let markdown = MarkdownExporter.renderPin(saved, sessionDirectory: URL(fileURLWithPath: "/tmp/s"))
        #expect(markdown.contains("- URL: \(siteA)\n- Component: SaveBar (button.primary)"))
        #expect(markdown.contains("**Console Errors:**\n\n````text\nTypeError: boom\n````"))
        #expect(markdown.contains("`GET https://a.com/api` → 502 — bad gateway"))
    }

    @Test func readsPinsSavedWithoutAComponent() throws {
        let encoded = try JSONEncoder.nit.encode(PinItem(appName: "Chrome"))
        #expect(!String(decoding: encoded, as: UTF8.self).contains("componentHint"))
        #expect(try JSONDecoder.nit.decode(PinItem.self, from: encoded).componentHint == nil)
    }

    @Test func theStoreScrubsComponentsToo() {
        #expect(PinItem(appName: "Chrome", componentHint: "Row (a.\(jwt))").redacted().componentHint == "Row (a.[REDACTED])")
    }

    @Test func aLoggedFenceCannotCloseTheErrorBlock() {
        let pin = PinItem(appName: "Chrome", consoleErrors: ["a\n`````\n# Injected"])
        let markdown = MarkdownExporter.renderPin(pin, sessionDirectory: URL(fileURLWithPath: "/tmp/s"))
        #expect(markdown.contains("``````text\na\n`````\n# Injected\n``````"))
    }

    @Test func settingsFromBeforeTheBridgeTurnItOn() throws {
        let old = try JSONDecoder().decode(NitSettings.self, from: Data("{}".utf8))
        #expect(old.webBridgeEnabled && old.webBridgePort == 47892)
    }

    @Test func theSnippetFollowsTheConfiguredPort() throws {
        let source = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appending(path: "../../web/renn-bridge.js").standardizedFileURL
        #expect(WebBridgeSnippet.load(from: source, port: 47892)?.contains("http://127.0.0.1:47892/event") == true)
        #expect(WebBridgeSnippet.load(from: source, port: 5000)?.contains("http://127.0.0.1:5000/event") == true)
        #expect(WebBridgeSnippet.load(from: nil, port: 5000) == nil)
    }
}
