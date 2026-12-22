import Foundation

public enum AnnotationColor: String, Codable, Sendable, CaseIterable, Identifiable {
    case yellow
    case green
    case blue
    case pink

    public var id: String { rawValue }

    public var displayName: String {
        rawValue.capitalized
    }
}

public struct BookAnnotation: Identifiable, Codable, Sendable, Equatable {
    public let id: UUID
    public let locator: ReadingLocator
    public var quote: String
    public var note: String
    public var color: AnnotationColor
    public var chapterTitle: String?
    public var textOffset: Int?
    public var textLength: Int?
    public let createdAt: Date
    public var updatedAt: Date

    public init(
        id: UUID = UUID(),
        locator: ReadingLocator,
        quote: String,
        note: String = "",
        color: AnnotationColor = .yellow,
        chapterTitle: String? = nil,
        textOffset: Int? = nil,
        textLength: Int? = nil,
        createdAt: Date = Date(),
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.locator = locator
        self.quote = quote
        self.note = note
        self.color = color
        self.chapterTitle = chapterTitle
        self.textOffset = textOffset
        self.textLength = textLength
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }
}

public enum ImageColorMode: String, Codable, Sendable, CaseIterable, Identifiable {
    case normal
    case sepia
    case darkInvert
    case grayscale

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .normal: return "Normal"
        case .sepia: return "Sepia"
        case .darkInvert: return "Dark Invert"
        case .grayscale: return "Grayscale"
        }
    }
}

public struct ImagePreviewFilter: Codable, Sendable, Equatable {
    public var colorMode: ImageColorMode
    public var brightness: Double
    public var contrast: Double

    public init(
        colorMode: ImageColorMode = .normal,
        brightness: Double = 0,
        contrast: Double = 1.0
    ) {
        self.colorMode = colorMode
        self.brightness = brightness.isFinite ? min(0.5, max(-0.5, brightness)) : 0
        self.contrast = contrast.isFinite ? min(2.0, max(0.5, contrast)) : 1.0
    }

    private enum CodingKeys: String, CodingKey {
        case colorMode, brightness, contrast
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let mode = try c.decodeIfPresent(ImageColorMode.self, forKey: .colorMode) ?? .normal
        let b = try c.decodeIfPresent(Double.self, forKey: .brightness) ?? 0
        let ct = try c.decodeIfPresent(Double.self, forKey: .contrast) ?? 1.0
        self.init(colorMode: mode, brightness: b, contrast: ct)
    }

    public static let `default` = ImagePreviewFilter()

    public var isIdentity: Bool {
        colorMode == .normal && abs(brightness) < 0.001 && abs(contrast - 1.0) < 0.001
    }
}

public enum AnnotationExporter {
    public static func exportMarkdown(
        metadata: DocumentMetadata,
        annotations: [BookAnnotation],
        bookmarks: [BookBookmark]
    ) -> String {
        var lines: [String] = []
        lines.append("# \(metadata.title)")
        if let author = metadata.author, !author.isEmpty {
            lines.append("**Author:** \(author)")
        }
        if let series = metadata.series, !series.isEmpty {
            let vol = metadata.volume.map { " (Vol. \($0))" } ?? ""
            lines.append("**Series:** \(series)\(vol)")
        }
        lines.append("**Format:** \(metadata.format.displayName)")
        lines.append("")

        let formatter = ISO8601DateFormatter()

        if !annotations.isEmpty {
            lines.append("## Highlights & Notes")
            lines.append("")
            for item in annotations {
                let locLabel = locationLabel(for: item.locator, chapterTitle: item.chapterTitle)
                lines.append("### \(locLabel) · \(item.color.displayName)")
                if !item.quote.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    let quoted = item.quote
                        .split(separator: "\n", omittingEmptySubsequences: false)
                        .map { "> \($0)" }
                        .joined(separator: "\n")
                    lines.append(quoted)
                }
                if !item.note.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    lines.append("")
                    lines.append(item.note)
                }
                lines.append("")
                lines.append("_Updated \(formatter.string(from: item.updatedAt))_")
                lines.append("")
            }
        }

        if !bookmarks.isEmpty {
            lines.append("## Bookmarks")
            lines.append("")
            for bm in bookmarks {
                let locLabel = locationLabel(for: bm.locator, chapterTitle: nil)
                if let note = bm.note, !note.isEmpty {
                    lines.append("- **\(bm.title)** (\(locLabel)) — \(note)")
                } else {
                    lines.append("- **\(bm.title)** (\(locLabel))")
                }
            }
            lines.append("")
        }

        if annotations.isEmpty && bookmarks.isEmpty {
            lines.append("_No notes or bookmarks yet._")
            lines.append("")
        }

        return lines.joined(separator: "\n")
    }

    private static func locationLabel(for locator: ReadingLocator, chapterTitle: String?) -> String {
        switch locator {
        case .image(_, let idx):
            return "Page \(idx + 1)"
        case .pdf(let pageIndex, _):
            return "Page \(pageIndex + 1)"
        case .epub(let href, _, _, let progression):
            let pct: String
            if let progression, progression.isFinite {
                let clamped = min(1.0, max(0.0, progression))
                pct = " (\(Int((clamped * 100).rounded()))%)"
            } else {
                pct = ""
            }
            let base = (chapterTitle?.isEmpty == false) ? (chapterTitle ?? "") : (href as NSString).lastPathComponent
            return "\(base)\(pct)"
        }
    }
}
