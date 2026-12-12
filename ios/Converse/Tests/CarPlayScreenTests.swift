import XCTest
@testable import ConverseCore

/// The CarPlay screen is a pure function of session values.
final class CarPlayScreenTests: XCTestCase {
    private func screen(_ state: SessionController.State, active: Bool = false, muted: Bool = false,
                        configured: Bool = true, error: SessionError? = nil) -> CarPlayScreen {
        CarPlayScreen(state: state, isConversationActive: active, isMuted: muted,
                      hasServerAddress: configured, error: error)
    }

    private let allErrors: [SessionError] = [
        .invalidURL, .couldNotConnect, .connectionLost, .receiveFailed, .startInterrupted, .callRefused,
        .capture(.microphoneDenied), .capture(.unavailable), .tooLong, .sendFailed, .playbackFailed,
    ]

    func testVoiceTitles() {
        XCTAssertEqual(CarPlayScreen.VoiceStatus.allCases.map(\.title),
                       ["Ready", "Connecting", "Listening", "Waiting for reply", "Playing reply", "Muted",
                        "Reconnecting", "Reconnecting"])
    }

    func testActiveMutedWinsOverState() {
        XCTAssertEqual(screen(.playing, active: true, muted: true), .voice(.muted))
        XCTAssertEqual(screen(.ready, active: true, muted: true), .voice(.muted))
    }

    func testActiveReconnectingUnmuted() {
        XCTAssertEqual(screen(.reconnecting, active: true), .voice(.reconnecting))
    }

    func testActiveReconnectingMutedWinsOverMutedRule() {
        XCTAssertEqual(screen(.reconnecting, active: true, muted: true), .voice(.reconnectingMuted))
    }

    func testActiveReadyAndRecordingAreListening() {
        XCTAssertEqual(screen(.ready, active: true), .voice(.listening))
        XCTAssertEqual(screen(.recording, active: true), .voice(.listening))
    }

    func testActiveWaiting() { XCTAssertEqual(screen(.waiting, active: true), .voice(.waiting)) }
    func testActivePlaying() { XCTAssertEqual(screen(.playing, active: true), .voice(.playing)) }

    func testActiveConnectingAndDisconnectedAreListening() {
        XCTAssertEqual(screen(.connecting, active: true), .voice(.listening))
        XCTAssertEqual(screen(.disconnected, active: true), .voice(.listening))
    }

    func testNotSetUpWithoutServerAddress() {
        XCTAssertEqual(screen(.disconnected, configured: false), .notSetUp)
        XCTAssertEqual(screen(.disconnected, configured: false, error: .couldNotConnect), .notSetUp)
    }

    func testNotActiveWithErrorShowsError() {
        XCTAssertEqual(screen(.disconnected, error: .connectionLost), .error(.connectionLost))
    }

    func testIdleConnectingAndReady() {
        XCTAssertEqual(screen(.connecting), .voice(.connecting))
        XCTAssertEqual(screen(.disconnected), .voice(.ready))
        XCTAssertEqual(screen(.ready), .voice(.ready))
    }

    func testNotSetUpTextIsExact() {
        XCTAssertEqual(CarPlayScreen.notSetUpText, "Converse isn't set up yet")
        XCTAssertEqual(CarPlayScreen.notSetUp.text, "Converse isn't set up yet")
    }

    func testErrorExposesCarPlayText() {
        for error in allErrors {
            XCTAssertEqual(CarPlayScreen.error(error).text, error.carPlayText)
        }
    }

    func testNoScreenTextMentionsPhoneOrSettings() {
        var texts = CarPlayScreen.VoiceStatus.allCases.map { CarPlayScreen.voice($0).text }
        texts.append(CarPlayScreen.notSetUp.text)
        texts += allErrors.map { CarPlayScreen.error($0).text }
        for text in texts {
            for word in ["iphone", "your phone", "the phone", "settings", "open converse"] {
                XCTAssertFalse(text.lowercased().contains(word), text)
            }
        }
    }
}
