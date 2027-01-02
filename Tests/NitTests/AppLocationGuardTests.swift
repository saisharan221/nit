import Foundation
import Testing
@testable import NitKit

@Suite struct AppLocationGuardTests {
    private static let home = URL(filePath: "/Users/someone", directoryHint: .isDirectory)

    private func location(_ path: String, isReadOnly: Bool = false) -> AppLocationGuard.TemporaryLocation? {
        AppLocationGuard.temporaryLocation(
            of: URL(filePath: path, directoryHint: .isDirectory), homeURL: Self.home, isReadOnly: { _ in isReadOnly }
        )
    }

    @Test(arguments: ["/Volumes/Renn/Renn.app", "/Volumes/Renn 1/Renn.app"])
    func aDiskImageIsTemporary(path: String) {
        #expect(location(path, isReadOnly: true) == .diskImage)
    }

    @Test func anExternalDiskIsNot() {
        #expect(location("/Volumes/Work/Applications/Renn.app") == nil)
    }

    @Test(arguments: [
        "/private/var/folders/ab/c0/T/AppTranslocation/6E0F5C1A-0000-4000-8000-000000000000/d/Renn.app",
        "/var/folders/ab/c0/T/AppTranslocation/6E0F5C1A-0000-4000-8000-000000000000/d/Renn.app",
    ])
    func aTranslocatedAppIsTemporary(path: String) {
        #expect(location(path, isReadOnly: true) == .translocated)
    }

    @Test(arguments: ["/Users/someone/Downloads/Renn.app", "/Users/someone/Downloads/Renn 0.2/Renn.app"])
    func downloadsIsTemporary(path: String) {
        #expect(location(path) == .downloads)
    }

    @Test(arguments: [
        "/Applications/Renn.app",
        "/Applications/Utilities/Renn.app",
        "/Users/someone/Applications/Renn.app",
        "/Users/someone/Desktop/Renn.app",
        "/Users/someone/Tools/Renn.app",
        "/Users/someone/Downloads2/Renn.app",
        "/Users/another/Downloads/Renn.app",
        "/opt/Renn.app",
    ])
    func whereTheUserKeepsItIsNot(path: String) {
        #expect(location(path) == nil)
    }

    /// Even where a download would count.
    @Test(arguments: [
        "/Users/someone/Projects/renn/.build/arm64-apple-macosx/debug/Renn.app",
        "/Users/someone/Downloads/renn/.build/release/Renn.app",
        "/Users/someone/Downloads/renn/.build-ci/release/Renn.app",
        "/Users/someone/Library/Developer/Xcode/DerivedData/Renn-abc/Build/Products/Debug/Renn.app",
        "/Volumes/Work/renn/.build/release/Renn.app",
    ])
    func aDevelopmentBuildIsNot(path: String) {
        #expect(location(path, isReadOnly: true) == nil)
    }

    /// `swift run` and `swift test` have no app bundle at all.
    @Test func neitherIsWhatIsNoApp() {
        #expect(location("/Users/someone/Downloads") == nil)
        #expect(AppLocationGuard.temporaryLocation() == nil)
    }

    @Test func aVolumeThatCanBeWrittenToIsNoDiskImage() {
        #expect(!AppLocationGuard.isOnReadOnlyVolume(FileManager.default.temporaryDirectory))
        #expect(!AppLocationGuard.isOnReadOnlyVolume(URL(filePath: "/Volumes/\(UUID().uuidString)/Renn.app")))
    }

