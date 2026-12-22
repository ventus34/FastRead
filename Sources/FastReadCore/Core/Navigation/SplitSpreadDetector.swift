import CoreGraphics
import Foundation

/// Keeps only small luminance profiles. No second archive pass or full-page bitmaps.
actor SplitSpreadDetector {
    private static let maxCachedPages = 256
    private static let retainedPagesAfterPrune = 192

    private var pages: [Int: PageEdges] = [:]
    private var matches: [ReadingDirection: Set<Int>] = [:]

    func inspect(_ image: CGImage, at index: Int, direction: ReadingDirection) -> (matches: [ReadingDirection: Set<Int>], candidates: [Int]) {
        if pages[index] == nil {
            pages[index] = PageEdges(image)
            for start in [index - 1, index] {
                guard let first = pages[start], let second = pages[start + 1] else { continue }
                if first.joins(right: second) { matches[.leftToRight, default: []].insert(start) }
                if second.joins(right: first) { matches[.rightToLeft, default: []].insert(start) }
            }
            if pages.count > Self.maxCachedPages {
                let kept = pages.keys.sorted { abs($0 - index) < abs($1 - index) }.prefix(Self.retainedPagesAfterPrune)
                let keptSet = Set(kept)
                pages = pages.filter { keptSet.contains($0.key) }
            }
        }
        var candidates: [Int] = []
        if let page = pages[index] {
            let rtl = direction == .rightToLeft
            if pages[index + 1] == nil, !(rtl ? page.left : page.right).isEmpty { candidates.append(index + 1) }
            if pages[index - 1] == nil, !(rtl ? page.right : page.left).isEmpty { candidates.append(index - 1) }
        }
        return (matches, candidates)
    }

    private struct PageEdges {
        let aspect: Double
        let left: [UInt8]
        let right: [UInt8]

        init(_ image: CGImage) {
            aspect = Double(image.width) / Double(image.height)
            guard image.height >= 128, aspect >= 0.4, aspect < 1 else {
                left = []
                right = []
                return
            }
            let width = max(1, image.width / 500)
            left = Self.profile(image, x: 0, width: width)
            right = Self.profile(image, x: image.width - width, width: width)
        }

        private static func profile(_ image: CGImage, x: Int, width: Int) -> [UInt8] {
            let count = 384
            guard let strip = image.cropping(to: CGRect(x: x, y: 0, width: width, height: image.height)),
                  let context = CGContext(data: nil, width: 1, height: count, bitsPerComponent: 8,
                                          bytesPerRow: 1, space: CGColorSpaceCreateDeviceGray(),
                                          bitmapInfo: CGImageAlphaInfo.none.rawValue),
                  let data = context.data else { return [] }
            let bounds = CGRect(x: 0, y: 0, width: 1, height: count)
            context.setFillColor(gray: 1, alpha: 1)
            context.fill(bounds)
            context.interpolationQuality = .high
            context.draw(strip, in: bounds)
            let pixels = data.assumingMemoryBound(to: UInt8.self)

            // Require distinct details at several heights. Blank margins, solid
            // gutters and just the top/bottom of a panel are weak evidence.
            var bands = 0
            var changes = 0
            var lastChange = -4
            for y in 8..<(count - 8) where abs(Int(pixels[y]) - Int(pixels[y - 2])) >= 32 {
                bands |= 1 << (y * 8 / count)
                if y - lastChange >= 4 { changes += 1 }
                lastChange = y
            }
            guard bands.nonzeroBitCount >= 3, changes >= 5 else { return [] }
            return Array(UnsafeBufferPointer(start: pixels, count: count))
        }

        func joins(right other: Self) -> Bool {
            let a = right, b = other.left
            guard !a.isEmpty, !b.isEmpty, abs(aspect / other.aspect - 1) <= 0.08 else { return false }

            // Compare both tone and local detail. Normalize by contrast so sparse
            // ink on nearly white paper cannot win by matching the background.
            for shift in -1...1 {
                var sum = 0, squares = 0, error = 0
                var detail = 0, detailError = 0
                let rows = 4..<(a.count - 4)
                for y in rows {
                    let x1 = Int(a[y]), x2 = Int(b[y + shift])
                    sum += x1 + x2
                    squares += x1 * x1 + x2 * x2
                    error += (x1 - x2) * (x1 - x2)
                    let d1 = x1 - Int(a[y - 3]), d2 = x2 - Int(b[y + shift - 3])
                    detail += d1 * d1 + d2 * d2
                    detailError += (d1 - d2) * (d1 - d2)
                }
                let variance = squares - sum * sum / (2 * rows.count)
                if variance > 2 * rows.count * 12 * 12,
                   error * 5 < variance, detailError * 2 < detail {
                    return true
                }
            }
            return false
        }
    }
}
