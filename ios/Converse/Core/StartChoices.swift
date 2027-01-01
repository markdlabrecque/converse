import Foundation

/// The short list the agent offers on the start screens (`GET /v1/choices` on the server).
public struct StartChoices: Equatable {
    public struct Choice: Codable, Equatable {
        public let id: String
        public let label: String
    }

    public enum Row: Equatable {
        case choice(id: String, label: String)
        /// The choices that did not fit; tapping it starts with no choice.
        case more(text: String)
    }

    public let choices: [Choice]
    public let omitted: Int

    /// Nil for malformed JSON, a list over the protocol caps, or an empty list with nothing omitted.
    public init?(json: Data) {
        struct Body: Decodable { let choices: [Choice]; let omitted: Int }
        guard let body = try? JSONDecoder().decode(Body.self, from: json),
              body.choices.count <= 12, body.omitted >= 0,
              !(body.choices.isEmpty && body.omitted == 0),
              body.choices.allSatisfy({ choice in
                  (1...64).contains(choice.id.unicodeScalars.count)
                      && choice.id.unicodeScalars.allSatisfy { (0x21...0x7E).contains($0.value) }
                      && (1...40).contains(choice.label.unicodeScalars.count)
                      && !choice.label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
              }) else { return nil }
        choices = body.choices
        omitted = body.omitted
    }

    public var rows: [Row] {
        choices.map { .choice(id: $0.id, label: $0.label) }
            + (omitted > 0 ? [.more(text: "\(omitted) more, say the name")] : [])
    }

    /// `http(s)://host:port/v1/choices` for a ws/wss server URL, keeping its query items except
    /// `phone` and `choice`; nil for any other URL.
    public static func url(forServer server: String) -> URL? {
        let value = server.trimmingCharacters(in: .whitespacesAndNewlines)
        guard var components = URLComponents(string: value), let host = components.host, !host.isEmpty,
              let scheme = ["ws": "http", "wss": "https"][components.scheme?.lowercased() ?? ""] else { return nil }
        components.scheme = scheme
        components.path = "/v1/choices"
        components.fragment = nil
        let items = (components.queryItems ?? []).filter { $0.name != "phone" && $0.name != "choice" }
        components.queryItems = items.isEmpty ? nil : items
        return components.url
    }
}
