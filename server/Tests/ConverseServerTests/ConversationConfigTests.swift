import XCTest
import NIOCore
import Vapor
@testable import ConverseServer

final class ConversationConfigTests: XCTestCase {
    func testDefaultsWithUnsetOrBlankBindHost() throws {
        for environment in [[:], ["CONVERSE_BIND_HOST": ""], ["CONVERSE_BIND_HOST": " \t\n"]] {
            let config = try ConversationConfig(environment: environment)
            XCTAssertEqual(config.bindHost, "127.0.0.1")
            XCTAssertEqual(config.turnTimeout, .seconds(120))
        }
    }

    func testExplicitHostAndValidTimeouts() throws {
        for seconds in [10, 240, 3600] {
            let config = try ConversationConfig(environment: [
                "CONVERSE_BIND_HOST": " 100.64.0.1 ",
                "CONVERSE_TURN_TIMEOUT_SECONDS": String(seconds),
            ])
            XCTAssertEqual(config.bindHost, "100.64.0.1")
            XCTAssertEqual(config.turnTimeout, .seconds(Int64(seconds)))
        }
    }

    func testInvalidTimeoutsAreRejected() {
        for value in ["9", "3601", "0", "10.5", ""] {
            XCTAssertThrowsError(try ConversationConfig(environment: ["CONVERSE_TURN_TIMEOUT_SECONDS": value]))
        }
    }

    func testTurnMaxDefaultsToTenMinutesOrTheSilentWait() throws {
        XCTAssertEqual(try ConversationConfig(environment: [:]).turnMax, .seconds(600))
        let long = try ConversationConfig(environment: ["CONVERSE_TURN_TIMEOUT_SECONDS": "900"])
        XCTAssertEqual(long.turnMax, .seconds(900))
    }

    func testTurnMaxWithinRangeIsAccepted() throws {
        for (silent, max) in [("10", "10"), ("120", "120"), ("120", "1800"), ("3600", "3600")] {
            let config = try ConversationConfig(environment: [
                "CONVERSE_TURN_TIMEOUT_SECONDS": silent, "CONVERSE_TURN_MAX_SECONDS": max,
            ])
            XCTAssertEqual(config.turnMax, .seconds(Int64(max)!))
        }
    }

    func testInvalidOrTooShortTurnMaxIsRejected() {
        for value in ["9", "3601", "0", "60.5", "", "ten"] {
            XCTAssertThrowsError(try ConversationConfig(environment: ["CONVERSE_TURN_MAX_SECONDS": value]))
        }
        XCTAssertThrowsError(try ConversationConfig(environment: [
            "CONVERSE_TURN_TIMEOUT_SECONDS": "300", "CONVERSE_TURN_MAX_SECONDS": "200",
        ])) { error in
            let reason = (error as? AbortError)?.reason ?? ""
            XCTAssertTrue(reason.contains("CONVERSE_TURN_MAX_SECONDS") && reason.contains("CONVERSE_TURN_TIMEOUT_SECONDS"))
        }
        // 120 s silent wait by default, so an explicit 60 s maximum is below it.
        XCTAssertThrowsError(try ConversationConfig(environment: ["CONVERSE_TURN_MAX_SECONDS": "60"]))
    }

    func testExplicitTimeoutOverridesEnvironment() throws {
        let config = try ConversationConfig(
            environment: ["CONVERSE_TURN_TIMEOUT_SECONDS": "invalid"], turnTimeout: .milliseconds(500)
        )
        XCTAssertEqual(config.turnTimeout, .milliseconds(500))
    }
}
