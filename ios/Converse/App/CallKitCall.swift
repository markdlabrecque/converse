import ActivityKit
import AVFoundation
import CallKit
import ConverseCore
import UIKit

/// Carries a conversation as one outgoing CallKit call named "Converse". The call owns the
/// audio session: CallKit activates it once the call starts and deactivates it when the
/// call ends, so capture and playback continue in the background and on the lock screen.
/// Calls are kept out of Recents and cannot be held, grouped, or sent DTMF.
@MainActor
final class CallKitCall: NSObject, ConversationCall, CXProviderDelegate {
    var onEnded: ((UUID, Bool) -> Void)?
    var onMuteChanged: ((UUID, Bool) -> Void)?

    /// How long iOS has to activate the call's audio session after the call starts.
    static let activationTimeoutSeconds: UInt64 = 10

    private let provider: CXProvider
    private let controller = CXCallController()
    private var currentID: UUID?
    private var audioActive = false
    private var activation: CheckedContinuation<Void, Error>?
    private var activationDeadline: Task<Void, Never>?
    /// Lock-screen and Dynamic Island controls for the current call.
    private var activity: Activity<ConverseCallAttributes>?
    private var isMuted = false
    private var isReconnecting = false

    /// Logged by domain and code, so a timeout is told apart from a CallKit refusal.
    private enum CallError: Int, CustomNSError {
        case notActivated = 1, ended = 2
        static var errorDomain: String { "Converse.CallKitCall" }
        var errorCode: Int { rawValue }
    }

    override init() {
        let configuration = CXProviderConfiguration()
        configuration.includesCallsInRecents = false
        configuration.supportsVideo = false
        configuration.maximumCallGroups = 1
        configuration.maximumCallsPerCallGroup = 1
        configuration.supportedHandleTypes = [.generic]
        provider = CXProvider(configuration: configuration)
        super.init()
        // A nil queue delivers delegate callbacks on the main queue.
        provider.setDelegate(self, queue: nil)
    }

