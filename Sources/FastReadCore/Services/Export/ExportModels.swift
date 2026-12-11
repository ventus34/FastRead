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

    public static let zero = EdgeInsetsPx()
}

public struct RGBAColor: Codable, Sendable, Equatable {
    public var red: Double
    public var green: Double
    public var blue: Double
    public var alpha: Double

    public init(red: Double, green: Double, blue: Double, alpha: Double = 1.0) {
        self.red = min(1, max(0, red))
        self.green = min(1, max(0, green))
        self.blue = min(1, max(0, blue))
        self.alpha = min(1, max(0, alpha))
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
        return cleaned.isEmpty ? "Book" : cleaned
    }

    public static func singlePageFilename(bookTitle: String, oneBasedPage: Int, fileExtension: String) -> String {
        let name = sanitizeBookTitle(bookTitle)
        let padded = String(format: "%04d", max(1, oneBasedPage))
        return fileExtension.isEmpty ? "\(name)_p\(padded)" : "\(name)_p\(padded).\(fileExtension)"
    }

    /// Logical page numbers in filename (e.g. `Book_Name_p0042-0043.png`) regardless of RTL/LTR visual placement.
    public static func spreadFilename(bookTitle: String, logicalFirstOneBased: Int, logicalSecondOneBased: Int, fileExtension: String) -> String {
        let name = sanitizeBookTitle(bookTitle)
        let p1 = String(format: "%04d", max(1, logicalFirstOneBased))
        let p2 = String(format: "%04d", max(1, logicalSecondOneBased))
        return fileExtension.isEmpty ? "\(name)_p\(p1)-\(p2)" : "\(name)_p\(p1)-\(p2).\(fileExtension)"
    }

    public static func illustrationFilename(bookTitle: String, oneBasedIndex: Int, fileExtension: String) -> String {
        let name = sanitizeBookTitle(bookTitle)
        let padded = String(format: "%03d", max(1, oneBasedIndex))
        return fileExtension.isEmpty ? "\(name)_illustration_\(padded)" : "\(name)_illustration_\(padded).\(fileExtension)"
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
