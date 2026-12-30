#!/usr/bin/env swift
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

// Renders the F1 flat Orange Beam icon mathematically (same geometry as
// assets/icon/OrangeBeam.svg) into a full .iconset and AppIcon.icns.
let arguments = CommandLine.arguments
guard arguments.count == 3 else {
    FileHandle.standardError.write(Data("usage: swift scripts/render-app-icon.swift ICONSET_DIR ICNS_OUT\n".utf8))
    exit(2)
}
let iconsetURL = URL(fileURLWithPath: arguments[1])
let icnsURL = URL(fileURLWithPath: arguments[2])
let fm = FileManager.default
try? fm.removeItem(at: iconsetURL)
try fm.createDirectory(at: iconsetURL, withIntermediateDirectories: true)
try fm.createDirectory(at: icnsURL.deletingLastPathComponent(), withIntermediateDirectories: true)

let canvas: CGFloat = 1024
let orange = CGColor(srgbRed: 1.0, green: 98.0 / 255.0, blue: 0.0, alpha: 1.0)
let white = CGColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 1.0)

func render(size: Int) throws -> Data {
    let scale = CGFloat(size) / canvas
    guard let context = CGContext(
        data: nil,
        width: size,
        height: size,
        bitsPerComponent: 8,
        bytesPerRow: 0,
        space: CGColorSpace(name: CGColorSpace.sRGB)!,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ) else {
        throw NSError(domain: "render-app-icon", code: 1, userInfo: [NSLocalizedDescriptionKey: "Cannot create context"])
    }
    context.setShouldAntialias(true)
    context.interpolationQuality = .high
    context.clear(CGRect(x: 0, y: 0, width: size, height: size))
    context.scaleBy(x: scale, y: scale)

    // Rounded-rectangle body per macOS HIG: 824x824 centred on 1024.
    let body = CGRect(x: 100, y: 100, width: 824, height: 824)
    context.addPath(CGPath(roundedRect: body, cornerWidth: 185.4, cornerHeight: 185.4, transform: nil))
    context.setFillColor(orange)
    context.fillPath()

    // Ring: outer radius 280, inner radius 222 (midline 251, width 58).
    let center = CGPoint(x: 512, y: 512)
    let ringRadius: CGFloat = 251
    context.setStrokeColor(white)
    context.setLineWidth(58)
    context.addEllipse(in: CGRect(x: center.x - ringRadius, y: center.y - ringRadius, width: ringRadius * 2, height: ringRadius * 2))
    context.strokePath()

    // Three rounded vertical waveform bars, middle taller.
    let bars: [(CGFloat, CGFloat, CGFloat)] = [
        (416, 424, 176),
        (512, 384, 256),
        (608, 424, 176),
    ]
    for (midX, minY, height) in bars {
        let bar = CGRect(x: midX - 32, y: minY, width: 64, height: height)
        context.addPath(CGPath(roundedRect: bar, cornerWidth: 32, cornerHeight: 32, transform: nil))
        context.setFillColor(white)
        context.fillPath()
    }

    guard let image = context.makeImage() else {
        throw NSError(domain: "render-app-icon", code: 2, userInfo: [NSLocalizedDescriptionKey: "Cannot make image"])
    }
    let data = NSMutableData()
    guard let destination = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else {
        throw NSError(domain: "render-app-icon", code: 3, userInfo: [NSLocalizedDescriptionKey: "Cannot create PNG destination"])
    }
    CGImageDestinationAddImage(destination, image, nil)
    guard CGImageDestinationFinalize(destination) else {
        throw NSError(domain: "render-app-icon", code: 4, userInfo: [NSLocalizedDescriptionKey: "Cannot finalize PNG"])
    }
    return data as Data
}

let namesBySize: [Int: [String]] = [
    16: ["icon_16x16.png"],
    32: ["icon_16x16@2x.png", "icon_32x32.png"],
    64: ["icon_32x32@2x.png"],
    128: ["icon_128x128.png"],
    256: ["icon_128x128@2x.png", "icon_256x256.png"],
    512: ["icon_256x256@2x.png", "icon_512x512.png"],
    1024: ["icon_512x512@2x.png"],
]
for size in namesBySize.keys.sorted() {
    let data = try render(size: size)
    for name in namesBySize[size]! {
        try data.write(to: iconsetURL.appendingPathComponent(name))
    }
}

let iconutil = Process()
iconutil.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
iconutil.arguments = ["-c", "icns", iconsetURL.path, "-o", icnsURL.path]
try iconutil.run()
iconutil.waitUntilExit()
guard iconutil.terminationStatus == 0 else {
    FileHandle.standardError.write(Data("iconutil failed with status \(iconutil.terminationStatus)\n".utf8))
    exit(1)
}
print("Rendered \(iconsetURL.path) and \(icnsURL.path)")
