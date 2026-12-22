@preconcurrency import AppKit
import FastReadCore

extension EPUBReaderPalette {
    var backgroundColor: NSColor {
        let rgba = backgroundRGBA
        return NSColor(srgbRed: rgba.red, green: rgba.green, blue: rgba.blue, alpha: rgba.alpha)
    }

    var foregroundColor: NSColor {
        let rgba = foregroundRGBA
        return NSColor(srgbRed: rgba.red, green: rgba.green, blue: rgba.blue, alpha: rgba.alpha)
    }
}
