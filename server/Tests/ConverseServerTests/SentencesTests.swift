@testable import ConverseServer
import XCTest

final class SentencesTests: XCTestCase {
    func testLineBreakEndsASentence() {
        XCTAssertEqual(Sentences.split("First line\nsecond line"), ["First line", "second line"])
        XCTAssertEqual(Sentences.split("One\r\nTwo"), ["One", "Two"])
    }

    func testPunctuationBeforeUppercaseOrDigitEndsASentence() {
        XCTAssertEqual(Sentences.split("It is late. Go home."), ["It is late.", "Go home."])
        XCTAssertEqual(Sentences.split("How many? 42 of them!"), ["How many?", "42 of them!"])
        XCTAssertEqual(Sentences.split("Wow! Really"), ["Wow!", "Really"])
    }

    func testEndOfReplyEndsTheLastSentence() {
        XCTAssertEqual(Sentences.split("Stop!"), ["Stop!"])
        XCTAssertEqual(Sentences.split("No punctuation"), ["No punctuation"])
    }

    func testNoSplitBeforeLowercase() {
        XCTAssertEqual(Sentences.split("Bring snacks, e.g. this one."), ["Bring snacks, e.g. this one."])
    }

    func testNoSplitWithoutWhitespace() {
        XCTAssertEqual(Sentences.split("Pi is 3.14 today"), ["Pi is 3.14 today"])
        XCTAssertEqual(Sentences.split("See a.B for that"), ["See a.B for that"])
    }

    func testSeveralSpacesOrANewlineAfterPunctuation() {
        XCTAssertEqual(Sentences.split("One.   Two. \t Three."), ["One.", "Two.", "Three."])
        XCTAssertEqual(Sentences.split("One.\nTwo."), ["One.", "Two."])
    }

    func testBlankLinesAndWhitespaceAreDropped() {
        XCTAssertEqual(Sentences.split("  One.\n\n \n  two  \n"), ["One.", "two"])
        XCTAssertEqual(Sentences.split(" \n\t \n"), [])
        XCTAssertEqual(Sentences.split(""), [])
    }

    func testLongSentenceIsSplitAtItsLastSpaceThatFits() {
        let words = Array(repeating: "word", count: 1_000).joined(separator: " ") // 4,999 bytes
        let parts = Sentences.split(words)
        XCTAssertEqual(parts.count, 2)
        // 819 words (4,094 bytes) fit; the 820th would end at byte 4,099.
        XCTAssertEqual(parts[0], Array(repeating: "word", count: 819).joined(separator: " "))
        XCTAssertEqual(parts[1], Array(repeating: "word", count: 181).joined(separator: " "))
    }

    func testLongSentenceWithoutSpacesIsCutToFit() {
        let parts = Sentences.split(String(repeating: "r", count: 10_000))
        XCTAssertEqual(parts.map(\.utf8.count), [4_096, 4_096, 1_808])
    }

    func testMultiByteCharactersAreNeverCut() {
        let reply = String(repeating: "🌍", count: 2_000) // 4 bytes each
        let parts = Sentences.split("a" + reply)
        XCTAssertEqual(parts.joined(), "a" + reply)
        XCTAssertTrue(parts.allSatisfy { $0.utf8.count <= Sentences.maxBytes })
        XCTAssertEqual(parts.map(\.utf8.count), [4_093, 3_908]) // 1 + 1,023 × 4, then 977 × 4
    }

    func testSplitterMatchesSplitHoweverTheReplyArrives() {
        let replies = [
            "It is late. Go home.", "Bring snacks, e.g. this one. Then 42 more!", "Pi is 3.14 today. See a.B for that",
            "Wait.  \nNext line\r\nThird? yes. ", "One.   Two. \t Three.", "Trailing dot. ", "Hi. . Fine.",
            "  One.\n\n \n  two  \n", "Héllo wörld 🌍. Ça va? 🌍🌍 ok.",
            Array(repeating: "word", count: 1_000).joined(separator: " ") + ". Short one.",
            "a" + String(repeating: "🌍", count: 2_000),
        ]
        var random = SystemRandomNumberGenerator()
        for reply in replies {
            let characters = Array(reply)
            var chunkings = [characters.map { [$0] }]
            for _ in 0..<20 {
                var chunks: [[Character]] = [], start = 0
                while start < characters.count {
                    let end = min(characters.count, start + Int.random(in: 1...8, using: &random))
                    chunks.append(Array(characters[start..<end]))
                    start = end
                }
                chunkings.append(chunks)
            }
            for chunks in chunkings {
                var splitter = SentenceSplitter()
                let pieces = chunks.flatMap { splitter.push(String($0)) } + splitter.finish()
                XCTAssertEqual(pieces, Sentences.split(reply), reply.prefix(40) + "")
            }
        }
    }

    func testSplitterWaitsForTheNextCharacterAfterPunctuation() {
        var splitter = SentenceSplitter()
        XCTAssertEqual(splitter.push("One.\nTw"), ["One."], "A line break counts at once")
        XCTAssertEqual(splitter.push("o. "), [], "A full stop waits for what follows")
        XCTAssertEqual(splitter.push("e.g. x. Three"), ["Two. e.g. x."], "T confirms the boundary")
        XCTAssertEqual(splitter.push("!"), [])
        XCTAssertEqual(splitter.finish(), ["Three!"])
    }
}
