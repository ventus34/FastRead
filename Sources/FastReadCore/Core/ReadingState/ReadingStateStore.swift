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
    public var autoJoinSpreads: Bool
    public var pairingShift: Bool
    public var wideSpreadOverrides: [Int: Bool]
    public var zoomMode: ZoomMode
    public var cropWhiteMargins: Bool
    public var uniformMarginCrop: Bool
    public var imageFilter: ImagePreviewFilter
    public var bookmarks: [BookBookmark]
    public var annotations: [BookAnnotation]
    public var customTypography: TypographySettings?
    public var progressFraction: Double?
    public var positionSummary: String?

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
        autoJoinSpreads: Bool = true,
        wideSpreadOverrides: [Int: Bool] = [:],
        zoomMode: ZoomMode = .fitPage,
        cropWhiteMargins: Bool = false,
        uniformMarginCrop: Bool = false,
        imageFilter: ImagePreviewFilter = .default,
        bookmarks: [BookBookmark] = [],
        annotations: [BookAnnotation] = [],
        customTypography: TypographySettings? = nil,
        progressFraction: Double? = nil,
        positionSummary: String? = nil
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
        self.autoJoinSpreads = autoJoinSpreads
        self.wideSpreadOverrides = wideSpreadOverrides
        self.zoomMode = zoomMode
        self.cropWhiteMargins = cropWhiteMargins
        self.uniformMarginCrop = uniformMarginCrop
        self.imageFilter = imageFilter
        self.bookmarks = bookmarks
        self.annotations = annotations
        self.customTypography = customTypography
        self.progressFraction = progressFraction
        self.positionSummary = positionSummary
    }

    private enum CodingKeys: String, CodingKey {
        case schemaVersion, canonicalPath, title, format, fileSize, contentFingerprint
        case securityScopedBookmark, lastOpenedAt, locator, direction, layout
        case coverIsStandalone, pairingShift, autoJoinSpreads, wideSpreadOverrides, zoomMode
        case cropWhiteMargins, uniformMarginCrop, imageFilter, bookmarks, annotations
        case customTypography, progressFraction, positionSummary
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = try c.decodeIfPresent(Int.self, forKey: .schemaVersion) ?? 1
        canonicalPath = try c.decode(String.self, forKey: .canonicalPath)
        title = try c.decode(String.self, forKey: .title)
        format = try c.decode(DocumentFormat.self, forKey: .format)
        fileSize = try c.decode(UInt64.self, forKey: .fileSize)
        contentFingerprint = try c.decode(String.self, forKey: .contentFingerprint)
        securityScopedBookmark = try c.decodeIfPresent(Data.self, forKey: .securityScopedBookmark)
        lastOpenedAt = try c.decodeIfPresent(Date.self, forKey: .lastOpenedAt) ?? Date()
        locator = try c.decode(ReadingLocator.self, forKey: .locator)
        direction = try c.decode(ReadingDirection.self, forKey: .direction)
        layout = try c.decode(ReadingLayout.self, forKey: .layout)
        coverIsStandalone = try c.decodeIfPresent(Bool.self, forKey: .coverIsStandalone) ?? true
        autoJoinSpreads = try c.decodeIfPresent(Bool.self, forKey: .autoJoinSpreads) ?? true
        pairingShift = try c.decodeIfPresent(Bool.self, forKey: .pairingShift) ?? false
        wideSpreadOverrides = try c.decodeIfPresent([Int: Bool].self, forKey: .wideSpreadOverrides) ?? [:]
        zoomMode = try c.decodeIfPresent(ZoomMode.self, forKey: .zoomMode) ?? .fitPage
        cropWhiteMargins = try c.decodeIfPresent(Bool.self, forKey: .cropWhiteMargins) ?? false
        uniformMarginCrop = try c.decodeIfPresent(Bool.self, forKey: .uniformMarginCrop) ?? false
        imageFilter = try c.decodeIfPresent(ImagePreviewFilter.self, forKey: .imageFilter) ?? .default
        bookmarks = try c.decodeIfPresent([BookBookmark].self, forKey: .bookmarks) ?? []
        annotations = try c.decodeIfPresent([BookAnnotation].self, forKey: .annotations) ?? []
        customTypography = try c.decodeIfPresent(TypographySettings.self, forKey: .customTypography)
        progressFraction = try c.decodeIfPresent(Double.self, forKey: .progressFraction)
        positionSummary = try c.decodeIfPresent(String.self, forKey: .positionSummary)
    }
}

