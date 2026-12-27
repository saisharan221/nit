import Carbon.HIToolbox
import Foundation
import Network

/// What the web bridge adds to a pin.
struct PinTelemetry: Equatable, Sendable {
    var consoleErrors: [String] = []
    var failedRequests: [FailedRequestSummary] = []
    var componentHint: String?
}

// MARK: - Listener

/// Receives errors and clicks from `web/pinpoint-bridge.js` over HTTP. Bound to 127.0.0.1, so nothing outside this Mac
/// can reach it. Holds no socket and no data until `start`, and drops both on `stop`.
///
/// Any page in the browser can call it, so a request is untrusted: capped in size and time, scrubbed before it is kept,
/// and filed under the `Origin` the browser vouches for rather than the page address it claims.
final class TelemetryBridge: @unchecked Sendable {
    static let maxRequestBytes = 64 * 1024
    private static let maxConnections = 32
    /// For the whole request, so sending a byte at a time doesn't hold a connection open.
    private static let requestTimeout: TimeInterval = 2

    /// Everything below is only touched on this queue.
    private let queue = DispatchQueue(label: "com.pinpoint.web-bridge", qos: .userInitiated)
    private let isSecureInput: @Sendable () -> Bool
    private var listener: NWListener?
    private var requestedPort: UInt16?
    private var connections: [ObjectIdentifier: NWConnection] = [:]
    private var buffer = TelemetryBuffer()

    init(isSecureInput: @escaping @Sendable () -> Bool = { IsSecureEventInputEnabled() }) {
        self.isSecureInput = isSecureInput
    }

    deinit {
        listener?.cancel()
        connections.values.forEach { $0.cancel() }
    }

    /// Does nothing if it already listens on `port`; port 0 picks a free one.
    /// - Parameter onResult: Called once with the port in use, or why it couldn't listen. Not called if stopped first.
    func start(port: UInt16, onResult: @escaping @Sendable (Result<UInt16, any Error>) -> Void) {
        queue.async { self.listen(on: port, onResult: onResult) }
    }

    func stop() {
        queue.async { self.close() }
    }

    /// What was received in the couple of minutes up to `pinTime`, and nothing later.
    func snapshot(before pinTime: Date) async -> TelemetryBuffer {
        await withCheckedContinuation { continuation in
            queue.async { continuation.resume(returning: self.buffer.entries(before: pinTime)) }
        }
    }

