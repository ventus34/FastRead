#!/usr/bin/env swift
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

guard CommandLine.arguments.count >= 2 else {
    fputs("Usage: generate-icon.swift <output-icns-path>\n", stderr)
    exit(1)
}

let outputURL = URL(fileURLWithPath: CommandLine.arguments[1])
try FileManager.default.createDirectory(at: outputURL.deletingLastPathComponent(), withIntermediateDirectories: true)

func renderIconCGImage(pixelSize: Int) -> CGImage {
    let srgb = CGColorSpace(name: CGColorSpace.sRGB)!
    let ctx = CGContext(
        data: nil,
        width: pixelSize,
        height: pixelSize,
        bitsPerComponent: 8,
        bytesPerRow: 0,
        space: srgb,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    )!

    let s = CGFloat(pixelSize)
    ctx.setAllowsAntialiasing(true)
    ctx.setShouldAntialias(true)

    let inset = s * 0.08
    let bgRect = CGRect(x: inset, y: inset, width: s - inset * 2, height: s - inset * 2)
    let corner = bgRect.width * 0.225
    let bgPath = CGPath(roundedRect: bgRect, cornerWidth: corner, cornerHeight: corner, transform: nil)

    ctx.saveGState()
    ctx.addPath(bgPath)
    ctx.clip()

    let colors = [
        CGColor(red: 0.14, green: 0.17, blue: 0.22, alpha: 1.0),
        CGColor(red: 0.07, green: 0.09, blue: 0.13, alpha: 1.0)
    ] as CFArray
    let grad = CGGradient(colorsSpace: srgb, colors: colors, locations: [0.0, 1.0])!
    ctx.drawLinearGradient(grad, start: CGPoint(x: 0, y: s), end: CGPoint(x: 0, y: 0), options: [])
    ctx.restoreGState()

    ctx.saveGState()
    ctx.addPath(bgPath)
    ctx.setStrokeColor(red: 1, green: 1, blue: 1, alpha: 0.14)
    ctx.setLineWidth(max(1, s * 0.012))
    ctx.strokePath()
    ctx.restoreGState()

    let pageW = s * 0.27
    let pageH = s * 0.48
    let gap = s * 0.032
    let leftX = (s / 2.0) - gap / 2.0 - pageW
    let rightX = (s / 2.0) + gap / 2.0
    let pageY = (s - pageH) / 2.0 - s * 0.02
    let pageRadius = max(2, s * 0.03)

    let leftRect = CGRect(x: leftX, y: pageY, width: pageW, height: pageH)
    let leftPath = CGPath(roundedRect: leftRect, cornerWidth: pageRadius, cornerHeight: pageRadius, transform: nil)
    ctx.setFillColor(red: 0.96, green: 0.95, blue: 0.92, alpha: 1.0)
    ctx.addPath(leftPath)
    ctx.fillPath()

    let rightRect = CGRect(x: rightX, y: pageY + s * 0.04, width: pageW, height: pageH)
    let rightPath = CGPath(roundedRect: rightRect, cornerWidth: pageRadius, cornerHeight: pageRadius, transform: nil)
    ctx.setFillColor(red: 1.0, green: 0.99, blue: 0.97, alpha: 1.0)
    ctx.addPath(rightPath)
    ctx.fillPath()

    let tabW = pageW * 0.26
    let tabH = pageH * 0.34
    let tabRect = CGRect(
        x: rightRect.maxX - tabW - pageW * 0.14,
        y: rightRect.maxY - tabH,
        width: tabW,
        height: tabH
    )
    ctx.setFillColor(red: 0.95, green: 0.52, blue: 0.20, alpha: 1.0)
    ctx.fill(tabRect)

    ctx.setFillColor(red: 0.22, green: 0.25, blue: 0.30, alpha: 0.35)
    let lineH = max(1, s * 0.022)
    for row in 0..<4 {
        let lw = pageW * (row == 3 ? 0.45 : 0.66)
        let ly = leftRect.maxY - s * 0.10 - CGFloat(row) * (s * 0.065)
        ctx.fill(CGRect(x: leftRect.minX + pageW * 0.17, y: ly, width: lw, height: lineH))
    }

    return ctx.makeImage()!
}

let sizes = [16, 32, 64, 128, 256, 512, 1024]
guard let dest = CGImageDestinationCreateWithURL(outputURL as CFURL, UTType.icns.identifier as CFString, sizes.count, nil) else {
    fputs("Failed to create ICNS destination\n", stderr)
    exit(1)
}
for size in sizes {
    CGImageDestinationAddImage(dest, renderIconCGImage(pixelSize: size), nil)
}
guard CGImageDestinationFinalize(dest) else {
    fputs("Failed to finalize ICNS\n", stderr)
    exit(1)
}
