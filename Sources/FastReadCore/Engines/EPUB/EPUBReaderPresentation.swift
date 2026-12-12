import Foundation

public struct EPUBReaderPresentation: Equatable, Sendable {
    public let typography: TypographySettings
    public let palette: EPUBReaderPalette
    public let layout: ReadingLayout
    public let isFixed: Bool

    public init(
        typography: TypographySettings,
        palette: EPUBReaderPalette,
        layout: ReadingLayout,
        isFixed: Bool
    ) {
        self.typography = typography
        self.palette = palette
        self.layout = layout
        self.isFixed = isFixed
    }

    public var settings: [String: Any] {
        let font = typography.fontFamily?.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        return [
            "mode": isFixed ? "fixed" : (layout == .continuous ? "scroll" : "paged"),
            "background": palette.theme.backgroundHex,
            "foreground": palette.theme.textHex,
            "link": palette.theme.linkHex,
            "surface": palette.theme.surfaceHex,
            "colorScheme": palette.isDark ? "dark" : "light",
            "font": font.map { "\"\($0)\", serif" } ?? "",
            "fontSize": typography.fontSize,
            "lineHeight": typography.lineHeight,
            "paragraphSpacing": typography.paragraphSpacing,
            "horizontalMargin": typography.horizontalMargin,
            "verticalMargin": typography.verticalMargin,
            "maxColumnWidth": typography.maxColumnWidth,
            "alignment": typography.alignment.cssValue ?? "",
            "hyphens": typography.hyphenation ? "auto" : "none",
            "overridePublisher": typography.overridePublisherStyles,
            "twoColumns": typography.twoColumnPaginated
        ]
    }

