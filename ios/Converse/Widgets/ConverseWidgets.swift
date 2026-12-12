import ActivityKit
import AppIntents
import SwiftUI
import WidgetKit

@main
struct ConverseWidgetsBundle: WidgetBundle {
    var body: some Widget {
        ConverseCallLiveActivity()
    }
}

struct ConverseCallLiveActivity: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: ConverseCallAttributes.self) { context in
            HStack(spacing: 12) {
                Image(systemName: "phone.fill")
                    .foregroundStyle(.green)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Converse").font(.headline)
                    status(context)
                        .font(.subheadline.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                Spacer()
                muteButton(context)
                endButton
            }
            .padding()
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    Label("Converse", systemImage: "phone.fill")
                }
                DynamicIslandExpandedRegion(.trailing) {
                    status(context).monospacedDigit()
                }
                DynamicIslandExpandedRegion(.bottom) {
                    HStack {
                        muteButton(context)
                        Spacer()
                        endButton
                    }
                }
            } compactLeading: {
                Image(systemName: context.state.isMuted ? "mic.slash.fill" : "phone.fill")
                    .foregroundStyle(.green)
            } compactTrailing: {
                timer(context).monospacedDigit().frame(maxWidth: 44)
            } minimal: {
                Image(systemName: context.state.isMuted ? "mic.slash.fill" : "phone.fill")
                    .foregroundStyle(.green)
            }
        }
    }

    @ViewBuilder
    private func status(_ context: ActivityViewContext<ConverseCallAttributes>) -> some View {
        if context.state.isReconnecting { Text("Reconnecting") } else { timer(context) }
    }

    private func timer(_ context: ActivityViewContext<ConverseCallAttributes>) -> Text {
        Text(timerInterval: context.attributes.startedAt...Date.distantFuture, countsDown: false)
    }

    private func muteButton(_ context: ActivityViewContext<ConverseCallAttributes>) -> some View {
        let muted = context.state.isMuted
        return Button(intent: SetMutedIntent(muted: !muted)) {
            Image(systemName: muted ? "mic.slash.fill" : "mic.fill")
        }
        .tint(muted ? .orange : .gray)
        .accessibilityLabel(muted ? "Unmute" : "Mute")
    }

    private var endButton: some View {
        Button(intent: EndCallIntent()) {
            Image(systemName: "phone.down.fill")
        }
        .tint(.red)
        .accessibilityLabel("End call")
    }
}
