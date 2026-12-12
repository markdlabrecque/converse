import Foundation
import Vapor

@main
enum ConverseServer {
    static func main() async throws {
        // Needs only CONVERSE_HISTORY_DIR, so it runs before the agent settings are read.
        if CommandLine.arguments.dropFirst().first == "delete-history" {
            exit(deleteHistory(environment: ProcessInfo.processInfo.environment))
        }
        var environment = try Environment.detect()
        try LoggingSystem.bootstrap(from: &environment)
        let app = try await Application.make(environment)
        do {
            try configure(app)
            try await app.execute()
            try await app.asyncShutdown()
        } catch {
            try? await app.asyncShutdown()
            // A plain one-line message, not a crash trace.
            let message = (error as? Abort)?.reason ?? "\(error)"
            FileHandle.standardError.write(Data("ConverseServer cannot start: \(message)\n".utf8))
            exit(1)
        }
    }

    /// Deletes every stored history file, prints how many, and returns the exit status.
    static func deleteHistory(environment: [String: String]) -> Int32 {
        do {
            let store = HistoryStore(config: try HistoryConfig(environment: environment))
            let removed = try store.deleteAll()
            print("Deleted \(removed) history file\(removed == 1 ? "" : "s") from \(store.directory.path)")
            return 0
        } catch {
            let message = (error as? Abort)?.reason ?? "\(error)"
            FileHandle.standardError.write(Data("ConverseServer cannot delete history: \(message)\n".utf8))
            return 1
        }
    }
}