    func start(id: UUID) async throws {
        failPendingStart()
        currentID = id
        audioActive = false
        let action = CXStartCallAction(call: id, handle: CXHandle(type: .generic, value: "Converse"))
        action.isVideo = false
        do {
            try await controller.request(CXTransaction(action: action))
        } catch {
            // iOS refused the call (another call, restrictions). There is no call to end.
            if currentID == id { currentID = nil }
            throw error
        }
        guard currentID == id else { throw CallError.ended }
        if audioActive { return }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            activation = continuation
            let limit = Self.activationTimeoutSeconds
            activationDeadline = Task { @MainActor [weak self] in
                do { try await Task.sleep(nanoseconds: limit * 1_000_000_000) }
                catch { return }
                guard let self, self.currentID == id, self.activation != nil else { return }
                // Never started: end it as failed and report the failure to the caller.
                self.resumeActivation(.failure(CallError.notActivated))
                self.end(id: id, failed: true)
            }
        }
    }

    func end(id: UUID, failed: Bool) {
        guard currentID == id else { return }
        // Clearing first makes the end action's callback a stale one.
        currentID = nil
        audioActive = false
        failPendingStart()
        endActivity()
        if failed {
            provider.reportCall(with: id, endedAt: nil, reason: .failed)
            return
        }
        Task { @MainActor [controller, provider] in
            do {
                try await controller.request(CXTransaction(action: CXEndCallAction(call: id)))
            } catch {
                // If iOS will not run the transaction, still make sure the call is gone.
                provider.reportCall(with: id, endedAt: nil, reason: .failed)
            }
        }
    }

    private func failPendingStart() {
        resumeActivation(.failure(CallError.ended))
    }

    private func resumeActivation(_ result: Result<Void, Error>) {
        activationDeadline?.cancel()
        activationDeadline = nil
        let pending = activation
        activation = nil
        pending?.resume(with: result)
    }

    /// iOS ended the current call: the user, another call, or the system.
    private func endedBySystem(_ id: UUID) {
        guard currentID == id else { return }
        currentID = nil
        audioActive = false
        failPendingStart()
        endActivity()
        onEnded?(id, UIApplication.shared.applicationState == .background)
    }

    private func configureAudioSession() throws {
        try AVAudioSession.sharedInstance().setCategory(
            .playAndRecord, mode: .voiceChat, options: [.defaultToSpeaker, .allowBluetoothHFP]
        )
    }

    private func callStarted(_ id: UUID) {
        let update = CXCallUpdate()
        update.remoteHandle = CXHandle(type: .generic, value: "Converse")
        update.localizedCallerName = "Converse"
        update.hasVideo = false
        update.supportsHolding = false
        update.supportsGrouping = false
        update.supportsUngrouping = false
        update.supportsDTMF = false
        provider.reportCall(with: id, updated: update)
        provider.reportOutgoingCall(with: id, startedConnectingAt: nil)
        provider.reportOutgoingCall(with: id, connectedAt: nil)
        isMuted = false
        isReconnecting = false
        startActivity()
    }

    // MARK: Live Activity

    private func startActivity() {
        endActivity()
        do {
            activity = try Activity.request(
                attributes: ConverseCallAttributes(startedAt: .now),
                content: .init(state: .init(isMuted: false), staleDate: nil),
                pushType: nil
            )
            CallControls.log.notice("Live Activity started")
        } catch {
            // The call never depends on the Live Activity.
            CallControls.log.error("Live Activity not started: \(String(describing: error), privacy: .public)")
        }
    }

    func setReconnecting(id: UUID, _ reconnecting: Bool) {
        guard currentID == id else { return }
        isReconnecting = reconnecting
        updateActivity()
    }

    private func updateActivity() {
        guard let activity else { return }
        let state = ConverseCallAttributes.ContentState(isMuted: isMuted, isReconnecting: isReconnecting)
        Task { await activity.update(.init(state: state, staleDate: nil)) }
    }

    private func endActivity() {
        guard let current = activity else { return }
        activity = nil
        Task { await current.end(nil, dismissalPolicy: .immediate) }
    }

    /// Ends any Live Activity left behind by a previous launch (a crash, or iOS killing Converse).
    static func endStaleActivities() {
        for stale in Activity<ConverseCallAttributes>.activities {
            Task { await stale.end(nil, dismissalPolicy: .immediate) }
        }
    }

    /// The Live Activity's End button. Runs CallKit's end action, so the conversation ends exactly
    /// as if iOS had ended the call.
    func requestEnd() {
        guard let id = currentID else {
            CallControls.log.notice("End requested with no call")
            return
        }
        Task { @MainActor [controller] in
            do {
                try await controller.request(CXTransaction(action: CXEndCallAction(call: id)))
            } catch {
                CallControls.log.error("End transaction refused: \(String(describing: error), privacy: .public)")
                self.provider.reportCall(with: id, endedAt: nil, reason: .failed)
                self.endedBySystem(id)
            }
        }
    }

    /// The Live Activity's Mute button. Runs CallKit's mute action, so iOS and Converse agree.
    func requestMute(_ muted: Bool) {
        guard let id = currentID else { return }
        Task { @MainActor [controller] in
            do {
                try await controller.request(CXTransaction(action: CXSetMutedCallAction(call: id, muted: muted)))
            } catch {
                CallControls.log.error("Mute transaction refused: \(String(describing: error), privacy: .public)")
            }
        }
    }

    private func audioActivated() {
        guard currentID != nil else { return }
        audioActive = true
        resumeActivation(.success(()))
    }

    // MARK: CXProviderDelegate. The delegate queue is main, so these run on the main actor.

    nonisolated func providerDidReset(_ provider: CXProvider) {
        MainActor.assumeIsolated {
            guard let id = currentID else { return }
            endedBySystem(id)
        }
    }

    nonisolated func provider(_ provider: CXProvider, perform action: CXStartCallAction) {
        MainActor.assumeIsolated {
            guard currentID == action.callUUID else {
                action.fail()
                return
            }
            do {
                try configureAudioSession()
            } catch {
                action.fail()
                return
            }
            action.fulfill()
            callStarted(action.callUUID)
        }
    }

    nonisolated func provider(_ provider: CXProvider, perform action: CXEndCallAction) {
        MainActor.assumeIsolated {
            action.fulfill()
            endedBySystem(action.callUUID)
        }
    }

    nonisolated func provider(_ provider: CXProvider, perform action: CXSetMutedCallAction) {
        MainActor.assumeIsolated {
            action.fulfill()
            onMuteChanged?(action.callUUID, action.isMuted)
            isMuted = action.isMuted
            updateActivity()
        }
    }

    nonisolated func provider(_ provider: CXProvider, perform action: CXSetHeldCallAction) {
        action.fail()
    }

    nonisolated func provider(_ provider: CXProvider, didActivate audioSession: AVAudioSession) {
        MainActor.assumeIsolated { audioActivated() }
    }

    nonisolated func provider(_ provider: CXProvider, didDeactivate audioSession: AVAudioSession) {
        MainActor.assumeIsolated { audioActive = false }
    }
}
