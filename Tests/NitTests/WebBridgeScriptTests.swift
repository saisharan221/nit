import Foundation
import JavaScriptCore
import Testing
@testable import NitKit

/// Just enough of a browser to run the real `web/renn-bridge.js`. `sent` holds what reached Renn; `nextFetch`
/// is what the page's own requests get.
private let browser = """
var window = globalThis, sent = [], pageFetches = [], nativeErrors = [], listeners = {}, clock = 0;
var nextFetch = () => Promise.resolve(new Response(200, 'OK'));
var location = { hostname: 'localhost', origin: 'http://localhost:3000', pathname: '/app', search: '' };
var document = { baseURI: 'http://localhost:3000/app' };
var performance = { now: () => clock += 40 };
var console = { error: (...args) => { nativeErrors.push(args); } };
var addEventListener = (type, listener) => { listeners[type] = listener; };
class URL {
  constructor(url, base) { this.href = url.startsWith('/') ? 'http://localhost:3000' + url : url; }
}
class Request { constructor(url, method) { this.url = url; this.method = method; } }
class Element {}
class Response {
  constructor(status, statusText) { this.status = status; this.statusText = statusText; }
  clone() { Response.touched++; throw new Error('cloned'); }
  get body() { Response.touched++; throw new Error('body read'); }
  text() { Response.touched++; throw new Error('text read'); }
}
Response.touched = 0;
var fetch = (input, init) => {
  if (typeof input === 'string' && /^http:\\/\\/127\\.0\\.0\\.1:\\d+\\/event$/.test(input)) { sent.push({ ...JSON.parse(init.body), to: input }); return Promise.resolve(new Response(204, '')); }
  const method = init ? init.method : undefined;
  pageFetches.push({ input, method });
  return nextFetch();
};
"""

private func page(_ setup: String = "") throws -> JSContext {
    let context = try #require(JSContext())
    context.evaluateScript(browser)
    context.evaluateScript(setup)
    let source = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .appending(path: "../../web/renn-bridge.js").standardizedFileURL
    context.evaluateScript(try String(contentsOf: source, encoding: .utf8))
    try #require(context.exception == nil, "\(context.exception!)")
    return context
}

/// Promise callbacks have run by the time this returns.
@discardableResult
private func run(_ script: String, in context: JSContext) throws -> JSValue {
    let value = try #require(context.evaluateScript(script))
    #expect(context.exception == nil, "\(String(describing: context.exception))")
    return value
}

private func sent(_ context: JSContext) throws -> [[String: Any]] {
    try #require(context.objectForKeyedSubscript("sent").toArray() as? [[String: Any]])
}

@Suite struct WebBridgeScriptTests {
    @Test func failedResponsesAreReportedWithoutTouchingThem() throws {
        let context = try page()
        try run("""
            var original = new Response(500, 'Internal Server Error'), received;
            nextFetch = () => Promise.resolve(original);
            fetch('/api/save', { method: 'POST' }).then((response) => { received = response; });
            """, in: context)
        let event = try #require(try sent(context).first)
        #expect(event["type"] as? String == "request" && event["method"] as? String == "POST")
        #expect(event["requestURL"] as? String == "http://localhost:3000/api/save")
        #expect(event["status"] as? Int == 500)
        #expect(event["snippet"] as? String == "Internal Server Error, 40 ms")
        #expect(try run("received === original && Response.touched === 0", in: context).toBool())
    }

    @Test func networkFailuresAreReportedAndRethrownButAbortsAreNot() throws {
        let context = try page()
        try run("""
            var failure = new TypeError('Failed to fetch'), caught = [], reads = 0;
            var abort = new Error('stop'); abort.name = 'AbortError';
            var reason = { get name() { reads++; return 'x'; }, get message() { reads++; return 'x'; } };
            for (const error of [failure, abort, reason]) {
              nextFetch = () => Promise.reject(error);
              fetch(new Request('https://api.example.com/x', 'PUT')).catch((e) => { caught.push(e); });
            }
            """, in: context)
        let events = try sent(context)
        #expect(events.count == 1)
        #expect(events[0]["method"] as? String == "PUT" && events[0]["status"] == nil)
        #expect((events[0]["snippet"] as? String)?.hasPrefix("TypeError: Failed to fetch, ") == true)
        #expect(try run("caught.length === 3 && caught[0] === failure && caught[2] === reason && reads === 0", in: context).toBool())
    }

    /// The bridge once read `method` again for its report, so the page's getter ran twice.
    @Test func optionsBehindGettersAreReadOnlyByFetch() throws {
        let context = try page()
        try run("""
            var reads = 0, conversions = 0;
            nextFetch = () => Promise.resolve(new Response(404, ''));
            fetch('/own', { get method() { return ++reads === 1 ? 'DELETE' : 'GET'; } });
            class Options { get method() { reads++; return 'PATCH'; } }
            fetch('/inherited', new Options());
            fetch({ toString() { conversions++; return '/object'; } });
            """, in: context)
        #expect(try run("reads === 2 && conversions === 0", in: context).toBool())
        #expect(try run("pageFetches[0].method === 'DELETE' && pageFetches[1].method === 'PATCH'", in: context).toBool())
        #expect(try sent(context).map { $0["method"] as? String } == ["UNKNOWN", "UNKNOWN"])
    }

    @Test func consoleErrorsNeverRunThePagesOwnCode() throws {
        let context = try page()
        try run("""
            var runs = 0;
            var hostile = {
              get secret() { runs++; return 'hunter2'; }, toJSON() { runs++; return 'hunter2'; }, toString() { runs++; return 'hunter2'; },
            };
            console.error('Save failed: %s after %d tries', new TypeError('x is undefined'), 3, hostile, [hostile], () => {}, null, undefined, true);
            """, in: context)
        let events = try sent(context)
        #expect(events.count == 1)
        #expect(events[0]["message"] as? String
            == "Save failed: TypeError: x is undefined after 3 tries [Object] [Object] [Object] null undefined true")
        #expect(try run("runs === 0 && nativeErrors.length === 1 && nativeErrors[0][3] === hostile", in: context).toBool())
    }

    /// What the browser extension sets. A site's own ?renn=1 can't be involved: this one has no localStorage.
    @Test func theExtensionTurnsTheBridgeOnAndOffAndPicksThePort() throws {
        let live = "location = { hostname: 'app.example.com', origin: 'https://app.example.com', pathname: '/', search: '' };"
        let untouched = try page(live)
        try run("console.error('one')", in: untouched)
        #expect(try sent(untouched).isEmpty)

        let context = try page(live + "window.__rennBridgeForce = true;")
        try run("console.error('one')", in: context)
        try run("window.__rennBridgePort = 5000; console.error('two')", in: context)
        try run("window.__rennBridgeForce = false; console.error('three')", in: context)
        #expect(try sent(context).map { $0["message"] as? String } == ["one", "two"])
        #expect(try sent(context).map { $0["to"] as? String } == ["http://127.0.0.1:47892/event", "http://127.0.0.1:5000/event"])
        #expect(try run("nativeErrors.length === 3", in: context).toBool())
    }
}
