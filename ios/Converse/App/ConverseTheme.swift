import SwiftUI

enum ConverseTheme {
    static let background = Color(hex: 0x0E1116)
    static let surface = Color(hex: 0x171B22)
    static let raised = Color(hex: 0x1A1F27)
    static let separator = Color(hex: 0x262C36)
    static let text = Color(hex: 0xF2F4F7)
    static let secondary = Color(hex: 0x9AA3B2)
    static let tertiary = Color(hex: 0x8A93A3)
    static let liveGreen = Color(hex: 0x3DDC97)
    static let onGreen = Color(hex: 0x08140E)
    static let replyBlue = Color(hex: 0x7AB8FF)
    static let endRed = Color(hex: 0xFF5A4E)
    static let errorSurface = Color(hex: 0x2A1715)
    static let errorText = Color(hex: 0xFFD5CF)
    static let idleOrb = Color(hex: 0x2A313C)
    static let waitingOrb = Color(hex: 0x5B6F8A)
}

extension Color {
    init(hex: UInt32) {
        self.init(
            .sRGB,
            red: Double((hex >> 16) & 0xFF) / 255,
            green: Double((hex >> 8) & 0xFF) / 255,
            blue: Double(hex & 0xFF) / 255,
            opacity: 1
        )
    }
}