    private func listen(on port: UInt16, onResult: @escaping @Sendable (Result<UInt16, any Error>) -> Void) {
        guard requestedPort != port else { return }
        close()
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: NWEndpoint.Port(rawValue: port) ?? .any)
        // Otherwise a session started right after another ended is refused while its old connections time out.
        parameters.allowLocalEndpointReuse = true
        do {
            let listener = try NWListener(using: parameters)
            listener.stateUpdateHandler = { [weak self, weak listener] state in
                guard let self, let listener, listener === self.listener else { return }
                switch state {
                case .ready:
                    onResult(.success(listener.port?.rawValue ?? port))
                case .failed(let error), .waiting(let error):
                    close()
                    onResult(.failure(PinpointError.webBridgeFailed(port: port, reason: error.localizedDescription)))
                default: break
                }
            }
            listener.newConnectionHandler = { [weak self] in self?.accept($0) }
            self.listener = listener
            requestedPort = port
            listener.start(queue: queue)
        } catch {
            onResult(.failure(PinpointError.webBridgeFailed(port: port, reason: error.localizedDescription)))
        }
    }

    private func close() {
        listener?.cancel()
        listener = nil
        requestedPort = nil
        connections.values.forEach { $0.cancel() }
        connections.removeAll()
        buffer = TelemetryBuffer()
    }

    // MARK: Connections

    private func accept(_ connection: NWConnection) {
        guard listener != nil, connections.count < Self.maxConnections else { return connection.cancel() }
        connections[ObjectIdentifier(connection)] = connection
        connection.stateUpdateHandler = { [weak self, weak connection] state in
            guard let self, let connection else { return }
            switch state {
            case .failed, .cancelled: drop(connection)
            default: break
            }
        }
        connection.start(queue: queue)
        queue.asyncAfter(deadline: .now() + Self.requestTimeout) { [weak self, weak connection] in
            if let connection { self?.drop(connection) }
        }
        receive(on: connection, after: Data())
    }

    private func drop(_ connection: NWConnection) {
        guard connections.removeValue(forKey: ObjectIdentifier(connection)) != nil else { return }
        connection.cancel()
    }

    private func receive(on connection: NWConnection, after received: Data) {
        // One byte over the limit is enough to know it is too big.
        let room = Self.maxRequestBytes + 1 - received.count
        connection.receive(minimumIncompleteLength: 1, maximumLength: room) { [weak self, weak connection] data, _, isComplete, error in
            // Nothing that arrives after `stop` counts.
            guard let self, let connection, connections[ObjectIdentifier(connection)] != nil else { return }
            let received = received + (data ?? Data())
            switch HTTPRequest.parse(received, limit: Self.maxRequestBytes) {
            case .complete(let request): respond(respond(to: request), on: connection)
            case .rejected(let status): respond(HTTPResponse(status: status), on: connection)
            case .incomplete where isComplete || error != nil: drop(connection)
            case .incomplete: receive(on: connection, after: received)
            }
        }
    }

    private func respond(_ response: HTTPResponse, on connection: NWConnection) {
        connection.send(content: response.data, contentContext: .finalMessage, completion: .contentProcessed { [weak self, weak connection] _ in
            if let connection { self?.drop(connection) }
        })
    }

    private func respond(to request: HTTPRequest) -> HTTPResponse {
        let origin = request.headers["origin"]
        func response(_ status: Int, json: String? = nil) -> HTTPResponse {
            HTTPResponse(status: status, origin: origin, json: json)
        }
        switch (request.method, request.path) {
        case ("OPTIONS", "/event"), ("OPTIONS", "/health"): return response(204)
        case ("GET", "/health"): return response(200, json: #"{"ok":true,"recording":true}"#)
        case ("POST", "/event"):
            // Checked before parsing: what a page reports while a password is typed is never looked at.
            guard !isSecureInput() else { return response(204) }
            guard let event = try? JSONDecoder().decode(TelemetryEvent.self, from: request.body) else { return response(400) }
            // Without an Origin it isn't a web page but a program on this Mac, which has to say which page it means. An
            // opaque one, as in a sandboxed frame, belongs to no page a pin could match.
            guard let site = WebSite(origin ?? event.url ?? "") else { return response(origin == nil ? 400 : 403) }
            buffer.add(event, from: site, at: Date())
            return response(204)
        case (_, "/event"), (_, "/health"): return response(405)
        default: return response(404)
        }
    }
}

// MARK: - Events

/// One report from the page. Which fields matter depends on `type`.
struct TelemetryEvent: Decodable, Sendable {
    enum Kind: String, Decodable, Sendable { case console, request, element }

    let type: Kind
    /// The page it happened on.
    var url: String?
    /// For `console`.
    var message: String?
    /// For `request`.
    var method: String?
    var requestURL: String?
    var status: Int?
    var snippet: String?
    /// For `element`.
    var component: String?
    var selector: String?
}

/// The host and any unusual port of a web page. Schemes are ignored because address bars hide them.
struct WebSite: Hashable, Sendable {
    let host: String
    let port: Int?

    init?(_ url: String) {
        guard let components = URLComponents(string: url),
              let scheme = components.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = components.host?.lowercased(), !host.isEmpty
        else { return nil }
        self.host = host
        port = components.port == (scheme == "http" ? 80 : 443) ? nil : components.port
    }
}

/// The last couple of minutes of page errors, scrubbed on the way in and capped by count, length and age.
struct TelemetryBuffer: Sendable {
    static let maxConsoleErrors = 50
    static let maxFailedRequests = 50
    static let maxElementHints = 30
    static let lifetime: TimeInterval = 120
    /// How far back a pin whose address is unknown looks for the page that was in use.
    private static let activePageWindow: TimeInterval = 30
    private static let hintWindow: TimeInterval = 15
    private static let maxPerPin = 8

    struct Entry<Value: Sendable>: Sendable {
        let value: Value
        let site: WebSite
        let date: Date
    }

    private(set) var consoleErrors: [Entry<String>] = []
    private(set) var failedRequests: [Entry<FailedRequestSummary>] = []
    private(set) var elementHints: [Entry<String>] = []

    var isEmpty: Bool { consoleErrors.isEmpty && failedRequests.isEmpty && elementHints.isEmpty }

