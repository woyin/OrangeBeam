import AppKit
import CoreGraphics
import CoreImage
import Foundation
import OrangeBeamCore

func qaBitmap() throws -> NSBitmapImageRep {
    guard let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil,
        pixelsWide: 800,
        pixelsHigh: 450,
        bitsPerSample: 8,
        samplesPerPixel: 4,
        hasAlpha: true,
        isPlanar: false,
        colorSpaceName: .deviceRGB,
        bytesPerRow: 0,
        bitsPerPixel: 0
    ) else {
        throw MessageError("Cannot allocate QA bitmap")
    }
    return rep
}

func beginQAContext(_ bitmap: NSBitmapImageRep) throws {
    guard let context = NSGraphicsContext(bitmapImageRep: bitmap) else {
        throw MessageError("Cannot create graphics context")
    }
    NSGraphicsContext.current = context
}

func qaImage(_ bitmap: NSBitmapImageRep) throws -> NSImage {
    guard let cgImage = bitmap.cgImage else {
        throw MessageError("Missing CGImage")
    }
    return NSImage(cgImage: cgImage, size: NSSize(width: 800.0, height: 450.0))
}

func qaBytes(_ bitmap: NSBitmapImageRep) -> Data {
    guard let pointer = bitmap.bitmapData else { return Data() }
    return Data(bytes: pointer, count: bitmap.bytesPerRow * bitmap.pixelsHigh)
}

func writePNG(_ bitmap: NSBitmapImageRep, to url: URL) throws {
    guard let png = bitmap.representation(using: .png, properties: [:]) else {
        throw MessageError("PNG encoding failed")
    }
    try png.write(to: url)
}

private func drawSyntheticSource(bounds: NSRect) {
    NSColor(srgbRed: 0.96, green: 0.97, blue: 0.99, alpha: 1.0).setFill()
    bounds.fill(using: .copy)
    for row in 0..<5 {
        for column in 0..<9 {
            let x = 40.0 + CGFloat(column) * 80.0
            let y = 30.0 + CGFloat(row) * 80.0
            let color: NSColor
            if (row + column) % 2 == 0 {
                color = NSColor(srgbRed: 0.16, green: 0.41, blue: 0.80, alpha: 1.0)
            } else {
                color = NSColor(srgbRed: 0.95, green: 0.61, blue: 0.17, alpha: 1.0)
            }
            color.setFill()
            NSBezierPath(
                rect: NSRect(x: x, y: y, width: 45.0, height: 35.0)
            ).fill()
            NSColor(srgbRed: 0.12, green: 0.17, blue: 0.24, alpha: 1.0).setFill()
            NSBezierPath(
                rect: NSRect(x: x, y: y + 43.0, width: 55.0, height: 3.0)
            ).fill()
            NSBezierPath(
                rect: NSRect(x: x, y: y + 50.0, width: 35.0, height: 3.0)
            ).fill()
        }
    }
}

func differingByteCount(_ a: Data, _ b: Data) -> Int? {
    guard a.count == b.count else { return nil }
    var differing = 0
    for (lhs, rhs) in zip(a, b) where lhs != rhs {
        differing += 1
    }
    return differing
}

private func qaMagnifyViewBitmap(
    bounds: NSRect,
    center: NSPoint,
    image: NSImage,
    imageRect: NSRect?
) throws -> NSBitmapImageRep {
    let view = OverlayView(frame: bounds)
    view.effect = .magnify
    view.center = center
    view.radius = 60.0
    view.shade = 0.6
    view.zoom = 2.0
    view.image = image
    view.imageRect = imageRect
    let layer = try qaBitmap()
    try beginQAContext(layer)
    view.draw(bounds)
    return layer
}

