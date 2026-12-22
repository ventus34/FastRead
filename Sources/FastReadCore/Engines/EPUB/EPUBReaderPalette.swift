import Foundation

public struct EPUBReaderPalette: Equatable, Sendable {
    public let theme: ReaderTheme

    public init(theme: ReaderTheme, systemIsDark: Bool) {
        self.theme = theme == .system ? (systemIsDark ? .dark : .paper) : theme
    }

    public var isDark: Bool { theme == .dark || theme == .oled }
    public var backgroundRGBA: RGBAColor { Self.rgba(hex: theme.backgroundHex, fallback: .white) }
    public var foregroundRGBA: RGBAColor { Self.rgba(hex: theme.textHex, fallback: .black) }

    private static func rgba(hex: String, fallback: RGBAColor) -> RGBAColor {
        guard hex.hasPrefix("#"), hex.count == 7,
              let rgb = UInt32(hex.dropFirst(), radix: 16) else {
            return fallback
        }
        return RGBAColor(
            red: Double((rgb >> 16) & 255) / 255.0,
            green: Double((rgb >> 8) & 255) / 255.0,
            blue: Double(rgb & 255) / 255.0,
            alpha: 1.0
        )
    }
}
