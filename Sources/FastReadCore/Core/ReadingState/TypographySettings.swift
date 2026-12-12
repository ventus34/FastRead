import Foundation

public enum ReaderTheme: String, Codable, Sendable, CaseIterable, Identifiable {
    case system
    case paper
    case sepia
    case dark
    case oled

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .system: return "System"
        case .paper: return "Paper"
        case .sepia: return "Sepia"
        case .dark: return "Dark"
        case .oled: return "OLED"
        }
    }

    public var backgroundHex: String {
        switch self {
        case .system: return "transparent"
        case .paper: return "#FAF8F3"
        case .sepia: return "#F4ECD8"
        case .dark: return "#1E1F22"
        case .oled: return "#000000"
        }
    }

    public var textHex: String {
        switch self {
        case .system: return "inherit"
        case .paper: return "#1D1D1F"
        case .sepia: return "#3B2F23"
        case .dark: return "#E3E5E8"
        case .oled: return "#D8DADC"
        }
    }

    public var linkHex: String {
        switch self {
        case .system: return "inherit"
        case .paper: return "#0A58CA"
        case .sepia: return "#8A4B14"
        case .dark: return "#6EA8FE"
        case .oled: return "#6EA8FE"
        }
    }

    public var surfaceHex: String {
        switch self {
        case .system: return "rgba(127, 127, 127, 0.12)"
        case .paper: return "#EFECE4"
        case .sepia: return "#E8DEC6"
        case .dark: return "#2A2C30"
        case .oled: return "#141517"
        }
    }
}

public enum TextAlignmentMode: String, Codable, Sendable, CaseIterable, Identifiable {
    case publisher
    case left
    case justified

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .publisher: return "Publisher"
        case .left: return "Left"
        case .justified: return "Justified"
        }
    }

    public var cssValue: String? {
        switch self {
        case .publisher: return nil
        case .left: return "left"
        case .justified: return "justify"
        }
    }
}

public struct TypographySettings: Codable, Sendable, Equatable {
    public var fontFamily: String?
    public var fontSize: Double
    public var lineHeight: Double
    public var paragraphSpacing: Double
    public var horizontalMargin: Double
    public var verticalMargin: Double
    public var maxColumnWidth: Double
    public var alignment: TextAlignmentMode
    public var hyphenation: Bool
    public var theme: ReaderTheme
    public var overridePublisherStyles: Bool
    public var twoColumnPaginated: Bool

    public init(
        fontFamily: String? = nil,
        fontSize: Double = 18,
        lineHeight: Double = 1.55,
        paragraphSpacing: Double = 10,
        horizontalMargin: Double = 48,
        verticalMargin: Double = 32,
        maxColumnWidth: Double = 680,
        alignment: TextAlignmentMode = .publisher,
        hyphenation: Bool = false,
        theme: ReaderTheme = .system,
        overridePublisherStyles: Bool = false,
        twoColumnPaginated: Bool = false
    ) {
        self.fontFamily = fontFamily
        self.fontSize = fontSize
        self.lineHeight = lineHeight
        self.paragraphSpacing = paragraphSpacing
        self.horizontalMargin = horizontalMargin
        self.verticalMargin = verticalMargin
        self.maxColumnWidth = maxColumnWidth
        self.alignment = alignment
        self.hyphenation = hyphenation
        self.theme = theme
        self.overridePublisherStyles = overridePublisherStyles
        self.twoColumnPaginated = twoColumnPaginated
    }

    public static let `default` = TypographySettings()
}
