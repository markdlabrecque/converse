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

    static func limit(_ piece: String) -> [String] {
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

/// Splits a reply that arrives in pieces, with the same result as `Sentences.split` of the
/// whole. Text after the last confirmed boundary is kept: a `.`, `!` or `?` ends a sentence only
/// once the next non-space character has arrived and is an uppercase letter or a digit.
struct SentenceSplitter {
    private var current = ""
    private var gap = ""
    private var afterPunctuation = false

    mutating func push(_ text: String) -> [String] {
        var done: [String] = []
        for character in text {
            if afterPunctuation {
                if character.isWhitespace && !character.isNewline { gap.append(character); continue }
                afterPunctuation = false
                if !gap.isEmpty && (character.isUppercase || character.isNumber) {
                    done.append(current)
                    current = ""
                } else {
                    current += gap
                }
                gap = ""
            }
            if character.isNewline {
                done.append(current)
                current = ""
                continue
            }
            current.append(character)
            afterPunctuation = ".!?".contains(character)
        }
        return done.flatMap(Sentences.limit)
    }

    /// The reply ended: what is left is the last sentence.
    mutating func finish() -> [String] {
        let rest = current + gap
        self = SentenceSplitter()
        return Sentences.limit(rest)
    }
}
