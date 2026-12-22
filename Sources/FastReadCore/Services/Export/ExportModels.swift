import Foundation
import UniformTypeIdentifiers

public enum ExportOperation: String, Codable, Sendable, CaseIterable, Identifiable {
    case original
    case renderedPage
    case spread

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .original: return "Export Original"
        case .renderedPage: return "Export Rendered Page"
        case .spread: return "Export Spread"
        }
    }
}

public enum ExportImageFormat: String, Codable, Sendable, CaseIterable, Identifiable {
    case original
    case png
    case jpeg
    case tiff

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .original: return "Original"
        case .png: return "PNG"
        case .jpeg: return "JPEG"
        case .tiff: return "TIFF"
        }
    }

    public var fileExtension: String {
        switch self {
        case .original: return ""
        case .png: return "png"
        case .jpeg: return "jpg"
        case .tiff: return "tiff"
        }
    }

    public var utType: UTType? {
        switch self {
        case .original: return nil
        case .png: return .png
        case .jpeg: return .jpeg
        case .tiff: return .tiff
        }
    }
}

public enum SpreadScalingMode: String, Codable, Sendable, CaseIterable, Identifiable {
    case preserveSourceResolution
    case matchMaxHeight
    case matchMinHeight

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .preserveSourceResolution: return "Preserve Source Resolution"
        case .matchMaxHeight: return "Match Larger Height"
        case .matchMinHeight: return "Match Smaller Height"
        }
    }
}

public enum SpreadVerticalAlignment: String, Codable, Sendable, CaseIterable, Identifiable {
    case top
    case center
    case bottom

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .top: return "Top"
        case .center: return "Center"
        case .bottom: return "Bottom"
        }
    }
}

public struct EdgeInsetsPx: Codable, Sendable, Equatable {
    public var top: Int
    public var left: Int
    public var bottom: Int
    public var right: Int

    public init(top: Int = 0, left: Int = 0, bottom: Int = 0, right: Int = 0) {
        self.top = max(0, top)
        self.left = max(0, left)
        self.bottom = max(0, bottom)
        self.right = max(0, right)
    }

    private enum CodingKeys: String, CodingKey {
        case top, left, bottom, right
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            top: try c.decodeIfPresent(Int.self, forKey: .top) ?? 0,
            left: try c.decodeIfPresent(Int.self, forKey: .left) ?? 0,
            bottom: try c.decodeIfPresent(Int.self, forKey: .bottom) ?? 0,
            right: try c.decodeIfPresent(Int.self, forKey: .right) ?? 0
        )
    }

    public static let zero = EdgeInsetsPx()
}

public struct RGBAColor: Codable, Sendable, Equatable {
    public var red: Double
    public var green: Double
    public var blue: Double
    public var alpha: Double

    public init(red: Double, green: Double, blue: Double, alpha: Double = 1.0) {
        self.red = red.isFinite ? min(1, max(0, red)) : 0
        self.green = green.isFinite ? min(1, max(0, green)) : 0
        self.blue = blue.isFinite ? min(1, max(0, blue)) : 0
        self.alpha = alpha.isFinite ? min(1, max(0, alpha)) : 1
    }

    private enum CodingKeys: String, CodingKey {
        case red, green, blue, alpha
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            red: try c.decodeIfPresent(Double.self, forKey: .red) ?? 0,
            green: try c.decodeIfPresent(Double.self, forKey: .green) ?? 0,
            blue: try c.decodeIfPresent(Double.self, forKey: .blue) ?? 0,
            alpha: try c.decodeIfPresent(Double.self, forKey: .alpha) ?? 1
        )
    }

    public static let white = RGBAColor(red: 1, green: 1, blue: 1, alpha: 1)
    public static let black = RGBAColor(red: 0, green: 0, blue: 0, alpha: 1)
    public static let transparent = RGBAColor(red: 1, green: 1, blue: 1, alpha: 0)
}

public struct SpreadCompositionOptions: Sendable, Equatable {
    public var gutterPixels: Int
    public var scalingMode: SpreadScalingMode
    public var alignment: SpreadVerticalAlignment
    public var backgroundColor: RGBAColor
    public var leftCrop: EdgeInsetsPx
    public var rightCrop: EdgeInsetsPx