    public static let stylesheet = """
    :where(html[data-fastread-layout="fixed"], html[data-fastread-layout="fixed"] body) {
      margin: 0;
      background: var(--fr-background);
      color: var(--fr-foreground);
      color-scheme: var(--fr-scheme);
    }
    :where([data-fastread-layout="fixed"] img, [data-fastread-layout="fixed"] svg) {
      max-width: 100vw;
      max-height: 100vh;
      object-fit: contain;
    }

    /* Theme and page geometry apply independently of the publisher typography setting. */
    :is(#fastread-palette, html[data-fastread-layout]:not([data-fastread-layout="fixed"])) {
      color-scheme: var(--fr-scheme) !important;
      background: var(--fr-background) !important;
      color: var(--fr-foreground) !important;
      margin: 0 !important;
      padding: 0 !important;
      scroll-behavior: auto !important;
    }
    [data-fastread-layout="paged"] { overflow: clip !important; }
    [data-fastread-layout="scroll"] { overflow: hidden auto !important; }

    :is(#fastread-layout, html[data-fastread-layout]:not([data-fastread-layout="fixed"])),
    :is(#fastread-layout, html[data-fastread-layout]:not([data-fastread-layout="fixed"])) body,
    :is(#fastread-layout, html[data-fastread-layout]:not([data-fastread-layout="fixed"])) body :not(svg *, math *) {
      transition: none !important;
      animation-duration: 0s !important;
      animation-delay: 0s !important;
    }

    :is(#fastread-palette, html[data-fastread-layout]:not([data-fastread-layout="fixed"])) body {
      width: var(--fr-width) !important;
      min-width: 0 !important;
      max-width: none !important;
      margin: 0 auto !important;
      border: 0 !important;
      box-sizing: border-box !important;
      float: none !important;
      background: transparent !important;
      color: var(--fr-foreground) !important;
      font-size: var(--fr-font-size) !important;
      line-height: var(--fr-line-height);
      hyphens: var(--fr-hyphens);
      -webkit-hyphens: var(--fr-hyphens);
    }
    [data-fastread-layout="scroll"] body {
      display: block !important;
      min-height: 0 !important;
      max-height: none !important;
      height: auto !important;
      position: static !important;
      overflow: visible !important;
      padding: var(--fr-inset-y) 0 !important;
      columns: auto !important;
      transform: none !important;
    }
    [data-fastread-layout="paged"] body {
      display: block !important;
      min-height: 0 !important;
      max-height: none !important;
      height: var(--fr-height) !important;
      position: fixed !important;
      inset: var(--fr-inset-y) auto auto calc((100% - var(--fr-width)) / 2) !important;
      overflow: visible !important;
      padding: 0 !important;
      column-count: var(--fr-columns) !important;
      column-width: auto !important;
      column-gap: var(--fr-gap) !important;
      column-rule: none !important;
      column-fill: auto !important;
      /* Moving the clip with the content keeps the visible reading area stationary. */
      clip-path: inset(0 calc(-1 * var(--fr-shift)) 0 var(--fr-shift)) !important;
      transform: translateX(calc(-1 * var(--fr-shift))) !important;
    }

    :is(#fastread-palette, html[data-fastread-layout]:not([data-fastread-layout="fixed"])) body
      :not(svg, svg *, math, math *) {
      color: var(--fr-foreground) !important;
      -webkit-text-fill-color: currentColor !important;
      overflow-wrap: break-word !important;
    }
    :is(#fastread-palette, html[data-fastread-layout]:not([data-fastread-layout="fixed"])) body
      :not(svg, svg *, math, math *, pre, pre *, code, kbd, samp, blockquote, th) {
      background-color: transparent !important;
    }
    html[data-fastread-layout]:not([data-fastread-layout="fixed"]) body :is(pre, code, kbd, samp, blockquote) {
      background-color: var(--fr-surface) !important;
    }
    :is(#fastread-palette, html[data-fastread-layout]:not([data-fastread-layout="fixed"])) body
      :is(a:any-link, a:any-link :not(svg, svg *, math, math *)) {
      color: var(--fr-link) !important;
    }
    html[data-fastread-layout]:not([data-fastread-layout="fixed"]) body
      :where(article, section, main, div, p, blockquote, ul, ol, li, figure, pre, table, img, svg) {
      box-sizing: border-box !important;
      max-width: 100% !important;
      min-width: 0 !important;
    }
    html[data-fastread-layout]:not([data-fastread-layout="fixed"]) body :where(p, li, blockquote, dd) {
      white-space: normal !important;
    }
    html[data-fastread-layout]:not([data-fastread-layout="fixed"]) body pre {
      white-space: pre-wrap !important;
    }
    html[data-fastread-layout]:not([data-fastread-layout="fixed"]) body table {
      display: block;
      overflow-x: auto;
    }
    html[data-fastread-layout]:not([data-fastread-layout="fixed"]) body p {
      margin-bottom: var(--fr-paragraph-gap);
    }
    [data-fastread-font] body, [data-fastread-font] body :where(p, div, span, li, blockquote, h1, h2, h3, h4, h5, h6) {
      font-family: var(--fr-font) !important;
    }
    [data-fastread-alignment] body, [data-fastread-alignment] body :where(p, div, li, blockquote) {
      text-align: var(--fr-alignment) !important;
    }
    [data-fastread-override] body :where(p, div, li, blockquote, dd, dt) {
      font-size: var(--fr-font-size) !important;
      line-height: var(--fr-line-height) !important;
      hyphens: var(--fr-hyphens) !important;
      -webkit-hyphens: var(--fr-hyphens) !important;
    }
    [data-fastread-override] body p { margin-bottom: var(--fr-paragraph-gap) !important; }

    html[data-fastread-layout]:not([data-fastread-layout="fixed"]) body :is(img, svg) {
      height: auto !important;
      object-fit: contain;
      vertical-align: middle;
      break-inside: avoid !important;
    }
    [data-fastread-layout="paged"] body :is(img, svg) {
      max-height: max(1px, calc(var(--fr-height) - var(--fr-image-space))) !important;
    }
    html[data-fastread-layout][data-fastread-artwork] body {
      display: flex !important;
      align-items: center !important;
      justify-content: center !important;
      columns: auto !important;
    }
    [data-fastread-layout="scroll"][data-fastread-artwork] body { min-height: 100vh !important; }
    [data-fastread-artwork] body [data-fastread-artwork-frame] { display: contents !important; }
    [data-fastread-artwork] body [data-fastread-artwork-image] {
      display: block !important;
      position: static !important;
      width: auto !important;
      height: auto !important;
      max-height: var(--fr-height) !important;
      margin: 0 !important;
      padding: 0 !important;
    }

    ::highlight(fastread-search) {
      background-color: rgba(255, 212, 59, 0.58);
      color: inherit;
    }
    ::highlight(fastread-hl-yellow) {
      background-color: rgba(255, 224, 102, 0.45);
    }
    ::highlight(fastread-hl-green) {
      background-color: rgba(116, 214, 128, 0.40);
    }
    ::highlight(fastread-hl-blue) {
      background-color: rgba(110, 168, 254, 0.40);
    }
    ::highlight(fastread-hl-pink) {
      background-color: rgba(247, 131, 172, 0.42);
    }
    """
}
