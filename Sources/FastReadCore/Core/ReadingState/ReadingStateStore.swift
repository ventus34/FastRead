import Foundation

public struct DocumentReadingState: Codable, Sendable, Equatable {
    public var schemaVersion: Int
    public var canonicalPath: String
    public var title: String
    public var format: DocumentFormat
    public var fileSize: UInt64
    public var contentFingerprint: String
    public var securityScopedBookmark: Data?
    public var lastOpenedAt: Date
    public var locator: ReadingLocator
    public var direction: ReadingDirection
    public var layout: ReadingLayout
    public var coverIsStandalone: Bool
    public var pairingShift: Bool
    public var wideSpreadOverrides: [Int: Bool]
    public var zoomMode: ZoomMode
    public var cropWhiteMargins: Bool
    public var bookmarks: [BookBookmark]
    public var customTypography: TypographySettings?

    public init(
        schemaVersion: Int = 1,
        canonicalPath: String,
        title: String,
        format: DocumentFormat,
        fileSize: UInt64,
        contentFingerprint: String,
        securityScopedBookmark: Data? = nil,
        lastOpenedAt: Date = Date(),
        locator: ReadingLocator,
        direction: ReadingDirection,
        layout: ReadingLayout,
        coverIsStandalone: Bool = true,
        pairingShift: Bool = false,
        wideSpreadOverrides: [Int: Bool] = [:],
        zoomMode: ZoomMode = .fitPage,
        cropWhiteMargins: Bool = false,
        bookmarks: [BookBookmark] = [],
        customTypography: TypographySettings? = nil
    ) {
        self.schemaVersion = schemaVersion
        self.canonicalPath = canonicalPath
        self.title = title
        self.format = format
        self.fileSize = fileSize
        self.contentFingerprint = contentFingerprint
        self.securityScopedBookmark = securityScopedBookmark
        self.lastOpenedAt = lastOpenedAt
        self.locator = locator
        self.direction = direction
        self.layout = layout
        self.coverIsStandalone = coverIsStandalone
        self.pairingShift = pairingShift
        self.wideSpreadOverrides = wideSpreadOverrides
        self.zoomMode = zoomMode
        self.cropWhiteMargins = cropWhiteMargins
        self.bookmarks = bookmarks
        self.customTypography = customTypography
    }
}

public struct RecentDocumentEntry: Codable, Sendable, Equatable, Identifiable {
    public var id: String { canonicalPath }
    public let canonicalPath: String
    public let title: String
    public let format: DocumentFormat
    public let lastOpenedAt: Date
    public let securityScopedBookmark: Data?

    public init(
        canonicalPath: String,
        title: String,
        format: DocumentFormat,
        lastOpenedAt: Date = Date(),
        securityScopedBookmark: Data? = nil
    ) {
        self.canonicalPath = canonicalPath
        self.title = title
        self.format = format
        self.lastOpenedAt = lastOpenedAt
        self.securityScopedBookmark = securityScopedBookmark
    }
}

private struct ReadingStateDatabase: Codable, Sendable {
    var schemaVersion: Int = 1
    var recentDocuments: [RecentDocumentEntry] = []
    var documents: [String: DocumentReadingState] = [:]
}

public actor ReadingStateStore {
    public static let shared = ReadingStateStore()
    public static let didChangeNotification = Notification.Name("com.fastread.readingStateDidChange")

    private let fileURL: URL
    private let maxRecentCount: Int
    private var cache: ReadingStateDatabase?

    public init(fileURL: URL? = nil, maxRecentCount: Int = 25) {
        if let fileURL {
            self.fileURL = fileURL
        } else {
            let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            self.fileURL = appSupport
                .appendingPathComponent("FastRead", isDirectory: true)
                .appendingPathComponent("reading-state.json")
        }
        self.maxRecentCount = maxRecentCount
    }

    /// Loads saved state ONLY if the document identity (size + content fingerprint) still matches.
    /// If another file was placed at the same path, returns `nil` to avoid restoring an invalid locator.
    public func state(for identity: DocumentIdentity) -> DocumentReadingState? {
        let db = loadDatabase()
        guard let saved = db.documents[identity.stateKey] else { return nil }
        guard saved.fileSize == identity.fileSize,
              saved.contentFingerprint == identity.contentFingerprint else {
            return nil
        }
        return saved
    }

    public func saveState(_ state: DocumentReadingState) throws {
        var db = loadDatabase()
        db.documents[state.canonicalPath] = state
        db.recentDocuments.removeAll { $0.canonicalPath == state.canonicalPath }
        db.recentDocuments.insert(
            RecentDocumentEntry(
                canonicalPath: state.canonicalPath,
                title: state.title,
                format: state.format,
                lastOpenedAt: state.lastOpenedAt,
                securityScopedBookmark: state.securityScopedBookmark
            ),
            at: 0
        )
        if db.recentDocuments.count > maxRecentCount {
            db.recentDocuments = Array(db.recentDocuments.prefix(maxRecentCount))
        }
        try persist(db)
    }

    public func recentDocuments() -> [RecentDocumentEntry] {
        loadDatabase().recentDocuments
    }

    public func savedSecurityScopedBookmark(forCanonicalPath canonicalPath: String) -> Data? {
        let db = loadDatabase()
        if let docBookmark = db.documents[canonicalPath]?.securityScopedBookmark {
            return docBookmark
        }
        return db.recentDocuments.first(where: { $0.canonicalPath == canonicalPath })?.securityScopedBookmark
    }

    public func clearRecentDocuments() throws {
        var db = loadDatabase()
        db.recentDocuments = []
        try persist(db)
    }

    public func resetAllState() throws {
        let empty = ReadingStateDatabase()
        try persist(empty)
    }

    private func loadDatabase() -> ReadingStateDatabase {
        if let cache {
            return cache
        }
        guard let data = try? Data(contentsOf: fileURL) else {
            let empty = ReadingStateDatabase()
            cache = empty
            return empty
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        if let decoded = try? decoder.decode(ReadingStateDatabase.self, from: data),
           decoded.schemaVersion == 1 {
            cache = decoded
            return decoded
        }
        let empty = ReadingStateDatabase()
        cache = empty
        return empty
    }

    private func persist(_ db: ReadingStateDatabase) throws {
        let parent = fileURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(db)
        try data.write(to: fileURL, options: .atomic)
        cache = db
        Task { @MainActor in
            NotificationCenter.default.post(name: Self.didChangeNotification, object: nil)
        }
    }
}