public struct RecentDocumentEntry: Codable, Sendable, Equatable, Identifiable {
    public var id: String { canonicalPath }
    public let canonicalPath: String
    public let title: String
    public let format: DocumentFormat
    public let lastOpenedAt: Date
    public let securityScopedBookmark: Data?
    public let progressFraction: Double?
    public let positionSummary: String?

    public init(
        canonicalPath: String,
        title: String,
        format: DocumentFormat,
        lastOpenedAt: Date = Date(),
        securityScopedBookmark: Data? = nil,
        progressFraction: Double? = nil,
        positionSummary: String? = nil
    ) {
        self.canonicalPath = canonicalPath
        self.title = title
        self.format = format
        self.lastOpenedAt = lastOpenedAt
        self.securityScopedBookmark = securityScopedBookmark
        self.progressFraction = progressFraction
        self.positionSummary = positionSummary
    }

    private enum CodingKeys: String, CodingKey {
        case canonicalPath, title, format, lastOpenedAt, securityScopedBookmark
        case progressFraction, positionSummary
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        canonicalPath = try c.decode(String.self, forKey: .canonicalPath)
        title = try c.decode(String.self, forKey: .title)
        format = try c.decode(DocumentFormat.self, forKey: .format)
        lastOpenedAt = try c.decodeIfPresent(Date.self, forKey: .lastOpenedAt) ?? Date()
        securityScopedBookmark = try c.decodeIfPresent(Data.self, forKey: .securityScopedBookmark)
        progressFraction = try c.decodeIfPresent(Double.self, forKey: .progressFraction)
        positionSummary = try c.decodeIfPresent(String.self, forKey: .positionSummary)
    }
}

private struct ReadingStateDatabase: Codable, Sendable {
    var schemaVersion: Int = 1
    var recentDocuments: [RecentDocumentEntry] = []
    var documents: [String: DocumentReadingState] = [:]
}

private struct RecoverableReadingStateDatabase: Decodable {
    struct Entry<Value: Decodable>: Decodable {
        let value: Value?

        init(from decoder: Decoder) throws {
            value = try? Value(from: decoder)
        }
    }

    let schemaVersion: Int
    let recentDocuments: [Entry<RecentDocumentEntry>]?
    let documents: [String: Entry<DocumentReadingState>]?

    private enum CodingKeys: String, CodingKey {
        case schemaVersion, recentDocuments, documents
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = try container.decode(Int.self, forKey: .schemaVersion)
        recentDocuments = try? container.decode([Entry<RecentDocumentEntry>].self, forKey: .recentDocuments)
        documents = try? container.decode([String: Entry<DocumentReadingState>].self, forKey: .documents)
    }
}

