import Foundation
import Observation

public struct AppPreferencesData: Codable, Sendable, Equatable {
    public var schemaVersion: Int
    public var globalTypography: TypographySettings
    public var defaultLayout: ReadingLayout
    public var defaultCoverStandalone: Bool
    public var defaultUniformMarginCrop: Bool
    public var clickEdgesToTurnPages: Bool
    public var reopenLastSession: Bool
    public var lastOpenDocumentPaths: [String]
    public var lastOpenDocumentBookmarks: [String: Data]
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
        defaultUniformMarginCrop: Bool = false,
        clickEdgesToTurnPages: Bool = false,
        reopenLastSession: Bool = false,
        lastOpenDocumentPaths: [String] = [],
        lastOpenDocumentBookmarks: [String: Data] = [:],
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
        self.defaultUniformMarginCrop = defaultUniformMarginCrop
        self.clickEdgesToTurnPages = clickEdgesToTurnPages
        self.reopenLastSession = reopenLastSession
        self.lastOpenDocumentPaths = lastOpenDocumentPaths
        self.lastOpenDocumentBookmarks = lastOpenDocumentBookmarks
        self.lastExportDirectoryPath = lastExportDirectoryPath
        self.lastExportDirectoryBookmark = lastExportDirectoryBookmark
        self.lastExportFormat = lastExportFormat
        self.lastExportJPEGQuality = lastExportJPEGQuality
        self.lastExportPDFDPI = lastExportPDFDPI
        self.lastExportGutter = lastExportGutter
    }

    private enum CodingKeys: String, CodingKey {
        case schemaVersion, globalTypography, defaultLayout, defaultCoverStandalone
        case defaultUniformMarginCrop, clickEdgesToTurnPages, reopenLastSession
        case lastOpenDocumentPaths, lastOpenDocumentBookmarks
        case lastExportDirectoryPath, lastExportDirectoryBookmark
        case lastExportFormat, lastExportJPEGQuality, lastExportPDFDPI, lastExportGutter
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = try c.decodeIfPresent(Int.self, forKey: .schemaVersion) ?? 1
        globalTypography = try c.decodeIfPresent(TypographySettings.self, forKey: .globalTypography) ?? .default
        defaultLayout = try c.decodeIfPresent(ReadingLayout.self, forKey: .defaultLayout) ?? .singlePage
        defaultCoverStandalone = try c.decodeIfPresent(Bool.self, forKey: .defaultCoverStandalone) ?? true
        defaultUniformMarginCrop = try c.decodeIfPresent(Bool.self, forKey: .defaultUniformMarginCrop) ?? false
        clickEdgesToTurnPages = try c.decodeIfPresent(Bool.self, forKey: .clickEdgesToTurnPages) ?? false
        reopenLastSession = try c.decodeIfPresent(Bool.self, forKey: .reopenLastSession) ?? false
        lastOpenDocumentPaths = try c.decodeIfPresent([String].self, forKey: .lastOpenDocumentPaths) ?? []
        lastOpenDocumentBookmarks = try c.decodeIfPresent([String: Data].self, forKey: .lastOpenDocumentBookmarks) ?? [:]
        lastExportDirectoryPath = try c.decodeIfPresent(String.self, forKey: .lastExportDirectoryPath)
        lastExportDirectoryBookmark = try c.decodeIfPresent(Data.self, forKey: .lastExportDirectoryBookmark)
        lastExportFormat = try c.decodeIfPresent(String.self, forKey: .lastExportFormat) ?? "png"
        let rawQuality = try c.decodeIfPresent(Double.self, forKey: .lastExportJPEGQuality) ?? 0.92
        lastExportJPEGQuality = rawQuality.isFinite ? min(1.0, max(0.4, rawQuality)) : 0.92
        let rawDPI = try c.decodeIfPresent(Double.self, forKey: .lastExportPDFDPI) ?? 300
        let supportedDPI: Set<Double> = [72, 150, 300, 600]
        lastExportPDFDPI = (rawDPI.isFinite && supportedDPI.contains(rawDPI)) ? rawDPI : 300
        let rawGutter = try c.decodeIfPresent(Int.self, forKey: .lastExportGutter) ?? 0
        lastExportGutter = min(400, max(0, rawGutter))
    }
}

@MainActor
@Observable
public final class AppPreferences {
    public static let shared = AppPreferences()
    public static let globalTypographyDidChangeNotification = Notification.Name("com.fastread.globalTypographyDidChange")

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let storageKey = "com.fastread.preferences.v1"
    @ObservationIgnored private let backupKey = "com.fastread.preferences.v1.backup"
    @ObservationIgnored private var saveTask: Task<Void, Never>?
    @ObservationIgnored private var canOverwriteStorage = true

    public var data: AppPreferencesData {
        didSet {
            if oldValue.globalTypography != data.globalTypography {
                NotificationCenter.default.post(name: Self.globalTypographyDidChangeNotification, object: self)
            }
            scheduleSave()
        }
    }

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if let raw = defaults.data(forKey: storageKey) {
            if let decoded = try? JSONDecoder().decode(AppPreferencesData.self, from: raw) {
                if decoded.schemaVersion == 1 {
                    self.data = decoded
                } else {
                    self.data = AppPreferencesData()
                    self.canOverwriteStorage = false
                }
            } else {
                defaults.set(raw, forKey: backupKey)
                self.data = AppPreferencesData()
            }
        } else {
            self.data = AppPreferencesData()
        }
    }

    public func resetToDefaults() {
        canOverwriteStorage = true
        data = AppPreferencesData()
        flushNow()
    }

    public func flushNow() {
        saveTask?.cancel()
        saveTask = nil
        save()
    }

    private func scheduleSave() {
        saveTask?.cancel()
        saveTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(200))
            guard !Task.isCancelled, let self else { return }
            self.save()
        }
    }

    private func save() {
        guard canOverwriteStorage else { return }
        if let encoded = try? JSONEncoder().encode(data) {
            defaults.set(encoded, forKey: storageKey)
        }
    }
}