    public init(
        gutterPixels: Int = 0,
        scalingMode: SpreadScalingMode = .preserveSourceResolution,
        alignment: SpreadVerticalAlignment = .center,
        backgroundColor: RGBAColor = .white,
        leftCrop: EdgeInsetsPx = .zero,
        rightCrop: EdgeInsetsPx = .zero
    ) {
        self.gutterPixels = max(0, gutterPixels)
        self.scalingMode = scalingMode
        self.alignment = alignment
        self.backgroundColor = backgroundColor
        self.leftCrop = leftCrop
        self.rightCrop = rightCrop
    }
}

public enum ExportNaming {
    public static func sanitizeBookTitle(_ raw: String) -> String {
        let collapsedWhitespace = raw
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: "_")
        let base = collapsedWhitespace.isEmpty ? "Book" : collapsedWhitespace
        var invalid = CharacterSet(charactersIn: "/\\:?%*|\"<>")
        invalid.formUnion(.controlCharacters)
        invalid.formUnion(.illegalCharacters)
        let parts = base.components(separatedBy: invalid)
        var cleaned = parts.joined(separator: "_")
        while cleaned.hasPrefix(".") {
            cleaned.removeFirst()
        }
        cleaned = cleaned.trimmingCharacters(in: CharacterSet(charactersIn: " "))
        if cleaned.utf8.count > 120 {
            var truncated = ""
            var bytes = 0
            for ch in cleaned {
                let chBytes = ch.utf8.count
                if bytes + chBytes > 120 { break }
                truncated.append(ch)
                bytes += chBytes
            }
            cleaned = truncated.trimmingCharacters(in: CharacterSet(charactersIn: " ._"))
        }
        return cleaned.isEmpty ? "Book" : cleaned
    }

    private static func cleanExtension(_ ext: String) -> String {
        ext.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "/", with: "")
            .replacingOccurrences(of: "\\", with: "")
            .replacingOccurrences(of: "\0", with: "")
            .trimmingCharacters(in: CharacterSet(charactersIn: "."))
    }

    public static func singlePageFilename(bookTitle: String, oneBasedPage: Int, fileExtension: String) -> String {
        let name = sanitizeBookTitle(bookTitle)
        let ext = cleanExtension(fileExtension)
        let padded = String(format: "%04d", max(1, oneBasedPage))
        return ext.isEmpty ? "\(name)_p\(padded)" : "\(name)_p\(padded).\(ext)"
    }

    /// Logical page numbers in filename (e.g. `Book_Name_p0042-0043.png`) regardless of RTL/LTR visual placement.
    public static func spreadFilename(bookTitle: String, logicalFirstOneBased: Int, logicalSecondOneBased: Int, fileExtension: String) -> String {
        let name = sanitizeBookTitle(bookTitle)
        let ext = cleanExtension(fileExtension)
        let p1 = String(format: "%04d", max(1, logicalFirstOneBased))
        let p2 = String(format: "%04d", max(1, logicalSecondOneBased))
        return ext.isEmpty ? "\(name)_p\(p1)-\(p2)" : "\(name)_p\(p1)-\(p2).\(ext)"
    }

    public static func illustrationFilename(bookTitle: String, oneBasedIndex: Int, fileExtension: String) -> String {
        let name = sanitizeBookTitle(bookTitle)
        let ext = cleanExtension(fileExtension)
        let padded = String(format: "%03d", max(1, oneBasedIndex))
        return ext.isEmpty ? "\(name)_illustration_\(padded)" : "\(name)_illustration_\(padded).\(ext)"
    }

    public static func uniqueFileURL(in directory: URL, filename: String) -> URL {
        var counter = 0
        while true {
            let candidate = fileURL(in: directory, filename: filename, suffix: counter)
            if !FileManager.default.fileExists(atPath: candidate.path) {
                return candidate
            }
            counter += 1
        }
    }

    static func fileURL(in directory: URL, filename: String, suffix: Int) -> URL {
        guard suffix > 0 else { return directory.appendingPathComponent(filename) }
        let name = filename as NSString
        let stem = name.deletingPathExtension
        let ext = name.pathExtension
        let suffixed = ext.isEmpty ? "\(stem)_\(suffix)" : "\(stem)_\(suffix).\(ext)"
        return directory.appendingPathComponent(suffixed)
    }
}