/// Offscreen magnifier: the pointer-local tile must render exactly the pixels
/// the whole-screen frame rendered, and a 4K frame must cost less to rasterize.
private func qaMagnifyTile(
    background: NSBitmapImageRep,
    bounds: NSRect
) throws {
    let ciContext = CIContext(options: nil)
    guard let plain = background.cgImage else {
        throw MessageError("Missing CGImage")
    }
    let ciSource = CIImage(cgImage: plain)
    guard let fullCG = ciContext.createCGImage(ciSource, from: bounds) else {
        throw MessageError("Full-frame rasterization failed")
    }
    let fullImage = NSImage(cgImage: fullCG, size: bounds.size)
    for pointer in [NSPoint(x: 400.0, y: 225.0), NSPoint(x: 90.0, y: 70.0)] {
        guard let tile = tileBounds(
            extent: bounds,
            center: pointer,
            radius: 60.0,
            zoom: 2.0,
            scale: 1.0
        ) else {
            throw MessageError("tileBounds returned no tile for the QA view")
        }
        guard let tileCG = ciContext.createCGImage(ciSource, from: tile.pixelRect) else {
            throw MessageError("Tile rasterization failed")
        }
        let tileImage = NSImage(cgImage: tileCG, size: tile.pointRect.size)
        let whole = try qaMagnifyViewBitmap(
            bounds: bounds,
            center: pointer,
            image: fullImage,
            imageRect: nil
        )
        let crop = try qaMagnifyViewBitmap(
            bounds: bounds,
            center: pointer,
            image: tileImage,
            imageRect: tile.pointRect
        )
        guard let differing = differingByteCount(qaBytes(whole), qaBytes(crop)) else {
            throw MessageError("magnify tile crop produced a different bitmap size")
        }
        if differing != 0 {
            throw MessageError(
                String(
                    format: "magnify tile crop at (%.0f, %.0f): %d bytes differ",
                    pointer.x,
                    pointer.y,
                    differing
                )
            )
        }
    }
    print("PASS magnify tile crop: identical (radius=60, zoom=2, centre and lower left)")
    let extent4k = NSRect(x: 0.0, y: 0.0, width: 3840.0, height: 2160.0)
    guard let tile4k = tileBounds(
        extent: extent4k,
        center: NSPoint(x: 960.0, y: 540.0),
        radius: 150.0,
        zoom: 2.0,
        scale: 2.0
    ) else {
        throw MessageError("4K tile bounds returned no tile")
    }
    let share = tile4k.pixelRect.size.width * tile4k.pixelRect.size.height
        / (extent4k.size.width * extent4k.size.height) * 100.0
    if share >= 10.0 {
        throw MessageError(
            String(format: "4K magnifier tile is unexpectedly large: %.1f%%", share)
        )
    }
    print(
        String(
            format: "PASS magnify 4K tile footprint: %.0fx%.0f of 3840x2160 (%.1f%% of full screen)",
            tile4k.pixelRect.size.width,
            tile4k.pixelRect.size.height,
            share
        )
    )
}

