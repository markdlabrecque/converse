import ConverseCore
import SwiftUI

struct SettingsView: View {
    @ObservedObject var session: SessionController
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 24) {
                    section("Server", footer: "The address can be changed while disconnected. Use a trusted network: the server has no sign-in.") {
                        TextField(SessionController.exampleURL, text: $session.serverURL)
                            .keyboardType(.URL)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .disabled(session.state != .disconnected)
                            .accessibilityLabel("Server address")
                            .foregroundStyle(ConverseTheme.text)
                            .padding(16)
                        ConverseTheme.separator.frame(height: 1)
                        HStack(spacing: 10) {
                            Circle().fill(statusColor).frame(width: 10, height: 10).accessibilityHidden(true)
                            Text(statusLabel).foregroundStyle(ConverseTheme.text)
                            Spacer()
                            Button {
                                if session.state == .disconnected {
                                    Task { await session.connect() }
                                } else {
                                    session.disconnect()
                                }
                            } label: {
                                Text(session.state == .disconnected ? "Connect" : "Disconnect")
                                    .font(.body.weight(.semibold))
                                    .padding(.horizontal, 16)
                                    .frame(minHeight: 44)
                                    .background(Capsule().fill(ConverseTheme.raised))
                                    .overlay(Capsule().stroke(ConverseTheme.separator))
                                    .foregroundStyle(ConverseTheme.text)
                            }
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 8)
                    }

                    section("Start without tapping") {
                        infoRow(icon: "iphone", title: "Action Button",
                                text: "In iOS Settings, go to Action Button, choose Shortcut, then Converse's Start Conversation.")
                    }

                    section("Privacy") {
                        infoRow(icon: "lock.shield", title: nil,
                                text: "Speech is recognized on this iPhone. Only your finished words are sent, to your own server.")
                    }
                }
                .padding(.horizontal, 20)
                .padding(.bottom, 24)
            }
            .scrollDismissesKeyboard(.interactively)
            .background(ConverseTheme.background.ignoresSafeArea())
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.large)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                        .foregroundStyle(ConverseTheme.liveGreen)
                }
            }
        }
        .preferredColorScheme(.dark)
    }

    private var statusLabel: String {
        switch session.state {
        case .disconnected: return "Not connected"
        case .connecting: return "Connecting…"
        default: return "Connected"
        }
    }

    private var statusColor: Color {
        switch session.state {
        case .disconnected: return ConverseTheme.tertiary
        case .connecting: return ConverseTheme.replyBlue
        default: return ConverseTheme.liveGreen
        }
    }

    private func section<Content: View>(_ title: String, footer: String? = nil,
                                        @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title.uppercased())
                .font(.footnote.weight(.semibold))
                .foregroundStyle(ConverseTheme.secondary)
                .padding(.leading, 16)
                .accessibilityAddTraits(.isHeader)
            VStack(alignment: .leading, spacing: 0, content: content)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 16).fill(ConverseTheme.surface))
            if let footer {
                Text(footer)
                    .font(.footnote)
                    .foregroundStyle(ConverseTheme.tertiary)
                    .padding(.horizontal, 16)
            }
        }
    }

    private func infoRow(icon: String, title: String?, text: String) -> some View {
        HStack(alignment: .top, spacing: 14) {
            Image(systemName: icon)
                .font(.title2)
                .foregroundStyle(ConverseTheme.secondary)
                .frame(width: 32)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                if let title {
                    Text(title).font(.body.weight(.semibold)).foregroundStyle(ConverseTheme.text)
                }
                Text(text).font(.subheadline).foregroundStyle(ConverseTheme.secondary)
            }
        }
        .padding(16)
        .accessibilityElement(children: .combine)
    }
}
