@preconcurrency import AppKit
import Foundation

public struct EPUBReaderPalette: Equatable, Sendable {
    public let theme: ReaderTheme

    public init(theme: ReaderTheme, systemIsDark: Bool) {
        self.theme = theme == .system ? (systemIsDark ? .dark : .paper) : theme
    }

    public var isDark: Bool { theme == .dark || theme == .oled }
    public var backgroundColor: NSColor { Self.color(hex: theme.backgroundHex) }
    public var foregroundColor: NSColor { Self.color(hex: theme.textHex) }

    private static func color(hex: String) -> NSColor {
        let rgb = UInt32(hex.dropFirst(), radix: 16) ?? 0
        return NSColor(
            srgbRed: CGFloat((rgb >> 16) & 255) / 255,
            green: CGFloat((rgb >> 8) & 255) / 255,
            blue: CGFloat(rgb & 255) / 255,
            alpha: 1
        )
    }
}