    mutating func add(_ event: TelemetryEvent, from site: WebSite, at date: Date) {
        expire(at: date)
        switch event.type {
        case .console:
            guard let message = Self.scrubbed(event.message, limit: 2000) else { return }
            Self.append(Entry(value: message, site: site, date: date), to: &consoleErrors, limit: Self.maxConsoleErrors)
        case .request:
            guard let url = Self.scrubbedURL(event.requestURL) else { return }
            let method = (event.method ?? "GET").uppercased().filter { $0.isASCII && $0.isLetter }.prefix(10)
            let request = FailedRequestSummary(
                method: method.isEmpty ? "GET" : String(method),
                url: url,
                statusCode: event.status.flatMap { 100...599 ~= $0 ? $0 : nil },
                timestamp: date,
                snippet: Self.scrubbed(event.snippet, limit: 300)
            )
            Self.append(Entry(value: request, site: site, date: date), to: &failedRequests, limit: Self.maxFailedRequests)
        case .element:
            let (component, selector) = (Self.scrubbed(event.component, limit: 80), Self.scrubbed(event.selector, limit: 120))
            let hint = switch (component, selector) {
            case (let component?, let selector?): "\(component) (\(selector))"
            default: component ?? selector
            }
            guard let hint else { return }
            Self.append(Entry(value: hint, site: site, date: date), to: &elementHints, limit: Self.maxElementHints)
        }
    }

    mutating func expire(at date: Date) {
        let cutoff = date.addingTimeInterval(-Self.lifetime)
        consoleErrors.removeAll { $0.date < cutoff }
        failedRequests.removeAll { $0.date < cutoff }
        elementHints.removeAll { $0.date < cutoff }
    }

    /// Only what had arrived by `date`, so nothing that happens while a pin is captured counts toward it.
    func entries(before date: Date) -> TelemetryBuffer {
        var past = self
        past.expire(at: date)
        past.consoleErrors.removeAll { $0.date > date }
        past.failedRequests.removeAll { $0.date > date }
        past.elementHints.removeAll { $0.date > date }
        return past
    }

    /// What belongs to a pin made on `page` at `date`: only earlier reports from the same site. If the address couldn't
    /// be read, those from the last page heard from just before the pin.
    func telemetry(forPage page: String?, at date: Date) -> PinTelemetry {
        let past = entries(before: date)
        var earliest = Date.distantPast
        let site: WebSite
        if let page {
            guard let pageSite = WebSite(page) else { return PinTelemetry() }
            site = pageSite
        } else {
            earliest = date.addingTimeInterval(-Self.activePageWindow)
            let latest = [
                past.consoleErrors.last.map { ($0.site, $0.date) },
                past.failedRequests.last.map { ($0.site, $0.date) },
                past.elementHints.last.map { ($0.site, $0.date) },
            ]
                .compactMap(\.self).max { $0.1 < $1.1 }
            guard let latest, latest.1 >= earliest else { return PinTelemetry() }
            site = latest.0
        }
        func matching<Value>(_ entries: [Entry<Value>], since earliest: Date) -> [Value] {
            entries.filter { $0.site == site && $0.date >= earliest }.map(\.value)
        }
        var seen: Set<String> = []
        let newestErrors = matching(past.consoleErrors, since: earliest).reversed().filter { seen.insert($0).inserted }
        return PinTelemetry(
            consoleErrors: newestErrors.prefix(Self.maxPerPin).reversed(),
            failedRequests: matching(past.failedRequests, since: earliest).suffix(Self.maxPerPin),
            componentHint: matching(past.elementHints, since: date.addingTimeInterval(-Self.hintWindow)).last
        )
    }

    private static func append<Value>(_ entry: Entry<Value>, to entries: inout [Entry<Value>], limit: Int) {
        entries.append(entry)
        if entries.count > limit { entries.removeFirst(entries.count - limit) }
    }

    // MARK: Scrubbing

    /// Redacted, then cut to `limit`. Very long text is cut once before that too, since redaction gets slow, but only
    /// between words, so half a secret can't slip through unrecognized.
    private static func scrubbed(_ text: String?, limit: Int) -> String? {
        guard var text else { return nil }
        let roughLimit = 4096
        if text.utf8.count > roughLimit {
            let start = text.prefix(roughLimit)
            text = String(start[..<(start.lastIndex(where: \.isWhitespace) ?? start.startIndex)])
        }
        let clean = SecretRedactor.redact(text).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return nil }
        return clean.count > limit ? clean.prefix(limit - 1) + "…" : clean
    }

    /// Nil unless it is a web address. One that is still very long loses its query instead of being cut inside it.
    private static func scrubbedURL(_ url: String?) -> String? {
        guard var url, WebSite(url) != nil else { return nil }
        if url.utf8.count > 2000 { url = String(url.prefix { $0 != "?" && $0 != "#" }) }
        guard url.utf8.count <= 2000 else { return nil }
        return SecretRedactor.sanitizeURL(url).filter { !$0.isWhitespace && $0 != "`" }
    }
}

