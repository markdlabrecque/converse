import Foundation
import XCTest
@testable import ConverseServer

/// The phone identifier the tests connect with.
let testPhone = "6f1c2d3e-4b5a-4c6d-8e7f-0123456789ab"

extension XCTestCase {
    /// An empty history directory, removed when the test ends.
    func temporaryHistoryDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("converse-history-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return directory
    }

    func temporaryHistory(maxBytes: Int = HistoryConfig.defaultMaxBytes) throws -> HistoryStore {
        HistoryStore(config: HistoryConfig(directory: try temporaryHistoryDirectory(), maxBytes: maxBytes))
    }
}
