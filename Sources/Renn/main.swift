import Dispatch
import Foundation
import NitKit

// Command-line flags are answered before any AppKit code runs: no Dock icon, no window server connection.
// The top level stays synchronous on purpose. With `await` here, the app would run inside a main-queue job and
// nothing else could ever reach the main actor.
if SessionStartHook.handles(CommandLine.arguments) { SessionStartHook.run(arguments: CommandLine.arguments) }
if MCPServer.handles(CommandLine.arguments) {
    let arguments = CommandLine.arguments
    Task.detached {
        exit(await MCPServer.runCLI(arguments: arguments, store: SessionStore()) ?? 0)
    }
    dispatchMain()
}

NitAppEntry.run()
