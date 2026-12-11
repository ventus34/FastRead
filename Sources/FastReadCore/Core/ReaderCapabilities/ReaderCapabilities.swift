import Foundation

public struct ReaderCapabilities: Sendable, Equatable {
    public var supportsTypography: Bool
    public var supportsDoublePage: Bool
    public var supportsContinuous: Bool
    public var supportsReadingDirection: Bool
    public var supportsSpreadShift: Bool
    public var supportsZoom: Bool
    public var supportsMarginCrop: Bool
    public var supportsTOC: Bool
    public var supportsSearch: Bool
    public var supportsIllustrations: Bool
    public var supportsOriginalExport: Bool
    public var supportsRenderedExport: Bool
    public var supportsSpreadExport: Bool
    public var supportsThumbnails: Bool
    public var supportsBookmarks: Bool
    public var supportsPDFDPIExport: Bool

    public init(
        supportsTypography: Bool = false,
        supportsDoublePage: Bool = false,
        supportsContinuous: Bool = false,
        supportsReadingDirection: Bool = false,
        supportsSpreadShift: Bool = false,
        supportsZoom: Bool = false,
        supportsMarginCrop: Bool = false,
        supportsTOC: Bool = false,
        supportsSearch: Bool = false,
        supportsIllustrations: Bool = false,
        supportsOriginalExport: Bool = false,
        supportsRenderedExport: Bool = false,
        supportsSpreadExport: Bool = false,
        supportsThumbnails: Bool = false,
        supportsBookmarks: Bool = true,
        supportsPDFDPIExport: Bool = false
    ) {
        self.supportsTypography = supportsTypography
        self.supportsDoublePage = supportsDoublePage
        self.supportsContinuous = supportsContinuous
        self.supportsReadingDirection = supportsReadingDirection
        self.supportsSpreadShift = supportsSpreadShift
        self.supportsZoom = supportsZoom
        self.supportsMarginCrop = supportsMarginCrop
        self.supportsTOC = supportsTOC
        self.supportsSearch = supportsSearch
        self.supportsIllustrations = supportsIllustrations
        self.supportsOriginalExport = supportsOriginalExport
        self.supportsRenderedExport = supportsRenderedExport
        self.supportsSpreadExport = supportsSpreadExport
        self.supportsThumbnails = supportsThumbnails
        self.supportsBookmarks = supportsBookmarks
        self.supportsPDFDPIExport = supportsPDFDPIExport
    }

    public static let imageDocument = ReaderCapabilities(
        supportsTypography: false,
        supportsDoublePage: true,
        supportsContinuous: true,
        supportsReadingDirection: true,
        supportsSpreadShift: true,
        supportsZoom: true,
        supportsMarginCrop: true,
        supportsTOC: false,
        supportsSearch: false,
        supportsIllustrations: false,
        supportsOriginalExport: true,
        supportsRenderedExport: true,
        supportsSpreadExport: true,
        supportsThumbnails: true,
        supportsBookmarks: true,
        supportsPDFDPIExport: false
    )

    public static func pdfDocument(hasTOC: Bool) -> ReaderCapabilities {
        ReaderCapabilities(
            supportsTypography: false,
            supportsDoublePage: true,
            supportsContinuous: true,
            supportsReadingDirection: true,
            supportsSpreadShift: true,
            supportsZoom: true,
            supportsMarginCrop: false,
            supportsTOC: hasTOC,
            supportsSearch: true,
            supportsIllustrations: false,
            supportsOriginalExport: false,
            supportsRenderedExport: true,
            supportsSpreadExport: true,
            supportsThumbnails: true,
            supportsBookmarks: true,
            supportsPDFDPIExport: true
        )
    }

    public static func epubFixed(
        hasTOC: Bool,
        hasIllustrations: Bool,
        allPagesArePureImages: Bool = true,
        hasAnyDirectImagePage: Bool = true
    ) -> ReaderCapabilities {
        ReaderCapabilities(
            supportsTypography: false,
            supportsDoublePage: allPagesArePureImages,
            supportsContinuous: allPagesArePureImages,
            supportsReadingDirection: true,
            supportsSpreadShift: allPagesArePureImages,
            supportsZoom: allPagesArePureImages,
            supportsMarginCrop: false,
            supportsTOC: hasTOC,
            supportsSearch: true,
            supportsIllustrations: hasIllustrations,
            supportsOriginalExport: hasAnyDirectImagePage,
            supportsRenderedExport: true,
            supportsSpreadExport: allPagesArePureImages,
            supportsThumbnails: allPagesArePureImages,
            supportsBookmarks: true,
            supportsPDFDPIExport: false
        )
    }

    public static func epubReflowable(hasTOC: Bool, hasIllustrations: Bool) -> ReaderCapabilities {
        ReaderCapabilities(
            supportsTypography: true,
            supportsDoublePage: false,
            supportsContinuous: true,
            supportsReadingDirection: false,
            supportsSpreadShift: false,
            supportsZoom: false,
            supportsMarginCrop: false,
            supportsTOC: hasTOC,
            supportsSearch: true,
            supportsIllustrations: hasIllustrations,
            supportsOriginalExport: false,
            supportsRenderedExport: true,
            supportsSpreadExport: false,
            supportsThumbnails: false,
            supportsBookmarks: true,
            supportsPDFDPIExport: false
        )
    }
}