// MARK: - HTTP

/// Just enough HTTP/1.1 for one small request per connection.
struct HTTPRequest: Sendable {
    let method: String
    /// Without the query.
    let path: String
    /// Names are lowercase.
    let headers: [String: String]
    let body: Data

    enum Parsed: Sendable {
        case incomplete
        case complete(HTTPRequest)
        /// The status to answer with.
        case rejected(Int)
    }

    /// - Parameter limit: Bytes allowed for the headers and body together.
    static func parse(_ data: Data, limit: Int) -> Parsed {
        guard let headerEnd = data.range(of: Data("\r\n\r\n".utf8)) else {
            return data.count > limit ? .rejected(413) : .incomplete
        }
        guard let head = String(data: data[..<headerEnd.lowerBound], encoding: .utf8) else { return .rejected(400) }
        var lines = head.components(separatedBy: "\r\n")
        let requestLine = lines.removeFirst().split(separator: " ", omittingEmptySubsequences: false)
        guard requestLine.count == 3, requestLine[2].hasPrefix("HTTP/1.") else { return .rejected(400) }

        var headers: [String: String] = [:]
        for line in lines {
            guard let colon = line.firstIndex(of: ":") else { return .rejected(400) }
            let name = line[..<colon].lowercased()
            // Two lengths or two origins would leave it open which one counts.
            guard headers.updateValue(line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces), forKey: name) == nil
                || !["content-length", "origin"].contains(name)
            else { return .rejected(400) }
        }
        guard headers["transfer-encoding"] == nil else { return .rejected(411) }

        var length = 0
        if let declared = headers["content-length"] {
            guard !declared.isEmpty, declared.utf8.allSatisfy({ (UInt8(ascii: "0")...UInt8(ascii: "9")).contains($0) }) else {
                return .rejected(400)
            }
            // All digits, so nil only means it is too big for an Int.
            length = Int(declared) ?? .max
        }
        let headerLength = data.distance(from: data.startIndex, to: headerEnd.upperBound)
        guard headerLength <= limit, length <= limit - headerLength else { return .rejected(413) }
        guard data.count >= headerLength + length else { return .incomplete }
        return .complete(HTTPRequest(
            method: String(requestLine[0]),
            path: String(requestLine[1].prefix { $0 != "?" }),
            headers: headers,
            body: Data(data[headerEnd.upperBound...].prefix(length))
        ))
    }
}

struct HTTPResponse: Sendable {
    let status: Int
    var origin: String?
    var json: String?

    /// Every response carries the CORS headers, errors included, or the browser hides the status from the page.
    /// `Access-Control-Allow-Private-Network` lets an https page call 127.0.0.1 in Chromium.
    var data: Data {
        let body = json ?? ""
        let reason = [
            200: "OK", 204: "No Content", 400: "Bad Request", 403: "Forbidden", 404: "Not Found",
            405: "Method Not Allowed", 411: "Length Required", 413: "Content Too Large",
        ][status] ?? "Error"
        var lines = [
            "HTTP/1.1 \(status) \(reason)",
            "Access-Control-Allow-Origin: \(allowedOrigin)",
            "Vary: Origin",
            "Access-Control-Allow-Methods: GET, POST, OPTIONS",
            "Access-Control-Allow-Headers: Content-Type",
            "Access-Control-Allow-Private-Network: true",
            "Access-Control-Max-Age: 600",
            "Cache-Control: no-store",
            "Connection: close",
        ]
        if json != nil { lines.append("Content-Type: application/json") }
        if status != 204 { lines.append("Content-Length: \(body.utf8.count)") }
        return Data((lines.joined(separator: "\r\n") + "\r\n\r\n" + body).utf8)
    }

    /// Echoed only when it is a plain web origin, so a crafted header can't add lines of its own to the response.
    private var allowedOrigin: String {
        guard let origin, WebSite(origin) != nil, origin.utf8.allSatisfy({ (0x21...0x7E).contains($0) }) else { return "*" }
        return origin
    }
}
