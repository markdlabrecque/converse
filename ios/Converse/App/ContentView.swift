import ConverseCore
import SwiftUI

struct ContentView: View {
    @ObservedObject var session: SessionController
    @State private var errorOccurrence = 0
    @State private var showingSettings = false

    private struct Feedback: Equatable {
        let status: String
        let error: String?
        let errorOccurrence: Int
    }

    var body: some View {
        let feedback = Feedback(status: session.statusText, error: session.error?.phoneText, errorOccurrence: errorOccurrence)

        ZStack {
            ConverseTheme.background.ignoresSafeArea()
            VStack(spacing: 0) {
                topRow
                if !session.isConversationActive {
                    connectionLine.padding(.top, 8)
                }
                Spacer(minLength: 16)
                VStack(spacing: 16) {
                    StatusOrb(kind: orbKind)
                        .id(orbKind)
                        .accessibilityHidden(true)
                    Text(title)
                        .font(.system(.largeTitle, design: .rounded, weight: .semibold))
                        .foregroundStyle(ConverseTheme.text)
                        .multilineTextAlignment(.center)
                        .accessibilityAddTraits(.isHeader)
                    if let error = feedback.error {
                        errorBox(error)
                    } else if let line = secondaryLine {
                        Text(line)
                            .font(.body)
                            .foregroundStyle(ConverseTheme.secondary)
                            .multilineTextAlignment(.center)
                    }
                }
                .frame(maxWidth: .infinity)
                Spacer(minLength: 16)
                bottomActions
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 12)
        }
        .preferredColorScheme(.dark)
        .sheet(isPresented: $showingSettings) { SettingsView(session: session) }
        .onAppear { ConverseApp.refreshChoices() }
        .onChange(of: session.isConversationActive) { _, active in
            if !active { ConverseApp.refreshChoices() }
        }
        .onChange(of: showingSettings) { _, showing in
            // The server address may have changed.
            if !showing { ConverseApp.refreshChoices() }
        }
        .onReceive(session.$error.dropFirst()) { error in
            // A retry can publish the same error before the next render.
            if error != nil { errorOccurrence += 1 }
        }
        .onChange(of: feedback) { old, new in
            // Speak changes together without moving focus or repeating a persistent error.
            let error = new.errorOccurrence != old.errorOccurrence ? new.error.map { "Error: \($0)" } : nil
            let status = new.status != old.status ? new.status : nil
            let changes = [error, status].compactMap { $0 }
            if !changes.isEmpty {
                AccessibilityNotification.Announcement(changes.joined(separator: " ")).post()
            }
        }
    }

    private var isNotConfigured: Bool { !session.hasServerAddress && !session.isConversationActive }

    private var hasConnectionError: Bool {
        !session.isConversationActive && session.state == .disconnected && session.error != nil
    }

    private var orbKind: StatusOrb.Kind {
        guard session.isConversationActive else { return .idle }
        if session.state == .reconnecting { return .idle }
        if session.isMuted { return .muted }
        switch session.state {
        case .recording: return .listening(rings: !session.isPreparing && !session.isFinalizing)
        case .waiting: return .waiting
        case .playing: return .playing
        default: return .listening(rings: false)
        }
    }

    private var title: String {
        if session.isConversationActive { return session.statusText }
        if isNotConfigured { return "Set up your server" }
        if hasConnectionError { return "Connection lost" }
        return session.state == .connecting ? "Connecting" : "Ready"
    }

    private var secondaryLine: String? {
        if session.isConversationActive {
            if session.state == .reconnecting {
                return "Trying to reach your server. Listening resumes when it's back."
            }
            if session.isMuted { return "Unmute from the Live Activity on the lock screen." }
            switch session.state {
            case .recording:
                return session.isPreparing || session.isFinalizing
                    ? nil : "Speak naturally. Your turn is sent after a short pause."
            case .waiting: return "Thinking about your turn."
            case .playing: return "Speak any time to interrupt. Converse stops and listens."
            default: return nil
            }
        }
        if isNotConfigured { return "Add your server's address in Settings to start talking." }
        if hasConnectionError { return nil }
        return "Start a conversation and talk hands-free. Converse stays on as a call, even when the phone locks."
    }

    private var topRow: some View {
        HStack {
            if let start = session.conversationStartedAt, session.isConversationActive {
                HStack(spacing: 6) {
                    Text("Call ·")
                    Text(timerInterval: start...Date.distantFuture, countsDown: false)
                        .monospacedDigit()
                }
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(ConverseTheme.liveGreen)
                .padding(.horizontal, 14)
                .frame(minHeight: 36)
                .background(Capsule().fill(ConverseTheme.liveGreen.opacity(0.15)))
                .accessibilityElement(children: .combine)
            } else {
                Text("Converse")
                    .font(.system(.title3, design: .rounded, weight: .semibold))
                    .foregroundStyle(ConverseTheme.text)
            }
            Spacer()
            Button { showingSettings = true } label: {
                Image(systemName: "gearshape")
                    .font(.system(size: 18, weight: .medium))
                    .foregroundStyle(ConverseTheme.text)
                    .frame(width: 44, height: 44)
                    .background(Circle().fill(ConverseTheme.raised))
            }
            .accessibilityLabel("Settings")
        }
    }

