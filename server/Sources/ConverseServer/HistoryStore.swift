import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif
import Vapor

/// `CONVERSE_HISTORY_DIR` (required, an existing writable directory) and
/// `CONVERSE_HISTORY_MAX_BYTES` (optional, the cap on stored message text in UTF-8 bytes).
struct HistoryConfig: Sendable {
    static let defaultMaxBytes = 1_048_576
    static let allowedMaxBytes = 65_536...16_777_216

    let directory: URL
    let maxBytes: Int

    init(environment: [String: String]) throws {
        let path = environment["CONVERSE_HISTORY_DIR"]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !path.isEmpty else {
            throw Abort(.internalServerError, reason: "CONVERSE_HISTORY_DIR must be set to a writable directory")
        }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory), isDirectory.boolValue else {
            throw Abort(.internalServerError, reason: "CONVERSE_HISTORY_DIR \(path) is not a directory")
        }
        let directory = URL(fileURLWithPath: path, isDirectory: true)
        // Prove writability the way the store writes: create a file, then remove it.
        let probe = directory.appendingPathComponent(".write-probe-\(UUID().uuidString)").path
        let fd = open(probe, O_WRONLY | O_CREAT | O_EXCL, 0o600)
        guard fd >= 0 else {
            throw Abort(.internalServerError, reason: "CONVERSE_HISTORY_DIR \(path) is not writable")
        }
        close(fd)
        guard unlink(probe) == 0 else {
            throw Abort(.internalServerError, reason: "CONVERSE_HISTORY_DIR \(path) does not allow removing files")
        }
        self.directory = directory
        if let value = environment["CONVERSE_HISTORY_MAX_BYTES"] {
            guard let bytes = Int(value), Self.allowedMaxBytes.contains(bytes) else {
                throw Abort(.internalServerError, reason: "CONVERSE_HISTORY_MAX_BYTES must be an integer from 65536 to 16777216")
            }
            maxBytes = bytes
        } else {
            maxBytes = Self.defaultMaxBytes
        }
    }

    init(directory: URL, maxBytes: Int = defaultMaxBytes) {
        self.directory = directory
        self.maxBytes = maxBytes
    }
}

/// Errors carry sizes and file-level reasons only, never message text, so they are safe to log.
enum HistoryError: Error, CustomStringConvertible {
    case full(bytes: Int, messages: Int)
    case unreadable(String)
    case writeFailed(String)

    var description: String {
        switch self {
        case .full(let bytes, let messages): return "history full: \(bytes) bytes in \(messages) messages"
        case .unreadable(let reason): return "history file unreadable: \(reason)"
        case .writeFailed(let reason): return "history file write failed: \(reason)"
        }
    }
}

/// One JSON file per phone in the history directory, named `<lowercased UUID>.json` and holding
/// `[{"role": "user"|"assistant", "content": "..."}]`. Every call re-reads the file, so a
/// `delete-history` run from another process takes effect at the next turn.
///
/// The store also records which connection currently owns each phone: a newer connection for the
/// same phone takes over, and only the owner may append. One lock guards both.
final class HistoryStore: @unchecked Sendable {
    let directory: URL
    let maxBytes: Int
    private let lock = NSLock()
    private var owners: [String: AnyObject] = [:]

