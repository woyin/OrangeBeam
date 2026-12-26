import CoreGraphics
import CoreImage
import CoreVideo
import Foundation
@testable import OrangeBeamAppKit
import OrangeBeamCore

private func magnifierTestBuffer(width: Int, height: Int) -> CVPixelBuffer {
    var buffer: CVPixelBuffer?
    CVPixelBufferCreate(
        kCFAllocatorDefault,
        width,
        height,
        kCVPixelFormatType_32BGRA,
        nil,
        &buffer
    )
    let pixelBuffer = buffer!
    CVPixelBufferLockBaseAddress(pixelBuffer, [])
    let base = CVPixelBufferGetBaseAddress(pixelBuffer)!
    let bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)
    for y in 0..<height {
        let row = base.advanced(by: y * bytesPerRow).assumingMemoryBound(to: UInt8.self)
        for x in 0..<width {
            row[x * 4] = UInt8((x * 255) / max(width - 1, 1))
            row[x * 4 + 1] = UInt8((y * 255) / max(height - 1, 1))
            row[x * 4 + 2] = UInt8(((x + y) * 255) / max(width + height - 2, 1))
            row[x * 4 + 3] = 255
        }
    }
    CVPixelBufferUnlockBaseAddress(pixelBuffer, [])
    return pixelBuffer
}

private func magnifierTestImage() -> CGImage {
    let provider = CGDataProvider(data: Data([255, 0, 0, 255]) as CFData)!
    return CGImage(
        width: 1,
        height: 1,
        bitsPerComponent: 8,
        bitsPerPixel: 32,
        bytesPerRow: 4,
        space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
        provider: provider,
        decode: nil,
        shouldInterpolate: false,
        intent: .defaultIntent
    )!
}

private func runMagnifierBoundsAndCacheTests() throws {
    // Cross-display: source extent may start at a non-zero origin.
    let extent = CGRect(x: 100, y: 50, width: 1920, height: 1080)
    guard let corner = tileBounds(
        extent: extent,
        center: .zero,
        radius: 60,
        zoom: 2,
        scale: 2
    ) else {
        throw MessageError("tileBounds returned no corner tile")
    }
    checkEqual(corner.pixelRect, CGRect(x: 100, y: 50, width: 316, height: 316))
    checkEqual(corner.pointRect, CGRect(x: 0, y: 0, width: 158, height: 158))

    guard let farEdge = tileBounds(
        extent: extent,
        center: CGPoint(x: 960, y: 540),
        radius: 60,
        zoom: 2,
        scale: 2
    ) else {
        throw MessageError("tileBounds returned no far-edge tile")
    }
    checkEqual(farEdge.pointRect.maxX, 960)
    checkEqual(farEdge.pointRect.maxY, 540)
    check(farEdge.pixelRect.maxX <= extent.maxX && farEdge.pixelRect.maxY <= extent.maxY)

    let need = magnifierNeedRect(
        center: CGPoint(x: 5, y: 5),
        radius: 60,
        zoom: 2,
        viewSize: CGSize(width: 1000, height: 800)
    )
    checkEqual(need, CGRect(x: 0, y: 0, width: 37, height: 37))
    let offscreen = magnifierNeedRect(
        center: CGPoint(x: -500, y: -500),
        radius: 60,
        zoom: 2,
        viewSize: CGSize(width: 1000, height: 800)
    )
    checkEqual(offscreen.size.width, 0)
    checkEqual(offscreen.size.height, 0)

    let image = magnifierTestImage()
    let cached = CachedTile(
        sequence: 7,
        pointRect: CGRect(x: 0, y: 0, width: 100, height: 100),
        image: image
    )
    check(cached.covers(sequence: 7, needed: CGRect(x: 10, y: 10, width: 20, height: 20)))
    check(cached.covers(sequence: 7, needed: .zero))
    check(!cached.covers(sequence: 8, needed: CGRect(x: 10, y: 10, width: 20, height: 20)))
    check(!cached.covers(sequence: 7, needed: CGRect(x: 90, y: 90, width: 20, height: 20)))
}

