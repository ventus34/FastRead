# FastRead

Native, minimalist macOS reader for manga, comics, EPUBs, PDFs and artbooks. Automatic spread joining, RTL reading, customizable typography and lossless illustration extraction.

## Screenshots

### Manga · Right-to-left spread

[![Touristship Manga in FastRead, with page one on the right and page two on the left](docs/screenshots/manga-reader.png)](docs/screenshots/manga-reader.png)

*Touristship Manga*. Original work by Takashi Mizuno, Art by Hana Matsuoka. © Takashi Mizuno, Hana Matsuoka 2024. The screenshot presents the English pages side by side in FastRead and is shared under [CC BY-SA 4.0](https://creativecommons.org/licenses/by-sa/4.0/). [Original manga](https://note.com/mizn/n/n42bd062e7a63)

| EPUB · Sepia theme | Comic · Page thumbnails |
| --- | --- |
| [![Alice’s Adventures in Wonderland in the Sepia theme with the contents sidebar open](docs/screenshots/epub-reader.png)](docs/screenshots/epub-reader.png) | [![Little Nemo in Slumberland in single-page view with the thumbnails sidebar open](docs/screenshots/comic-reader.png)](docs/screenshots/comic-reader.png) |
| *Alice’s Adventures in Wonderland* by Lewis Carroll, illustrated by Arthur Rackham. [Project Gutenberg edition](https://www.gutenberg.org/ebooks/28885) | *Little Nemo in Slumberland* by Winsor McCay. [November 5, 1905 scan](https://commons.wikimedia.org/wiki/File:Little_Nemo_1905-11-05.jpg) · [November 26, 1905 scan](https://commons.wikimedia.org/wiki/File:Little_Nemo_1905-11-26.jpg) |

### EPUB · Dark theme and typography

[![Alice’s Adventures in Wonderland in Dark mode with the Typography panel open, showing five themes and the Palatino font selected](docs/screenshots/epub-dark-typography.png)](docs/screenshots/epub-dark-typography.png)

Open **Typography & Theme** (`Aa`) to choose from System, Paper, Sepia, Dark, and OLED. Keep the publisher’s font or select an installed macOS font, such as Palatino, for this book or globally.

## Supported Formats

- **CBZ** (`.cbz`, `.zip` image archives)
- **CBR** (`.cbr`, `.rar` image archives via `libarchive`)
- **CB7** (`.cb7`, `.7z` image archives via `libarchive`)
- **Image Folders** (loose pages and illustrations, naturally sorted `1, 2, 10`)
- **PDF** (via PDFKit & CoreGraphics high-DPI rendering, outline TOC, text search)
- **EPUB Fixed-Layout** (EPUB 2/3, RTL/LTR, single-image lossless asset extraction + WebKit fallback for composite XHTML/SVG pages)
- **EPUB Reflowable** (sanitized offline `WKWebView` with CSS multi-column pagination, continuous scroll, live typography, themes, and full-text search)

## Key Features

- **Document-First & Non-Destructive**: Open files directly from Finder, Open With, or drag-and-drop without importing into a library or modifying source files.
- **Book Folders**: Browse and filter EPUB, PDF, and comic archives before opening a book. Image-only folders open directly in the reader. For folders containing both books and images, choose `Open as Image Folder` to read the loose pages.
- **Image & Manga Reading Modes**: Single page, Double page, Continuous scroll, independent LTR/RTL reading direction, standalone cover toggle, pairing shift, automatic wide-spread detection with manual overrides, fit modes (`Fit Page`, `Fit Width`, `Fit Height`, `Original Size`, custom zoom), and non-destructive white-margin preview crop.
- **Manga page turns** keep the previous page visible until the next view is ready. In `Reading Layout`, `Auto-Join Split Spreads` is on by default for image archives, image folders and image-only fixed-layout EPUBs. In Single and Double Page, matching artwork across adjacent edges appears at a common height with no gap. Choose the correct reading direction with `R`. Turn off `Standalone Cover Page` if the first two files form one illustration. Blank or heavily trimmed edges may not provide enough detail to match. The choice is saved per book and source files stay untouched.
- **Typography (`Aa`)**: Publisher default or any macOS system font, font size, line height, paragraph spacing, margins, max column width, alignment, hyphenation, 1- or 2-column paginated view, and 5 themes (`System`, `Paper`, `Sepia`, `Dark`, `OLED`) with global or per-book scope.
- **Export Pipeline**:
  - **Export Original**: Extracts untouched source bytes (preserving original JPEG/PNG/WebP/etc. without decoding or recompression).
  - **Export Rendered Page**: Renders PDF pages at configurable DPI (e.g., 72 / 150 / 300 / 600 DPI) or exports decoded/rendered pages in PNG, JPEG, or TIFF (sRGB).
  - **Export Spread**: Combines any two selected pages at source resolution with swap left/right, individual edge crops, gutter spacing, vertical alignment, scaling mode, background fill, clipboard copy, and cancellable batch folder export.
- **Illustrations Only**: Open the `Illustrations` toolbar button in an EPUB to browse one image at a time in book order. Use the arrow keys, switch to thumbnails, or view an image at 100%. The gallery also offers filters and lossless export.
- **Hardened & Offline**: External EPUB network requests and ebook scripts are blocked; ZIP/CBZ/EPUB archives enforce path-traversal, symlink, CRC-32, and ZIP-bomb resource limits.

## Keyboard Shortcuts

| Shortcut | Action |
|---|---|
| `⌘ O` | Open file or folder |
| `←` / `→` | Spatial page navigation (respects LTR/RTL) |
| `↑` / `↓` | Smooth scrolling in Scroll mode |
| `Space` / `⇧ Space` | Next / Previous page |
| `D` | Toggle Single / Double page |
| `R` | Toggle LTR / RTL direction |
| `S` | Shift page pairing |
| `⌘ E` | Export current page / spread |
| `⌘ ⇧ E` | Export spread |
| `⌘ =` / `⌘ -` / `⌘ 0` | Zoom / font size in, out, reset |
| `⌘ F` | Find in book |
| `⌘ G` | Go to page |
| `⌘ B` | Toggle bookmark |
| `⌘ ⇧ T` | Toggle sidebar |
| `⌘ ⇧ I` | Switch between the EPUB reader and its illustrations |
| `⌘ \` | Hide / Show toolbar & navigation bar |

## Building & Testing

Requires macOS 14+ and Swift 6 (Xcode or Apple CommandLineTools).

```bash
# Build
swift build

# Run Swift Testing suite
swift test

# Build release macOS app bundle (build/FastRead.app)
./scripts/build-app.sh
```

Note on CommandLineTools-only macOS hosts without Xcode: `scripts/build-app.sh` automatically selects `MacOSX26.5.sdk` if present, passes `-F /Library/Developer/CommandLineTools/Library/Developer/Frameworks` when needed, and ad-hoc signs the bundle (`codesign --sign -`). For direct SwiftPM invocations on such hosts, pass `SDKROOT=/Library/Developer/CommandLineTools/SDKs/MacOSX26.5.sdk` and `--build-system native` (if SwiftBuild cannot access the working directory in a restricted sandbox).