    private func locked<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }

    private struct Stored: Codable {
        var role: String
        var content: String
    }

    init(config: HistoryConfig) {
        directory = config.directory
        maxBytes = config.maxBytes
    }

    /// Lowercased UUID text, or nil if `phone` is not a UUID.
    static func phoneKey(_ phone: String) -> String? {
        UUID(uuidString: phone).map { $0.uuidString.lowercased() }
    }

    static func bytes(_ messages: [ChatMessage]) -> Int {
        messages.reduce(0) { $0 + $1.content.utf8.count }
    }

    private func file(_ phone: String) -> URL {
        directory.appendingPathComponent("\(phone).json")
    }

    // MARK: Ownership

    /// Makes `owner` the connection for `phone` and returns the owner it replaced, if any.
    @discardableResult
    func claim(phone: String, owner: AnyObject) -> AnyObject? {
        locked {
            let previous = owners[phone]
            owners[phone] = owner
            return previous === owner ? nil : previous
        }
    }

    /// Releases `phone` only if `owner` still holds it.
    func release(phone: String, owner: AnyObject) {
        locked {
            if owners[phone] === owner { owners[phone] = nil }
        }
    }

    func owns(phone: String, owner: AnyObject) -> Bool {
        locked { owners[phone] === owner }
    }

    // MARK: Messages

    func load(phone: String) throws -> [ChatMessage] {
        try locked { try read(phone) }
    }

    /// Whether the stored text plus `adding` bytes stays within the cap, with the stored size.
    func fits(phone: String, adding: Int) throws -> (fits: Bool, bytes: Int, count: Int) {
        let stored = try load(phone: phone)
        let bytes = Self.bytes(stored)
        return (bytes + adding <= maxBytes, bytes, stored.count)
    }

    /// Appends a whole turn.
    @discardableResult
    func append(phone: String, user: String, reply: String, owner: AnyObject? = nil) throws -> Bool {
        try append(phone: phone, messages: [.init(role: .user, content: user), .init(role: .assistant, content: reply)], owner: owner)
    }

    /// Appends `added` together, such as a single assistant message for heard news. Re-reads the
    /// file, checks the cap and replaces the file atomically. Returns false, storing nothing, if
    /// `owner` no longer holds `phone`.
    @discardableResult
    func append(phone: String, messages added: [ChatMessage], owner: AnyObject? = nil) throws -> Bool {
        try locked {
            if let owner, owners[phone] !== owner { return false }
            var messages = try read(phone)
            let bytes = Self.bytes(messages)
            guard bytes + Self.bytes(added) <= maxBytes else {
                throw HistoryError.full(bytes: bytes, messages: messages.count)
            }
            messages += added
            try write(messages, to: phone)
            return true
        }
    }

    /// Deletes every history file and returns how many it removed.
    func deleteAll() throws -> Int {
        try locked {
            let names = try FileManager.default.contentsOfDirectory(atPath: directory.path)
            var removed = 0
            for name in names where name.hasSuffix(".json") {
                guard Self.phoneKey(String(name.dropLast(5))) != nil else { continue }
                try FileManager.default.removeItem(at: directory.appendingPathComponent(name))
                removed += 1
            }
            return removed
        }
    }

    // Callers hold the lock.
    private func read(_ phone: String) throws -> [ChatMessage] {
        let data: Data
        do {
            data = try Data(contentsOf: file(phone))
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return []
        } catch {
            throw HistoryError.unreadable("\(type(of: error))")
        }
        guard let stored = try? JSONDecoder().decode([Stored].self, from: data) else {
            throw HistoryError.unreadable("not a message list")
        }
        return try stored.map {
            guard let role = ChatMessage.Role(rawValue: $0.role), role != .system else {
                throw HistoryError.unreadable("unknown role")
            }
            return ChatMessage(role: role, content: $0.content)
        }
    }

    private func write(_ messages: [ChatMessage], to phone: String) throws {
        let data = try JSONEncoder().encode(messages.map { Stored(role: $0.role.rawValue, content: $0.content) })
        let target = file(phone).path
        let temporary = directory.appendingPathComponent(".\(phone).\(UUID().uuidString).tmp").path
        let fd = open(temporary, O_WRONLY | O_CREAT | O_EXCL, 0o600)
        guard fd >= 0 else { throw HistoryError.writeFailed("open errno \(errno)") }
        var failure: String?
        data.withUnsafeBytes { buffer in
            var offset = 0
            while offset < buffer.count {
                let written = posixWrite(fd, buffer.baseAddress! + offset, buffer.count - offset)
                if written < 0 {
                    if errno == EINTR { continue }
                    failure = "write errno \(errno)"
                    return
                }
                offset += written
            }
        }
        if failure == nil, fsync(fd) != 0 { failure = "fsync errno \(errno)" }
        close(fd)
        if failure == nil, rename(temporary, target) != 0 { failure = "rename errno \(errno)" }
        if let failure {
            unlink(temporary)
            throw HistoryError.writeFailed(failure)
        }
    }
}

// `write` is shadowed by the method above; call the C function explicitly.
private func posixWrite(_ fd: Int32, _ buffer: UnsafeRawPointer, _ count: Int) -> Int {
    #if canImport(Darwin)
    return Darwin.write(fd, buffer, count)
    #else
    return Glibc.write(fd, buffer, count)
    #endif
}