private func runMagnifierCropQualityAndCostTests() throws {
    let width = 1600
    let height = 1200
    let pixelBuffer = magnifierTestBuffer(width: width, height: height)
    let source = CIImage(cvPixelBuffer: pixelBuffer)
    let context = CIContext(options: nil)
    let center = CGPoint(x: 400, y: 300)
    let scale: CGFloat = 2

    guard let bounds = tileBounds(
        extent: source.extent,
        center: center,
        radius: 60,
        zoom: 2,
        scale: scale
    ) else {
        throw MessageError("tileBounds returned no tile for quality check")
    }
    guard let tile = magnifierTile(
        source: source,
        pixelBuffer: pixelBuffer,
        context: context,
        center: center,
        radius: 60,
        zoom: 2,
        scale: scale
    ) else {
        throw MessageError("magnifierTile returned no tile")
    }
    checkEqual(tile.pointRect, bounds.pointRect)
    checkEqual(tile.image.width, Int(bounds.pixelRect.width))
    checkEqual(tile.image.height, Int(bounds.pixelRect.height))

    // Exact pixel match with the source buffer region (BGRA, y flipped).
    let x0 = Int(bounds.pixelRect.minX - source.extent.origin.x)
    let x1 = Int(bounds.pixelRect.maxX - source.extent.origin.x)
    let y0 = Int(bounds.pixelRect.minY - source.extent.origin.y)
    let y1 = Int(bounds.pixelRect.maxY - source.extent.origin.y)
    let tileWidth = x1 - x0
    let tileHeight = y1 - y0
    let top = height - y1
    let tileData = tile.image.dataProvider!.data! as Data
    let tileRowBytes = tile.image.bytesPerRow
    checkEqual(tileRowBytes, tileWidth * 4)
    CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
    let base = CVPixelBufferGetBaseAddress(pixelBuffer)!
    let sourceRowBytes = CVPixelBufferGetBytesPerRow(pixelBuffer)
    var differing = 0
    for row in 0..<tileHeight {
        let sourceRow = base.advanced(by: (top + row) * sourceRowBytes + x0 * 4)
            .assumingMemoryBound(to: UInt8.self)
        for col in 0..<tileWidth {
            for channel in 0..<4 {
                let tileIndex = row * tileRowBytes + col * 4 + channel
                if tileData[tileData.startIndex + tileIndex]
                    != sourceRow[col * 4 + channel] {
                    differing += 1
                }
            }
        }
    }
    CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly)
    checkEqual(differing, 0)

    // Non-BGRA buffers fall back to CoreImage instead of corrupting pixels.
    var argb: CVPixelBuffer?
    CVPixelBufferCreate(
        kCFAllocatorDefault,
        64,
        64,
        kCVPixelFormatType_32ARGB,
        nil,
        &argb
    )
    let fallbackBuffer = argb!
    let fallbackSource = CIImage(cvPixelBuffer: fallbackBuffer)
    check(cropPixelBufferTile(
        fallbackBuffer,
        extent: fallbackSource.extent,
        pixelRect: CGRect(x: 0, y: 0, width: 32, height: 32)
    ) == nil)
    let fallbackTile = magnifierTile(
        source: fallbackSource,
        pixelBuffer: fallbackBuffer,
        context: context,
        center: CGPoint(x: 32, y: 32),
        radius: 10,
        zoom: 2,
        scale: 1
    )
    check(fallbackTile?.image.width == 64)
    check(fallbackTile?.image.height == 64)

    // Cost comparison on the same 4K-ish source.
    let bigBuffer = magnifierTestBuffer(width: 3840, height: 2160)
    let bigSource = CIImage(cvPixelBuffer: bigBuffer)
    let bigRect = CGRect(x: 1000, y: 600, width: 632, height: 632)
    let iterations = 20
    _ = cropPixelBufferTile(bigBuffer, extent: bigSource.extent, pixelRect: bigRect)
    _ = context.createCGImage(bigSource, from: bigRect)
    let fastStart = CFAbsoluteTimeGetCurrent()
    for _ in 0..<iterations {
        _ = cropPixelBufferTile(bigBuffer, extent: bigSource.extent, pixelRect: bigRect)
    }
    let fastMs = (CFAbsoluteTimeGetCurrent() - fastStart) * 1000 / Double(iterations)
    let ciStart = CFAbsoluteTimeGetCurrent()
    for _ in 0..<iterations {
        _ = context.createCGImage(bigSource, from: bigRect)
    }
    let ciMs = (CFAbsoluteTimeGetCurrent() - ciStart) * 1000 / Double(iterations)
    let contextStart = CFAbsoluteTimeGetCurrent()
    _ = CIContext(options: nil)
    let contextMs = (CFAbsoluteTimeGetCurrent() - contextStart) * 1000
    print(
        String(
            format: "METRIC magnifier crop 632x632: direct %.3f ms, coreimage %.3f ms; fresh CIContext %.2f ms; shared context reused",
            fastMs,
            ciMs,
            contextMs
        )
    )
    check(fastMs < ciMs)

    // Shared context survives stop() and is reused across capture sessions.
    let capture = ScreenCapture()
    let shared = ScreenCapture.sharedContext
    capture.stop()
    capture.stop()
    check(!capture.hasFrame)
    check(ScreenCapture.sharedContext === shared)
}

/// Magnifier performance, cache, edge and cross-display checks.
func runMagnifierPerformanceTests() {
    runTest("magnifier tile bounds, edges, cross-display offsets and cache") {
        try runMagnifierBoundsAndCacheTests()
    }
    runTest("magnifier crop quality, fallback, cost and stop semantics") {
        try runMagnifierCropQualityAndCostTests()
    }
}
