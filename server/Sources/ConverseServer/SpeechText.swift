import Foundation

/// Rewrites each sentence of a reply for speech: markup, code and web addresses that cannot
/// usefully be heard are removed. It runs on the sentences `SentenceSplitter` emits, which always
/// break at a line break, so a sentence that starts with a fence, `|` or `#` starts a line.
/// History keeps the reply as written; only what is spoken changes.
struct SpeechText {
    static let code = "code omitted"
    static let table = "table omitted"
    static let link = "link"

    private var inFence = false
    private var inTable = false
    private var spoke = false
    /// A lone number such as "42.": dropped if more follows (a list number), spoken if it ends the reply.
    private var pending: String?

    /// The sentence as it should be heard, or nil when nothing of it should be.
    mutating func clean(_ sentence: String) -> String? {
        let text = sentence.trimmingCharacters(in: .whitespacesAndNewlines)
        pending = nil
        let result = rewrite(text)
        if result != nil { spoke = true }
        return result
    }

    /// The reply ended. A reply with text of which nothing was spoken is heard as "code omitted".
    mutating func finish(rawHadText: Bool) -> [String] {
        let silent = !spoke
        let last = pending
        self = SpeechText()
        if let last { return [last] }
        return silent && rawHadText ? [Self.code] : []
    }

    private mutating func rewrite(_ text: String) -> String? {
        let fence = text.hasPrefix("```") || text.hasPrefix("~~~")
        if inFence {
            if fence { inFence = false }
            return nil
        }
        if fence {
            inTable = false
            let marker = String(text.prefix(3))
            // A fence opened and closed on one line, such as ```x```, is complete.
            if !(text.count > 6 && text.hasSuffix(marker)) { inFence = true }
            return Self.code
        }
        if inTable {
            if text.hasPrefix("|") || text.hasSuffix("|") { return nil }
            inTable = false
        }
        if text.hasPrefix("|") {
            inTable = true
            return Self.table
        }
        // The splitter cuts "1. Item" after the number.
        if Self.matches(text, Self.listNumber) {
            pending = text
            return nil
        }
        let cleaned = Self.inline(text)
        return cleaned.isEmpty ? nil : cleaned
    }

    static func inline(_ text: String) -> String {
        var text = text
        for (pattern, template) in replacements { text = replace(text, pattern, template) }
        // A horizontal rule, setext underline or stray markers with nothing to hear.
        if matches(text, onlyMarkup) { return "" }
        var previous = ""
        while previous != text {
            previous = text
            text = replace(text, marker, "")
        }
        for (pattern, template) in emphasis { text = replace(text, pattern, template) }
        text = replace(text, spaces, " ")
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func regex(_ pattern: String) -> NSRegularExpression {
        // The patterns are constants, so a failure is a programming error.
        try! NSRegularExpression(pattern: pattern)
    }

    private static let listNumber = regex(#"^\d+[.)]$"#)
    private static let replacements: [(NSRegularExpression, String)] = [
        // A Markdown link or image is heard as its text.
        (regex(#"!?\[([^\]]*)\]\([^)\s]*(?:\s+"[^"]*")?\)"#), "$1"),
        (regex(#"<(?:https?://|mailto:)[^>\s]*>"#), link),
        // A bare URL; trailing punctuation stays outside it.
        (regex(#"(?:https?://|www\.|mailto:)[^\s<>]*[^\s<>.,;:!?'")\]]"#), link),
        // Inline code without its backticks.
        (regex(#"(`+)(.+?)\1"#), "$2"),
    ]
    private static let onlyMarkup = regex(#"^[*_~`#>+=\s-]+$"#)
    /// Heading, blockquote and list markers at the start of the sentence.
    private static let marker = regex(#"^(?:#{1,6}(?:\s+|$)|>\s?|[-*+]\s+|\d+[.)]\s+)"#)
    private static let emphasis: [(NSRegularExpression, String)] = [
        (regex(#"(\*\*|__)(?!\s)(.+?)(?<!\s)\1"#), "$2"),
        (regex(#"~~(.+?)~~"#), "$1"),
        (regex(#"(?<![\w*])\*(?!\s)(.+?)(?<!\s)\*(?![\w*])"#), "$1"),
        (regex(#"(?<![\w_])_(?!\s)(.+?)(?<!\s)_(?![\w_])"#), "$1"),
    ]
    private static let spaces = regex(#"\s{2,}"#)

    private static func matches(_ text: String, _ regex: NSRegularExpression) -> Bool {
        regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
    }

    private static func replace(_ text: String, _ regex: NSRegularExpression, _ template: String) -> String {
        regex.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: template)
    }
}
