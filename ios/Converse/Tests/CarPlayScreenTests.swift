import XCTest
@testable import ConverseCore

/// SPIKE (carplay-spike-prototype): the CarPlay screen is a pure function of session values.
final class CarPlayScreenTests: XCTestCase {
    private func screen(_ state: SessionController.State, active: Bool = false, muted: Bool = false,
                        configured: Bool = true, error: String? = nil) -> CarPlayScreen {
        CarPlayScreen(state: state, isConversationActive: active, isMuted: muted,
                      hasServerAddress: configured, errorMessage: error)
    }

    func testIdleStates() {
        XCTAssertEqual(screen(.disconnected), .voice(.ready))
        XCTAssertEqual(screen(.ready), .voice(.ready))
        XCTAssertEqual(screen(.connecting), .voice(.connecting))
    }

    func testActiveStates() {
        XCTAssertEqual(screen(.ready, active: true), .voice(.listening))
        XCTAssertEqual(screen(.recording, active: true), .voice(.listening))
        XCTAssertEqual(screen(.waiting, active: true), .voice(.waiting))
        XCTAssertEqual(screen(.playing, active: true), .voice(.playing))
        XCTAssertEqual(screen(.playing, active: true, muted: true), .voice(.muted))
    }

    func testSetupWhenNoServerAddress() {
        XCTAssertEqual(screen(.disconnected, configured: false), .setup)
    }

    func testErrorUsesCarPhraseNeverPhoneInstructions() {
        XCTAssertEqual(screen(.disconnected, error: "Open Converse and tap Start conversation again."),
                       .error("Converse could not start the conversation."))
        XCTAssertEqual(screen(.disconnected, error: "Could not connect to the server."),
                       .error("Converse could not reach your server."))
    }
}