public actor ReadingStateStore {
    private enum DatabaseError: LocalizedError {
        case unsupportedVersion(Int)

        var errorDescription: String? {
            switch self {
            case .unsupportedVersion(let version): "Unsupported reading history version: \(version)."
            }
        }
    }

    public static let shared = ReadingStateStore()
    public static let didChangeNotification = Notification.Name("com.fastread.readingStateDidChange")

    private let fileURL: URL
    private let maxRecentCount: Int
    private let maxStoredDocuments: Int
    private var cache: ReadingStateDatabase?
    private var recoveryBackup: Data?
    private var loadError: (any Error)?

    public init(fileURL: URL? = nil, maxRecentCount: Int = 25, maxStoredDocuments: Int = 500) {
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
        self.maxStoredDocuments = max(1, maxStoredDocuments)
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

    public func state(forCanonicalPath canonicalPath: String) -> DocumentReadingState? {
        loadDatabase().documents[canonicalPath]
    }

    public func saveState(_ state: DocumentReadingState) throws {
        var db = try loadDatabaseForWriting()
        db.documents[state.canonicalPath] = state
        db.recentDocuments.removeAll { $0.canonicalPath == state.canonicalPath }
        db.recentDocuments.insert(
            RecentDocumentEntry(
                canonicalPath: state.canonicalPath,
                title: state.title,
                format: state.format,
                lastOpenedAt: state.lastOpenedAt,
                securityScopedBookmark: state.securityScopedBookmark,
                progressFraction: state.progressFraction,
                positionSummary: state.positionSummary
            ),
            at: 0
        )
        if db.recentDocuments.count > maxRecentCount {
            db.recentDocuments = Array(db.recentDocuments.prefix(maxRecentCount))
        }
        evictDocumentsIfNeeded(in: &db, protecting: state.canonicalPath)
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

    public func removeRecentDocument(canonicalPath: String) throws {
        var db = try loadDatabaseForWriting()
        db.recentDocuments.removeAll { $0.canonicalPath == canonicalPath }
        try persist(db)
    }

    public func clearRecentDocuments() throws {
        var db = try loadDatabaseForWriting()
        db.recentDocuments = []
        try persist(db)
    }

    public func resetAllState() throws {
        _ = try loadDatabaseForWriting()
        let empty = ReadingStateDatabase()
        try persist(empty)
    }

    private func evictDocumentsIfNeeded(in db: inout ReadingStateDatabase, protecting protectedKey: String) {
        guard db.documents.count > maxStoredDocuments else { return }
        let recentKeys = Set(db.recentDocuments.map(\.canonicalPath))
        var candidates = db.documents.keys.filter { $0 != protectedKey }
        candidates.sort { lhsKey, rhsKey in
            let lhs = db.documents[lhsKey]!
            let rhs = db.documents[rhsKey]!
            let lhsProtected = recentKeys.contains(lhsKey) || !lhs.bookmarks.isEmpty || !lhs.annotations.isEmpty
            let rhsProtected = recentKeys.contains(rhsKey) || !rhs.bookmarks.isEmpty || !rhs.annotations.isEmpty
            if lhsProtected != rhsProtected {
                return !lhsProtected
            }
            return lhs.lastOpenedAt < rhs.lastOpenedAt
        }
        let excess = db.documents.count - maxStoredDocuments
        for key in candidates.prefix(excess) {
            db.documents.removeValue(forKey: key)
        }
    }

    private func loadDatabase() -> ReadingStateDatabase {
        if let cache {
            return cache
        }
        let data: Data
        do {
            data = try Data(contentsOf: fileURL)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            let db = ReadingStateDatabase()
            cache = db
            loadError = nil
            return db
        } catch {
            loadError = error
            return ReadingStateDatabase()
        }

        loadError = nil
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        if let decoded = try? decoder.decode(ReadingStateDatabase.self, from: data),
           decoded.schemaVersion == 1 {
            cache = decoded
            return decoded
        }

        let recovered = try? decoder.decode(RecoverableReadingStateDatabase.self, from: data)
        if let recovered, recovered.schemaVersion != 1 {
            loadError = DatabaseError.unsupportedVersion(recovered.schemaVersion)
            return ReadingStateDatabase()
        }

        let db = ReadingStateDatabase(
            recentDocuments: recovered?.recentDocuments?.compactMap(\.value) ?? [],
            documents: recovered?.documents?.compactMapValues(\.value) ?? [:]
        )
        recoveryBackup = data
        cache = db
        return db
    }

    private func loadDatabaseForWriting() throws -> ReadingStateDatabase {
        let db = loadDatabase()
        if let loadError { throw loadError }
        return db
    }

    private func persist(_ db: ReadingStateDatabase) throws {
        let parent = fileURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(db)
        if let recoveryBackup {
            let backupURL = fileURL.deletingPathExtension()
                .appendingPathExtension("recovery-\(UUID().uuidString).json")
            try recoveryBackup.write(to: backupURL, options: .atomic)
            self.recoveryBackup = nil
        }
        try data.write(to: fileURL, options: .atomic)
        cache = db
        Task { @MainActor in
            NotificationCenter.default.post(name: Self.didChangeNotification, object: nil)
        }
    }
}