    /// What AI apps were pointed at before the move, which is often gone by then.
    @Test(arguments: [
        ("/Volumes/\(UUID().uuidString)/Renn.app/Contents/MacOS/Renn", true),
        ("/private/var/folders/a/T/AppTranslocation/B-C/d/Renn.app/Contents/MacOS/Renn", true),
        ("/Users/someone/Downloads/Renn.app/Contents/MacOS/Renn", true),
        ("/Users/someone/Downloads/unpacked/Renn.app/Contents/MacOS/Renn", true),
        ("/Users/else/Downloads/Renn.app/Contents/MacOS/Renn", false),
        ("/Users/someone/Downloads/NotRenn.app/Contents/MacOS/Renn", false),
        ("/Users/someone/Downloads/Renn", false),
        ("/Volumes/../opt/Renn.app/Contents/MacOS/Renn", false),
        ("/Applications/Renn.app/Contents/MacOS/Renn", false),
        ("/old/Renn.app/Contents/MacOS/Renn", false),
    ])
    func knowsRennInATemporaryPlace(executable: String, isTemporary: Bool) {
        #expect(AppLocationGuard.isTemporaryRenn(executable, homeURL: Self.home) == isTemporary)
    }

    // MARK: Installing

    private func withFolder(isolation: isolated (any Actor)? = #isolation, _ body: (URL) async throws -> Void) async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "renn-location-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try await body(folder)
    }

    private func makeApp(_ name: String, in folder: URL, version: String) throws -> URL {
        let app = folder.appending(path: name, directoryHint: .isDirectory)
        let binaries = app.appending(path: "Contents/MacOS")
        try FileManager.default.createDirectory(at: binaries, withIntermediateDirectories: true)
        try Data(version.utf8).write(to: binaries.appending(path: "Renn"))
        return app
    }

    private func version(of app: URL) throws -> String {
        try String(contentsOf: app.appending(path: "Contents/MacOS/Renn"), encoding: .utf8)
    }

