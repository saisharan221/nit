import Foundation
import Testing
@testable import NitKit

@Suite struct BrowserExtensionTests {
    private static let web = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .appending(path: "../../web").standardizedFileURL
    private let files = FileManager.default

    /// An installer for a copy of the real extension, so a test can change it like a Renn update would.
    private func withInstaller(_ body: (BrowserExtensionInstaller, URL) throws -> Void) throws {
        let directory = files.temporaryDirectory.appending(path: "renn-extension-\(UUID().uuidString)")
        defer { try? files.removeItem(at: directory) }
        try files.createDirectory(at: directory, withIntermediateDirectories: true)
        let source = directory.appending(path: "RennExtension")
        try files.copyItem(at: Self.web.appending(path: "extension"), to: source)
        try body(BrowserExtensionInstaller(source: source, folder: directory.appending(path: "Support/Renn/Extension")), source)
    }

    private func text(_ url: URL) throws -> String { try String(contentsOf: url, encoding: .utf8) }

    @Test func everythingTheManifestNamesIsStaged() throws {
        try withInstaller { installer, _ in
            try installer.stage()
            let json = try JSONSerialization.jsonObject(with: Data(contentsOf: installer.folder.appending(path: "manifest.json")))
            let manifest = try #require(json as? [String: Any])
            #expect(manifest["manifest_version"] as? Int == 3)
            let icons = try #require(manifest["icons"] as? [String: String])
            #expect(Set(icons.keys) == ["16", "32", "48", "128"])
            let scripts = try #require(manifest["content_scripts"] as? [[String: Any]]).flatMap { $0["js"] as? [String] ?? [] }
            #expect(scripts == ["renn-bridge.js"])
            let worker = try #require((manifest["background"] as? [String: Any])?["service_worker"] as? String)
            let popup = try #require((manifest["action"] as? [String: Any])?["default_popup"] as? String)
            for name in icons.values + scripts + [worker, popup] {
                #expect(files.fileExists(atPath: installer.folder.appending(path: name).path), "\(name)")
            }
        }
    }

    /// Any other site needs a click on Enable.
    @Test func onlyLocalhostIsAllowedFromTheStart() throws {
        let data = try Data(contentsOf: Self.web.appending(path: "extension/manifest.json"))
        let manifest = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        let localhost = ["http://localhost/*", "http://127.0.0.1/*", "http://*.localhost/*"]
        #expect(manifest["host_permissions"] as? [String] == localhost)
        #expect((manifest["content_scripts"] as? [[String: Any]])?.map { $0["matches"] as? [String] } == [localhost])
        #expect(manifest["permissions"] as? [String] == ["activeTab", "scripting", "storage"])
    }

    @Test func theExtensionShipsTheSameBridge() throws {
        let bridge = try text(Self.web.appending(path: "renn-bridge.js"))
        let copy = try text(Self.web.appending(path: "extension/renn-bridge.js"))
        #expect(bridge == copy, "Run: cp web/renn-bridge.js web/extension/")
    }

    @Test func anUpdateReplacesTheFolderAndLeavesNothingElseBehind() throws {
        try withInstaller { installer, source in
            try installer.stage()
            try Data("old".utf8).write(to: installer.folder.appending(path: "removed-in-this-version.js"))
            try Data("new bridge".utf8).write(to: source.appending(path: "renn-bridge.js"))
            installer.updateIfStaged()
            #expect(try text(installer.folder.appending(path: "renn-bridge.js")) == "new bridge")
            #expect(files.contentsEqual(atPath: source.path, andPath: installer.folder.path))
            #expect(try files.contentsOfDirectory(atPath: installer.folder.deletingLastPathComponent().path) == ["Extension"])
        }
    }

    @Test func anUnchangedFolderIsLeftAlone() throws {
        try withInstaller { installer, _ in
            func identity() throws -> Int? { try files.attributesOfItem(atPath: installer.folder.path)[.systemFileNumber] as? Int }
            try installer.stage()
            let before = try identity()
            try installer.stage()
            #expect(try identity() == before)
        }
    }

    @Test func launchingRennDoesNotSetUpTheExtensionByItself() throws {
        try withInstaller { installer, _ in
            installer.updateIfStaged()
            #expect(!files.fileExists(atPath: installer.folder.path))
        }
    }

    @Test func aBuildWithoutTheExtensionSaysSoAndKeepsTheStagedOne() throws {
        try withInstaller { installer, source in
            try installer.stage()
            for missing in [nil, source.appending(path: "nowhere")] {
                let broken = BrowserExtensionInstaller(source: missing, folder: installer.folder)
                #expect(throws: BrowserExtensionInstaller.Missing.self) { try broken.stage() }
            }
            #expect(files.fileExists(atPath: installer.folder.appending(path: "manifest.json").path))
        }
    }
}
