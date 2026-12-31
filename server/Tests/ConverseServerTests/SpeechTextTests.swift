@testable import ConverseServer
import XCTest

final class SpeechTextTests: XCTestCase {
    /// What is heard of `reply`, split into sentences as a streamed reply is.
    private func spoken(_ reply: String) -> [String] {
        var splitter = SentenceSplitter()
        var speech = SpeechText()
        let sentences = splitter.push(reply) + splitter.finish()
        let heard = sentences.compactMap { speech.clean($0) }
        return heard + speech.finish(rawHadText: !reply.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
    }

    func testLoneNumberIsSpokenWhenItEndsTheReply() {
        XCTAssertEqual(spoken("42."), ["42."])
        XCTAssertEqual(spoken("Sure. 42."), ["Sure.", "42."])
    }

    func testBareURLIsSpokenAsLinkAndKeepsPunctuation() {
        XCTAssertEqual(spoken("See https://example.com/a?b=1. Then go."), ["See link.", "Then go."])
        XCTAssertEqual(spoken("Try www.example.org, or mailto:me@example.com!"), ["Try link, or link!"])
        XCTAssertEqual(spoken("(see http://example.com/x) and <https://example.com>"), ["(see link) and link"])
    }

    func testMarkdownLinkIsSpokenAsItsText() {
        XCTAssertEqual(spoken("Read [the guide](https://example.com/guide)."), ["Read the guide."])
        XCTAssertEqual(spoken("Open [https://example.com](https://example.com) now"), ["Open link now"])
    }

    func testFencedCodeBlockIsSpokenOnceAsCodeOmitted() {
        let reply = "Here it is.\n```swift\nlet a = 1. Then b = 2\nprint(a)\n```\nThat is all."
        XCTAssertEqual(spoken(reply), ["Here it is.", "code omitted", "That is all."])
        XCTAssertEqual(spoken("~~~\nx\n~~~\nDone."), ["code omitted", "Done."])
        XCTAssertEqual(spoken("```ls -la```\nDone."), ["code omitted", "Done."])
    }

    func testInlineCodeLosesItsBackticks() {
        XCTAssertEqual(spoken("Run `swift build` first."), ["Run swift build first."])
        XCTAssertEqual(spoken("Use ``a`b`` here"), ["Use a`b here"])
    }

    func testEmphasisIsRemovedButSnakeCaseStays() {
        XCTAssertEqual(spoken("This is **bold**, *italic*, _soft_, __strong__ and ~~gone~~."),
                       ["This is bold, italic, soft, strong and gone."])
        XCTAssertEqual(spoken("Set snake_case_name to 2 * 3 * 4"), ["Set snake_case_name to 2 * 3 * 4"])
    }

    func testHeadingAndBlockquoteMarkersAreDropped() {
        XCTAssertEqual(spoken("## Getting started\n> Quoted words"), ["Getting started", "Quoted words"])
        XCTAssertEqual(spoken("#\nText"), ["Text"])
    }

    func testListMarkersAreDropped() {
        XCTAssertEqual(spoken("- apples\n* pears\n+ plums"), ["apples", "pears", "plums"])
        // The splitter cuts "1. First" after the number; the lone number is dropped.
        XCTAssertEqual(Sentences.split("1. First\n2) second"), ["1.", "First", "2) second"])
        XCTAssertEqual(spoken("1. First\n2) second\n3. third"), ["First", "second", "third"])
    }

    func testHorizontalRuleIsDropped() {
        XCTAssertEqual(spoken("One\n---\n* * *\nTwo"), ["One", "Two"])
    }

    func testTableIsSpokenOnceAsTableOmitted() {
        let reply = "Prices:\n| Item | Cost |\n|---|---|\n| Tea. Green | 2 |\n| Coffee | 3 |\nThat is it."
        XCTAssertEqual(Sentences.split(reply).filter { $0.hasPrefix("| Tea") }, ["| Tea."])
        XCTAssertEqual(spoken(reply), ["Prices:", "table omitted", "That is it."])
    }

    func testFinishSpeaksCodeOmittedOnlyForAReplyOfMarkup() {
        XCTAssertEqual(spoken("---\n**"), ["code omitted"])
        XCTAssertEqual(spoken("```\nx\n```"), ["code omitted"])
        XCTAssertEqual(spoken("| a |"), ["table omitted"])
        XCTAssertEqual(spoken(" \n "), [])
        XCTAssertEqual(spoken("Hi."), ["Hi."])
        var speech = SpeechText()
        XCTAssertEqual(speech.finish(rawHadText: false), [])
    }
}