/// Deterministic offscreen checks of the same NSView drawing used by live
/// panels. Synthetic imagery only: no desktop capture or screen permission.
func runRenderFixtures(directory: URL) throws {
    guard Thread.isMainThread else {
        throw MessageError("Render QA must run on main")
    }
    _ = NSApplication.shared
    try FileManager.default.createDirectory(
        at: directory,
        withIntermediateDirectories: true
    )
    let bounds = NSRect(x: 0.0, y: 0.0, width: 800.0, height: 450.0)

    let background = try qaBitmap()
    try beginQAContext(background)
    drawSyntheticSource(bounds: bounds)
    try writePNG(background, to: directory.appendingPathComponent("synthetic-source.png"))
    let source = try qaImage(background)

    let effects: [(String, Effect)] = [
        ("spotlight", .spotlight),
        ("laser", .laser),
        ("magnify", .magnify),
        ("box", .box),
    ]
    for (name, effect) in effects {
        let view = OverlayView(frame: bounds)
        view.effect = effect
        view.center = NSPoint(x: 400.0, y: 225.0)
        view.radius = 100.0
        view.shade = 0.6
        view.zoom = 2.0
        if effect == .magnify {
            view.image = source
        }
        if effect == .box {
            view.boxDraw = .rect(NSRect(x: 300.0, y: 150.0, width: 200.0, height: 150.0))
        }
        let layer = try qaBitmap()
        try beginQAContext(layer)
        view.draw(bounds)
        guard let corner = layer.colorAt(x: 10, y: 10),
              let center = layer.colorAt(x: 400, y: 225) else {
            throw MessageError("Missing corner pixel")
        }
        let cornerAlpha = corner.alphaComponent
        let centerAlpha = center.alphaComponent
        switch effect {
        case .spotlight:
            if abs(cornerAlpha - 0.6) > 0.02 || centerAlpha > 0.01 {
                throw MessageError("Spotlight transparency check failed")
            }
        case .laser:
            if cornerAlpha > 0.01 || centerAlpha < 0.99 {
                throw MessageError("Laser transparency check failed")
            }
        case .magnify:
            if centerAlpha < 0.99 {
                throw MessageError("Magnifier image check failed")
            }
        case .box:
            if abs(cornerAlpha - 0.6) > 0.02 || centerAlpha > 0.01 {
                throw MessageError("Box transparency check failed")
            }
        }
        let result = try qaBitmap()
        try beginQAContext(result)
        source.draw(in: bounds, from: .zero, operation: .copy, fraction: 1.0)
        try qaImage(layer).draw(
            in: bounds,
            from: .zero,
            operation: .sourceOver,
            fraction: 1.0
        )
        try writePNG(result, to: directory.appendingPathComponent("\(name).png"))
        print(
            String(
                format: "PASS %@: corner alpha=%.3f, center alpha=%.3f",
                name,
                cornerAlpha,
                centerAlpha
            )
        )
    }

    // Partial repaint: after a move, repainting only the computed dirty region
    // must leave exactly the pixels a full repaint would produce.
    let scenarios: [(String, Effect, (OverlayView) -> Void)] = [
        ("spotlight move", .spotlight, { $0.center = NSPoint(x: 530.0, y: 190.0) }),
        ("spotlight resize", .spotlight, { $0.radius = 160.0 }),
        ("laser move", .laser, { $0.center = NSPoint(x: 610.0, y: 300.0) }),
        ("magnifier move", .magnify, { $0.center = NSPoint(x: 450.0, y: 260.0) }),
        ("box drag", .box, {
            $0.boxDraw = .rect(NSRect(x: 260.0, y: 120.0, width: 330.0, height: 210.0))
        }),
    ]
    for (name, effect, change) in scenarios {
        let view = OverlayView(frame: bounds)
        view.effect = effect
        view.center = NSPoint(x: 400.0, y: 225.0)
        view.radius = 100.0
        view.shade = 0.6
        view.zoom = 2.0
        if effect == .magnify {
            view.image = source
        }
        if effect == .box {
            view.boxDraw = .rect(NSRect(x: 300.0, y: 150.0, width: 200.0, height: 150.0))
        }
        let partial = try qaBitmap()
        try beginQAContext(partial)
        view.draw(bounds)
        let before = view.look()
        change(view)
        guard case let .partial(dirty) = repaintRegion(
            before: before,
            after: view.look(),
            contentChanged: false
        ) else {
            throw MessageError("\(name): expected a partial repaint")
        }
        NSGraphicsContext.saveGraphicsState()
        NSBezierPath(rect: dirty).addClip()
        view.draw(dirty)
        NSGraphicsContext.restoreGraphicsState()

        let full = try qaBitmap()
        try beginQAContext(full)
        view.draw(bounds)
        guard let differing = differingByteCount(qaBytes(partial), qaBytes(full)) else {
            throw MessageError("\(name): partial repaint produced a different bitmap size")
        }
        if differing != 0 {
            throw MessageError("\(name): partial repaint differs in \(differing) bytes")
        }
        let area = dirty.size.width * dirty.size.height / (800.0 * 450.0) * 100.0
        print(
            String(
                format: "PASS partial repaint, %@: identical, repainted %.1f%% of the view",
                name,
                area
            )
        )
    }

    try qaMagnifyTile(background: background, bounds: bounds)
    NSGraphicsContext.current = nil
}