    private var connectionLine: some View {
        let (text, color): (String, Color) = {
            switch session.state {
            case .disconnected: return ("Not connected", ConverseTheme.tertiary)
            case .connecting: return ("Connecting…", ConverseTheme.replyBlue)
            default:
                if let name = session.serverDisplayName { return ("Connected · \(name)", ConverseTheme.liveGreen) }
                return ("Connected", ConverseTheme.liveGreen)
            }
        }()
        return HStack(spacing: 8) {
            Circle().fill(color).frame(width: 8, height: 8).accessibilityHidden(true)
            Text(text).font(.footnote).foregroundStyle(ConverseTheme.secondary)
            Spacer()
        }
    }

    private func errorBox(_ message: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "exclamationmark.circle")
                .accessibilityHidden(true)
            Text(message)
                .fixedSize(horizontal: false, vertical: true)
        }
        .font(.subheadline)
        .foregroundStyle(ConverseTheme.errorText)
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 16).fill(ConverseTheme.errorSurface))
    }

    private func primaryButton(_ title: String, icon: String?, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 10) {
                if let icon { Image(systemName: icon).accessibilityHidden(true) }
                Text(title)
            }
            .font(.title3.weight(.semibold))
            .foregroundStyle(ConverseTheme.onGreen)
            .frame(maxWidth: .infinity, minHeight: 64)
            .background(Capsule().fill(ConverseTheme.liveGreen))
        }
    }

    /// The agent's start-screen list: tapping a row starts with that choice.
    private func choiceList(_ choices: StartChoices) -> some View {
        VStack(spacing: 8) {
            ForEach(Array(choices.rows.enumerated()), id: \.offset) { _, row in
                switch row {
                case .choice(let id, let label):
                    Button { ConverseApp.start(choice: id) } label: {
                        Text(label)
                            .font(.body.weight(.medium))
                            .foregroundStyle(ConverseTheme.text)
                            .frame(maxWidth: .infinity, minHeight: 48, alignment: .leading)
                            .padding(.horizontal, 16)
                            .background(RoundedRectangle(cornerRadius: 14).fill(ConverseTheme.raised))
                    }
                    .accessibilityLabel("Start with \(label)")
                case .more(let text):
                    Button { ConverseApp.start(choice: nil) } label: {
                        Text(text)
                            .font(.subheadline)
                            .foregroundStyle(ConverseTheme.secondary)
                            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                            .padding(.horizontal, 16)
                    }
                    .accessibilityLabel("\(text). Starts without a choice.")
                }
            }
        }
        .disabled(session.state != .ready && session.state != .disconnected)
    }

    @ViewBuilder private var bottomActions: some View {
        if session.isConversationActive {
            VStack(spacing: 8) {
                Button { session.endConversation() } label: {
                    Image(systemName: "phone.down.fill")
                        .font(.system(size: 28))
                        .foregroundStyle(.white)
                        .frame(width: 72, height: 72)
                        .background(Circle().fill(ConverseTheme.endRed))
                }
                .accessibilityLabel("End conversation")
                Text("End").font(.footnote).foregroundStyle(ConverseTheme.secondary)
                    .accessibilityHidden(true)
            }
        } else if isNotConfigured {
            primaryButton("Open Settings", icon: nil) { showingSettings = true }
        } else {
            VStack(spacing: 14) {
                if !hasConnectionError, let choices = session.startChoices {
                    choiceList(choices)
                }
                primaryButton(hasConnectionError ? "Reconnect and start" : "Start conversation", icon: "mic") {
                    // Reconnect keeps a choice picked before the failure; Start starts without one.
                    if hasConnectionError {
                        Task { await ConverseApp.requestConversationStart() }
                    } else {
                        ConverseApp.start(choice: nil)
                    }
                }
                .disabled(session.state != .ready && session.state != .disconnected)
                if hasConnectionError {
                    Button("Check server settings") { showingSettings = true }
                        .font(.subheadline)
                        .foregroundStyle(ConverseTheme.liveGreen)
                        .frame(minHeight: 44)
                } else {
                    Text("Or hold the Action Button")
                        .font(.subheadline)
                        .foregroundStyle(ConverseTheme.tertiary)
                }
            }
        }
    }
}
