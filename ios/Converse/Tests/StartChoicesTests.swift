import XCTest
@testable import ConverseCore

/// The start-screen model built from the server's `GET /v1/choices` answer.
final class StartChoicesTests: XCTestCase {
    private func decode(_ json: String) -> StartChoices? { StartChoices(json: Data(json.utf8)) }

    func testWithChoicesRowsAreTheChoices() throws {
        let list = try XCTUnwrap(decode(#"{"choices":[{"id":"c1","label":"Converse"},{"id":"c2","label":"Pi voice mode"}],"omitted":0}"#))
        XCTAssertEqual(list.rows, [.choice(id: "c1", label: "Converse"), .choice(id: "c2", label: "Pi voice mode")])
    }

    func testWithoutChoicesTheScreenStaysAsToday() {
        XCTAssertNil(decode(#"{"choices":[],"omitted":0}"#), "Empty list")
        XCTAssertNil(decode("not json"), "Malformed")
        XCTAssertNil(decode(#"{"error":true,"reason":"Not Found"}"#), "Plain server 404 body")
        XCTAssertNil(decode(#"{"choices":[{"id":"c1","label":"Converse"}]}"#), "omitted missing")
    }

    func testOmittedAddsOneMoreRow() throws {
        let list = try XCTUnwrap(decode(#"{"choices":[{"id":"c1","label":"Converse"}],"omitted":3}"#))
        XCTAssertEqual(list.rows, [.choice(id: "c1", label: "Converse"), .more(text: "3 more, say the name")])
        let onlyMore = try XCTUnwrap(decode(#"{"choices":[],"omitted":2}"#))
        XCTAssertEqual(onlyMore.rows, [.more(text: "2 more, say the name")])
    }

    func testCapsAreChecked() {
        let twelve = (1...12).map { #"{"id":"c\#($0)","label":"Option \#($0)"}"# }
        XCTAssertNotNil(decode(#"{"choices":[\#(twelve.joined(separator: ","))],"omitted":0}"#))
        let thirteen = twelve + [#"{"id":"c13","label":"Option 13"}"#]
        XCTAssertNil(decode(#"{"choices":[\#(thirteen.joined(separator: ","))],"omitted":0}"#))
        XCTAssertNotNil(decode(#"{"choices":[{"id":"a","label":"\#(String(repeating: "L", count: 40))"}],"omitted":0}"#))
        XCTAssertNil(decode(#"{"choices":[{"id":"a","label":"\#(String(repeating: "L", count: 41))"}],"omitted":0}"#))
        XCTAssertNil(decode(#"{"choices":[{"id":"a","label":" "}],"omitted":0}"#))
        XCTAssertNil(decode(#"{"choices":[{"id":"a b","label":"Yes"}],"omitted":0}"#))
        XCTAssertNil(decode(#"{"choices":[{"id":"a","label":"Yes"}],"omitted":-1}"#))
    }

    func testURLForServer() {
        XCTAssertEqual(StartChoices.url(forServer: "ws://100.100.100.100:8080/conversation")?.absoluteString,
                       "http://100.100.100.100:8080/v1/choices")
        XCTAssertEqual(StartChoices.url(forServer: "wss://converse.example/conversation")?.absoluteString,
                       "https://converse.example/v1/choices")
        XCTAssertEqual(StartChoices.url(forServer: " ws://host:9000/conversation?token=abc&phone=x&choice=c1 ")?.absoluteString,
                       "http://host:9000/v1/choices?token=abc")
        XCTAssertNil(StartChoices.url(forServer: "http://host:9000/conversation"))
        XCTAssertNil(StartChoices.url(forServer: "ws://"))
    }
}
