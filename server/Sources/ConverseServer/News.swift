import Foundation
import NIOCore

/// One `converse.news` item from the adapter's events stream, as protocol/README.md describes it.
/// Only agent news is kept; `source` is always `agent`.
struct NewsItem: Sendable, Equatable {
    var id: String
    var headline: String
    var result: String
    var urgent: Bool

    enum Parsed: Equatable { case item(NewsItem), outside, malformed }

    /// All five fields required; a valid id, a headline of 1 to 80 Unicode scalars and not blank,
    /// a result of at most 16384 UTF-8 bytes, source `agent` or `outside`, urgent a boolean.
    static func parse(_ data: ArraySlice<UInt8>) -> Parsed {
        struct Wire: Decodable { let id, headline, result, source: String; let urgent: Bool }
        guard let wire = try? JSONDecoder().decode(Wire.self, from: Data(data)),
              AgentChoices.validChoiceID(wire.id),
              (1...80).contains(wire.headline.unicodeScalars.count),
              !wire.headline.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              wire.result.utf8.count <= 16_384 else { return .malformed }
        switch wire.source {
        case "agent": return .item(NewsItem(id: wire.id, headline: wire.headline, result: wire.result, urgent: wire.urgent))
        case "outside": return .outside
        default: return .malformed
        }
    }
}

/// The wait before reconnecting to the events stream: 5 s, doubling up to 60 s.
enum NewsBackoff {
    static func next(_ previous: TimeAmount?) -> TimeAmount {
        guard let previous else { return .seconds(5) }
        return min(.nanoseconds(previous.nanoseconds * 2), .seconds(60))
    }
}

/// The news one connection has relayed. At most `maxPending` unheard items; heard items stay
/// available for details, the oldest dropped past `maxPending`.
struct NewsBook {
    static let maxPending = 20
    private var unheard: [NewsItem] = []
    private var heardItems: [NewsItem] = []

    /// False for an id already held or when `maxPending` unheard items are held. A refused item
    /// is neither relayed nor acknowledged, so the adapter sends it again on its next connection.
    mutating func add(_ item: NewsItem) -> Bool {
        guard self.item(item.id) == nil, unheard.count < Self.maxPending else { return false }
        unheard.append(item)
        return true
    }

    /// Marks an unheard item heard and returns it; nil for an id not pending.
    mutating func heard(_ id: String) -> NewsItem? {
        guard let index = unheard.firstIndex(where: { $0.id == id }) else { return nil }
        let item = unheard.remove(at: index)
        heardItems.append(item)
        if heardItems.count > Self.maxPending { heardItems.removeFirst() }
        return item
    }

    func item(_ id: String) -> NewsItem? {
        unheard.first { $0.id == id } ?? heardItems.first { $0.id == id }
    }
}
