import XCTest
@testable import ConverseCore

final class SessionErrorTests: XCTestCase {
    private static let captureErrors: [SpeechCaptureError] = [
        .microphoneDenied, .unsupportedOS, .unsupportedLocale, .modelUnavailable,
        .modelPreparationFailed, .unavailable, .noFinalResult, .recognitionFailed,
    ]

    private var allCases: [SessionError] {
        [.invalidURL, .couldNotConnect, .connectionLost, .receiveFailed, .startInterrupted,
         .callRefused, .tooLong, .sendFailed, .playbackFailed, .historyFull, .replyCutShort]
            + Self.captureErrors.map { SessionError.capture($0) }
    }

    func testPhoneText() {
        XCTAssertEqual(SessionError.invalidURL.phoneText, "Enter a valid ws:// or wss:// URL.")
        XCTAssertEqual(SessionError.couldNotConnect.phoneText, "Could not connect to the server.")
        XCTAssertEqual(SessionError.connectionLost.phoneText,
                       "The connection to the server failed. Connect again to start a new conversation.")
        XCTAssertEqual(SessionError.receiveFailed.phoneText, "The connection to the server failed.")
        XCTAssertEqual(SessionError.startInterrupted.phoneText, "Open Converse and tap Start conversation again.")
        XCTAssertEqual(SessionError.callRefused.phoneText,
                       "iOS did not start the call. End any other call and try again.")
        XCTAssertEqual(SessionError.tooLong.phoneText, "That was too long to send. Try a shorter turn.")
        XCTAssertEqual(SessionError.sendFailed.phoneText, "Sending to the server failed.")
        XCTAssertEqual(SessionError.playbackFailed.phoneText, "Audio playback failed.")
        XCTAssertEqual(SessionError.replyCutShort.phoneText, "The reply was cut short.")
        XCTAssertEqual(SessionError.replyCutShort.carPlayText, "The reply was cut short.")
        for error in Self.captureErrors {
            XCTAssertEqual(SessionError.capture(error).phoneText, error.message)
        }
    }

    func testCarPlayTextIsCarSafe() {
        let banned = ["iphone", "settings", "open", "tap"]
        for error in allCases {
            let text = error.carPlayText.lowercased()
            XCTAssertFalse(text.isEmpty)
            for word in banned {
                XCTAssertFalse(text.contains(word), "\(error): \(error.carPlayText)")
            }
        }
    }
}
