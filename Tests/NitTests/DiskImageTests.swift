import AppKit
import Testing
@testable import NitKit

/// The scripts that build what people download.
@Suite struct DiskImageTests {
    private static let root = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    private func script(_ name: String) throws -> String {
        try String(contentsOf: Self.root.appending(path: "scripts/\(name)"), encoding: .utf8)
    }

    private func run(_ arguments: [String]) async throws -> Int32 {
        let process = Process()
        process.executableURL = URL(filePath: "/usr/bin/env")
        process.arguments = arguments
        process.standardError = FileHandle.nullDevice
        try process.run()
        while process.isRunning { try await Task.sleep(for: .milliseconds(10)) }
        return process.terminationStatus
    }

    @Test(arguments: ["build-app.sh", "build-dmg.sh", "notarize-dmg.sh", "install-local.sh"])
    func isAScriptThatRuns(name: String) async throws {
        let path = Self.root.appending(path: "scripts/\(name)").path
        #expect(FileManager.default.isExecutableFile(atPath: path))
        #expect(try await run(["bash", "-n", path]) == 0)
    }

    /// Scripting Finder needs a desktop session, and hangs on a CI runner without one.
    @Test func packingNeedsNeitherFinderNorCredentials() throws {
        let build = try script("build-dmg.sh")
        #expect(!build.contains("osascript") && !build.contains("DEVELOPER_ID") && !build.contains("codesign"))
        let notarize = try script("notarize-dmg.sh")
        #expect(notarize.contains("./scripts/build-dmg.sh") && !notarize.contains("hdiutil"))
    }

    /// From one source, so the arrow always points from one icon to the other.
    @Test func layoutHasARetinaBackgroundAndBothIcons() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "renn-layout-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        #expect(try await run(["swift", Self.root.appending(path: "scripts/dmg-layout.swift").path, folder.path, "Renn"]) == 0)

        let background = try #require(NSBitmapImageRep(data: Data(contentsOf: folder.appending(path: ".background/background.png"))))
        #expect(background.pixelsWide == 1280 && background.pixelsHigh == 800)
        #expect(background.size == NSSize(width: 640, height: 400))
        let middle = try #require(background.colorAt(x: 100, y: 400)?.usingColorSpace(.sRGB))
        #expect(abs(middle.redComponent - 0xF7 / 255) < 0.01 && abs(middle.blueComponent - 0xF5 / 255) < 0.01)
        let arrow = try #require(background.colorAt(x: 640, y: 390)?.usingColorSpace(.sRGB))
        #expect(arrow.redComponent < 0.8)

        let store = try Data(contentsOf: folder.appending(path: ".DS_Store"))
        #expect(store.count == 8196 && store.prefix(8) == Data([0, 0, 0, 1]) + Data("Bud1".utf8))
        func location(of file: String) throws -> [UInt32] {
            let name = try #require(file.data(using: .utf16BigEndian))
            let record = try #require(store.range(of: name + Data("Ilocblob".utf8)))
            return [4, 8].map { offset in
                store[(record.upperBound + offset)..<(record.upperBound + offset + 4)].reduce(0) { $0 << 8 | UInt32($1) }
            }
        }
        #expect(try location(of: "Renn.app") == [180, 195])
        #expect(try location(of: "Applications") == [460, 195])
        #expect(store.range(of: Data("/.background/background.png".utf8)) != nil)
    }
}
