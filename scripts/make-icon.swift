#!/usr/bin/env swift
// Generates Resources/AppIcon.icns for Weightroom.
// Draws a Big-Sur-style rounded-rect icon with a white dumbbell glyph on an
// indigo gradient, renders all iconset sizes, and runs iconutil.
//
// Usage: swift scripts/make-icon.swift

import AppKit
import Foundation


/// Body inset (transparent margin), matching the macOS icon grid (~8%).
let insetFraction: CGFloat = 0.082
let cornerRadiusFraction: CGFloat = 0.2237 // of body width

func makeBitmap(widthPx: Int, heightPx: Int) -> (NSBitmapImageRep, NSGraphicsContext)? {
    guard let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil, pixelsWide: widthPx, pixelsHigh: heightPx,
        bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
        colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
    ), let ctx = NSGraphicsContext(bitmapImageRep: rep) else { return nil }
    return (rep, ctx)
}

/// White dumbbell glyph rendered at the requested point size.
func whiteDumbbell(pointSize: CGFloat) -> NSImage? {
    guard let symbol = NSImage(systemSymbolName: "dumbbell", accessibilityDescription: nil),
          let configured = symbol.withSymbolConfiguration(
              NSImage.SymbolConfiguration(pointSize: pointSize, weight: .bold))
    else { return nil }
    let s = configured.size
    guard s.width > 0, s.height > 0,
          let (rep, ctx) = makeBitmap(widthPx: Int(ceil(s.width)), heightPx: Int(ceil(s.height)))
    else { return nil }
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = ctx
    configured.draw(in: CGRect(origin: .zero, size: s))
    NSColor.white.set()
    CGRect(origin: .zero, size: s).fill(using: .sourceAtop)
    NSGraphicsContext.restoreGraphicsState()
    let img = NSImage(size: s)
    img.addRepresentation(rep)
    return img
}

func drawIcon(px: Int) -> NSBitmapImageRep? {
    guard let (rep, ctx) = makeBitmap(widthPx: px, heightPx: px) else { return nil }
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = ctx
    NSGraphicsContext.current?.shouldAntialias = true

    let canvas = CGFloat(px)
    let inset = canvas * insetFraction
    let body = CGRect(x: inset, y: inset, width: canvas - 2 * inset, height: canvas - 2 * inset)
    let radius = body.width * cornerRadiusFraction

    // Rounded-rect body.
    let bodyPath = NSBezierPath(roundedRect: body, xRadius: radius, yRadius: radius)

    NSGraphicsContext.saveGraphicsState()
    bodyPath.addClip()

    // Diagonal indigo→violet gradient matching Theme.accent.
    if let gradient = NSGradient(
        colors: [
            NSColor(calibratedRed: 0.39, green: 0.40, blue: 0.95, alpha: 1.0),
            NSColor(calibratedRed: 0.48, green: 0.38, blue: 0.96, alpha: 1.0),
            NSColor(calibratedRed: 0.20, green: 0.16, blue: 0.52, alpha: 1.0),
        ],
        atLocations: [0.0, 0.5, 1.0], colorSpace: .deviceRGB
    ) {
        gradient.draw(in: body, angle: -55)
    }

    // Soft top highlight for depth.
    if let highlight = NSGradient(
        colors: [
            NSColor(white: 1.0, alpha: 0.16),
            NSColor(white: 1.0, alpha: 0.0),
        ],
        atLocations: [0.0, 1.0], colorSpace: .deviceRGB
    ) {
        highlight.draw(in: CGRect(x: body.minX, y: body.maxY - body.height * 0.45,
                                  width: body.width, height: body.height * 0.45), angle: 90)
    }

    // Dumbbell glyph, centered.
    let glyphPoint = body.width * 0.52
    if let glyph = whiteDumbbell(pointSize: glyphPoint) {
        let gs = glyph.size
        let glyphRect = CGRect(
            x: body.midX - gs.width / 2,
            y: body.midY - gs.height / 2,
            width: gs.width,
            height: gs.height
        )
        // Subtle shadow.
        NSGraphicsContext.saveGraphicsState()
        let shadow = NSShadow()
        shadow.shadowBlurRadius = body.width * 0.03
        shadow.shadowOffset = NSSize(width: 0, height: -body.width * 0.012)
        shadow.shadowColor = NSColor.black.withAlphaComponent(0.35)
        shadow.set()
        glyph.draw(in: glyphRect, from: .zero, operation: .sourceOver, fraction: 1.0)
        NSGraphicsContext.restoreGraphicsState()
    }

    NSGraphicsContext.restoreGraphicsState() // end clip

    // Thin inner border for definition.
    NSColor(white: 1.0, alpha: 0.10).setStroke()
    let borderPath = NSBezierPath(roundedRect: body.insetBy(dx: 1, dy: 1),
                                  xRadius: radius - 1, yRadius: radius - 1)
    borderPath.lineWidth = max(1, canvas * 0.002)
    borderPath.stroke()

    NSGraphicsContext.restoreGraphicsState()
    return rep
}

// MARK: - Render iconset

let root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
let iconsetDir = root.appendingPathComponent("build/AppIcon.iconset")
try? FileManager.default.removeItem(at: iconsetDir)
try FileManager.default.createDirectory(at: iconsetDir, withIntermediateDirectories: true)

let sizes: [(name: String, px: Int)] = [
    ("icon_16x16", 16), ("icon_16x16@2x", 32),
    ("icon_32x32", 32), ("icon_32x32@2x", 64),
    ("icon_128x128", 128), ("icon_128x128@2x", 256),
    ("icon_256x256", 256), ("icon_256x256@2x", 512),
    ("icon_512x512", 512), ("icon_512x512@2x", 1024),
]

for entry in sizes {
    guard let rep = drawIcon(px: entry.px),
          let png = rep.representation(using: .png, properties: [:]) else {
        FileHandle.standardError.write("Failed to render \(entry.name)\n".data(using: .utf8)!)
        exit(1)
    }
    let url = iconsetDir.appendingPathComponent("\(entry.name).png")
    try png.write(to: url)
    print("wrote \(url.lastPathComponent)")
}

let icnsURL = root.appendingPathComponent("Resources/AppIcon.icns")
let process = Process()
process.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
process.arguments = ["-c", "icns", iconsetDir.path, "-o", icnsURL.path]
try process.run()
process.waitUntilExit()
guard process.terminationStatus == 0 else {
    FileHandle.standardError.write("iconutil failed\n".data(using: .utf8)!)
    exit(1)
}
print("wrote \(icnsURL.path)")