    @Test func installsWithoutTheQuarantineAndKeepsTheOriginal() async throws {
        try await withFolder { folder in
            let app = try makeApp("Renn.app", in: folder, version: "new")
            let marked = [app, app.appending(path: "Contents/MacOS/Renn")]
            for url in marked { try #require(setxattr(url.path, "com.apple.quarantine", "0083;0;Safari;", 14, 0, 0) == 0) }
            let applications = folder.appending(path: "Applications")
            try FileManager.default.createDirectory(at: applications, withIntermediateDirectories: true)
            let installed = applications.appending(path: "Renn.app")

            try AppLocationGuard.install(app, at: installed)
            #expect(try version(of: installed) == "new")
            for url in [installed, installed.appending(path: "Contents/MacOS/Renn")] {
                #expect(getxattr(url.path, "com.apple.quarantine", nil, 0, 0, XATTR_NOFOLLOW) == -1)
            }
            #expect(try version(of: app) == "new")
            #expect(try FileManager.default.contentsOfDirectory(atPath: applications.path) == ["Renn.app"])
        }
    }

    @Test func replacesAnOlderVersion() async throws {
        try await withFolder { folder in
            let app = try makeApp("Renn.app", in: folder, version: "new")
            let old = try makeApp("Applications/Renn.app", in: folder, version: "old")
            try Data().write(to: old.appending(path: "Contents/OnlyInTheOldOne"))

            try AppLocationGuard.install(app, at: old)
            #expect(try version(of: old) == "new")
            #expect(!FileManager.default.fileExists(atPath: old.appending(path: "Contents/OnlyInTheOldOne").path))
            #expect(try FileManager.default.contentsOfDirectory(atPath: folder.appending(path: "Applications").path) == ["Renn.app"])
        }
    }

    @Test func aFailureLeavesWhatWasThere() async throws {
        try await withFolder { folder in
            let app = try makeApp("Renn.app", in: folder, version: "new")
            let old = try makeApp("Applications/Renn.app", in: folder, version: "old")
            let applications = old.deletingLastPathComponent()
            #expect(throws: (any Error).self) { try AppLocationGuard.install(folder.appending(path: "Gone.app"), at: old) }

            try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: applications.path)
            defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: applications.path) }
            #expect(throws: (any Error).self) { try AppLocationGuard.install(app, at: old) }
            #expect(throws: (any Error).self) { try AppLocationGuard.install(app, at: applications.appending(path: "Other.app")) }
            #expect(try version(of: old) == "old")
            #expect(try FileManager.default.contentsOfDirectory(atPath: applications.path) == ["Renn.app"])
        }
    }

    /// It stays open when the user would rather keep their unsaved edits.
    @MainActor @Test(arguments: [true, false])
    func replacesNothingWhileAnotherCopyIsOpen(quits: Bool) async throws {
        try await withFolder { folder in
            let app = try makeApp("Renn.app", in: folder, version: "new")
            let installed = try makeApp("Applications/Renn.app", in: folder, version: "old")
            let other = Process()
            other.executableURL = URL(filePath: "/bin/sleep")
            other.arguments = ["30"]
            try other.run()
            defer { other.terminate() }
            var versionWhenAsked: String?
            var isRefused = false
            do {
                try await AppLocationGuard.move(app, to: installed, closing: [other.processIdentifier], patience: .milliseconds(quits ? 5000 : 200)) { _ in
                    versionWhenAsked = try? version(of: installed)
                    if quits { other.terminate() }
                }
            } catch is AppLocationGuard.OtherCopyOpen { isRefused = true }
            #expect(isRefused != quits && versionWhenAsked == "old")
            #expect(try version(of: installed) == (quits ? "new" : "old"))

            // Trying again works once it is on its way out.
            other.terminate()
            try await AppLocationGuard.move(app, to: installed, closing: [other.processIdentifier]) { _ in }
            #expect(try version(of: installed) == "new")
        }
    }

    @Test func onlyAMarkThatStaysIsAFailure() async throws {
        try await withFolder { folder in
            func makeFile(_ name: String, isMarked: Bool, permissions: Int = 0o644) throws -> URL {
                let file = folder.appending(path: name)
                try Data().write(to: file)
                if isMarked { try #require(setxattr(file.path, "com.apple.quarantine", "0083;0;Safari;", 14, 0, 0) == 0) }
                try FileManager.default.setAttributes([.posixPermissions: permissions], ofItemAtPath: file.path)
                return file
            }
            let marked = try makeFile("marked", isMarked: true)
            try AppLocationGuard.removeQuarantine(from: marked)
            #expect(getxattr(marked.path, "com.apple.quarantine", nil, 0, 0, 0) == -1)
            try AppLocationGuard.removeQuarantine(from: marked)
            try AppLocationGuard.removeQuarantine(from: folder.appending(path: "missing"))
            try AppLocationGuard.removeQuarantine(from: makeFile("read-only", isMarked: false, permissions: 0o444))
            let stuck = try makeFile("stuck", isMarked: true, permissions: 0o444)
            #expect(throws: POSIXError(.EACCES)) { try AppLocationGuard.removeQuarantine(from: stuck) }
        }
    }

    @Test func opensTheInstalledCopyOnlyOnceTheOldOnesAreGone() async throws {
        try await withFolder { folder in
            let opened = folder.appending(path: "It's here.app")
            let running = Process()
            running.executableURL = URL(filePath: "/bin/sleep")
            running.arguments = ["30"]
            try running.run()
            defer { running.terminate() }

            try AppLocationGuard.open(opened, afterExitOf: [running.processIdentifier], with: "/usr/bin/touch")
            try await Task.sleep(for: .milliseconds(400))
            #expect(!FileManager.default.fileExists(atPath: opened.path))
            running.terminate()
            for _ in 0..<500 where !FileManager.default.fileExists(atPath: opened.path) { try await Task.sleep(for: .milliseconds(10)) }
            #expect(FileManager.default.fileExists(atPath: opened.path))
        }
    }

    /// As `NSApplication.terminate` does, which asks the app in a task and waits for its answer in a loop of its own.
    @MainActor @Test func quittingFromATaskLetsTheAppAnswer() async {
        let isAnswered = await withCheckedContinuation { finished in
            SessionController.quit {
                var isAnswered = false
                Task { isAnswered = true }
                let deadline = Date(timeIntervalSinceNow: 1)
                while !isAnswered, Date() < deadline { RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.02)) }
                finished.resume(returning: isAnswered)
            }
        }
        #expect(isAnswered)
    }
}
