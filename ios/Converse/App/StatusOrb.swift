import SwiftUI

struct StatusOrb: View {
    enum Kind: Equatable {
        case idle, listening(rings: Bool), waiting, playing, muted
    }

    let kind: Kind
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var animate = false

    var body: some View {
        ZStack {
            switch kind {
            case .idle:
                halo(ConverseTheme.idleOrb)
                circle(96, ConverseTheme.idleOrb)
            case .muted:
                halo(ConverseTheme.idleOrb)
                circle(96, ConverseTheme.idleOrb)
                Image(systemName: "mic.slash")
                    .font(.system(size: 36, weight: .medium))
                    .foregroundStyle(ConverseTheme.secondary)
            case .waiting:
                circle(96, ConverseTheme.waitingOrb)
                    .scaleEffect(animate && !reduceMotion ? 1.08 : 1)
                    .opacity(animate && !reduceMotion ? 1 : 0.8)
                    .animation(repeating(2.4), value: animate)
            case .listening(let rings):
                if rings {
                    ring(delay: 0)
                    ring(delay: 1.2)
                }
                Circle()
                    .fill(RadialGradient(
                        colors: [ConverseTheme.liveGreen, ConverseTheme.liveGreen.opacity(0.7)],
                        center: .center, startRadius: 4, endRadius: 60))
                    .frame(width: 112, height: 112)
                    .shadow(color: ConverseTheme.liveGreen.opacity(0.5), radius: 24)
            case .playing:
                HStack(spacing: 10) {
                    ForEach(Array([40.0, 72, 100, 64, 36].enumerated()), id: \.offset) { index, height in
                        Capsule()
                            .fill(ConverseTheme.replyBlue)
                            .frame(width: 8, height: height)
                            .scaleEffect(y: animate && !reduceMotion ? 0.45 : 1)
                            .animation(
                                reduceMotion ? nil : .easeInOut(duration: 0.7)
                                    .repeatForever(autoreverses: true)
                                    .delay(Double(index) * 0.12),
                                value: animate)
                    }
                }
            }
        }
        .frame(width: 200, height: 200)
        .onAppear { animate = true }
    }

    private func repeating(_ seconds: Double) -> Animation? {
        reduceMotion ? nil : .easeInOut(duration: seconds).repeatForever(autoreverses: true)
    }

    private func circle(_ size: CGFloat, _ color: Color) -> some View {
        Circle().fill(color).frame(width: size, height: size)
    }

    private func halo(_ color: Color) -> some View {
        Circle()
            .fill(color.opacity(0.35))
            .frame(width: 96, height: 96)
            .scaleEffect(animate && !reduceMotion ? 1.6 : 1.2)
            .opacity(animate && !reduceMotion ? 0.2 : 0.6)
            .animation(repeating(3), value: animate)
    }

    private func ring(delay: Double) -> some View {
        Circle()
            .stroke(ConverseTheme.liveGreen.opacity(reduceMotion ? 0.3 : (animate ? 0 : 0.6)), lineWidth: 2)
            .frame(width: 112, height: 112)
            .scaleEffect(reduceMotion ? (delay == 0 ? 1.3 : 1.6) : (animate ? 1.8 : 1))
            .animation(
                reduceMotion ? nil : .easeOut(duration: 2.4).repeatForever(autoreverses: false).delay(delay),
                value: animate)
    }
}
