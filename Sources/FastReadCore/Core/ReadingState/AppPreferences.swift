import Foundation

public struct AppPreferencesData: Codable, Sendable, Equatable {
    public var schemaVersion: Int
    public var globalTypography: TypographySettings
    public var defaultLayout: ReadingLayout
    public var defaultCoverStandalone: Bool
    public var lastExportDirectoryPath: String?
    public var lastExportDirectoryBookmark: Data?
    public var lastExportFormat: String
    public var lastExportJPEGQuality: Double
    public var lastExportPDFDPI: Double
    public var lastExportGutter: Int

    public init(
        schemaVersion: Int = 1,
        globalTypography: TypographySettings = .default,
        defaultLayout: ReadingLayout = .singlePage,
        defaultCoverStandalone: Bool = true,
        lastExportDirectoryPath: String? = nil,
        lastExportDirectoryBookmark: Data? = nil,
        lastExportFormat: String = "png",
        lastExportJPEGQuality: Double = 0.92,
        lastExportPDFDPI: Double = 300,
        lastExportGutter: Int = 0
    ) {
        self.schemaVersion = schemaVersion
        self.globalTypography = globalTypography
        self.defaultLayout = defaultLayout
        self.defaultCoverStandalone = defaultCoverStandalone
        self.lastExportDirectoryPath = lastExportDirectoryPath
        self.lastExportDirectoryBookmark = lastExportDirectoryBookmark
        self.lastExportFormat = lastExportFormat
        self.lastExportJPEGQuality = lastExportJPEGQuality
        self.lastExportPDFDPI = lastExportPDFDPI
        self.lastExportGutter = lastExportGutter
    }
}

@MainActor
public final class AppPreferences {
    public static let shared = AppPreferences()

    private let defaults: UserDefaults
    private let storageKey = "com.fastread.preferences.v1"

    public var data: AppPreferencesData {
        didSet { save() }
    }

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if let raw = defaults.data(forKey: storageKey),
           let decoded = try? JSONDecoder().decode(AppPreferencesData.self, from: raw),
           decoded.schemaVersion == 1 {
            self.data = decoded
        } else {
            self.data = AppPreferencesData()
        }
    }

    public func resetToDefaults() {
        data = AppPreferencesData()
    }

    private func save() {
        if let encoded = try? JSONEncoder().encode(data) {
            defaults.set(encoded, forKey: storageKey)
        }
    }
}
