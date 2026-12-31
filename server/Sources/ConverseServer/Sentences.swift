import Foundation

/// Splits a reply into the sentences that are synthesized and sent one at a time.
enum Sentences {
    static let maxBytes = 4096

    /// A sentence ends at a line break; at `.`, `!` or `?` followed by whitespace and then an
    /// uppercase letter or a digit; or at the end of the reply. Pieces are trimmed, empty ones
    /// dropped, and any over `maxBytes` UTF-8 bytes are cut at their last space that fits.
    static func split(_ reply: String) -> [String] {
        let characters = Array(reply)
        var pieces: [String] = []
        var current = ""
        var index = 0
        while index < characters.count {
            let character = characters[index]
            index += 1
            if character.isNewline {
                pieces.append(current)
                current = ""
                continue
            }
            current.append(character)
            guard ".!?".contains(character) else { continue }
            var next = index
            while next < characters.count, characters[next].isWhitespace, !characters[next].isNewline { next += 1 }
            if next > index, next < characters.count, characters[next].isUppercase || characters[next].isNumber {
                pieces.append(current)
                current = ""
                index = next
            }
        }
        pieces.append(current)
        return pieces.flatMap(limit)
    }

    private static func limit(_ piece: String) -> [String] {
        var rest = Substring(trim(Substring(piece)))
        var parts: [String] = []
        while rest.utf8.count > maxBytes {
            // The longest prefix of whole Characters that fits.
            var end = rest.startIndex
            var bytes = 0
            for position in rest.indices {
                let size = rest[position].utf8.count
                guard bytes + size <= maxBytes else { break }
                bytes += size
                end = rest.index(after: position)
            }
            if end == rest.startIndex { end = rest.index(after: end) }
            if let space = rest[..<end].lastIndex(of: " "), space > rest.startIndex { end = space }
            parts.append(trim(rest[..<end]))
            rest = Substring(trim(rest[end...]))
        }
        parts.append(String(rest))
        return parts.filter { !$0.isEmpty }
    }

    private static func trim(_ text: Substring) -> String {
        text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
