import AppKit
import CoreGraphics
import CoreImage
import CoreMedia
import Foundation
import OrangeBeamCore
import ScreenCaptureKit

/// Extra logical points around the magnifier source circle so small pointer
/// movements on a static screen reuse the same rasterized CGImage.
let TILE_MARGIN_POINTS: CGFloat = 128.0
/// Extra logical points beyond `radius / zoom` to cover circle antialiasing.
let NEED_MARGIN_POINTS: CGFloat = 2.0

/// Permission helpers for the screen-recording TCC service.
func hasScreenCapturePermission() -> Bool {
    CGPreflightScreenCaptureAccess()
}

/// Shows the system prompt when not yet granted; later calls only report state.
@discardableResult
func requestScreenCapturePermission() -> Bool {
    CGRequestScreenCaptureAccess()
}

/// Preflight first, request only when needed.
func ensureScreenCapturePermission() -> Bool {
    CGPreflightScreenCaptureAccess() || CGRequestScreenCaptureAccess()
}

/// The last rasterized tile, keyed by frame so a still screen rasterizes once.
struct CachedTile {
    let sequence: UInt64
    let pointRect: CGRect
    let image: CGImage

    /// Whether this tile still serves `needed` for the same captured frame.
    func covers(sequence: UInt64, needed: CGRect) -> Bool {
        self.sequence == sequence && rectContains(outer: pointRect, inner: needed)
    }
}

/// ScreenCaptureKit capture, with own-process windows excluded from the stream.
/// Frame delivery and mutable state are confined to the main dispatch queue.
final class ScreenCapture: NSObject, SCStreamOutput, SCStreamDelegate {
    /// One context for the whole process: creating a CIContext costs several
    /// milliseconds on the main queue, and `stop()` runs every time the
    /// magnifier hides. Reusing it keeps hide/show and screen switches cheap.
    static let sharedContext = CIContext(options: nil)

    private var epoch: UInt64 = 0
    private var displayID: UInt32?
    private var width = 0
    private var height = 0
    private var stream: SCStream?
    /// Latest captured frame, kept lazy: the output callback must not rasterize.
    private var source: CIImage?
    /// Backing buffer for the fast crop path; retained alongside `source`.
    private var pixelBuffer: CVPixelBuffer?
    private var tileCache: CachedTile?
    private var sequence: UInt64 = 0
    private var lastError: String?

    /// Start or keep capturing a display; changing display bumps the epoch so
    /// late callbacks from the previous stream are rejected.
    func start(displayID: UInt32, width: Int, height: Int) {
        if self.displayID == displayID && self.width == width && self.height == height {
            return
        }
        stop()
        lastError = nil
        self.displayID = displayID
        self.width = width
        self.height = height
        let epoch = self.epoch
        SCShareableContent.getWithCompletionHandler { [weak self] content, error in
            DispatchQueue.main.async {
                guard let self, self.epoch == epoch else { return }
                if let error {
                    self.lastError = error.localizedDescription
                    return
                }
                guard let content else { return }
                self.acceptContent(content, epoch: epoch)
            }
        }
    }

    func stop() {
        epoch &+= 1
        displayID = nil
        if let stream {
            stream.stopCapture(completionHandler: nil)
        }
        stream = nil
        source = nil
        pixelBuffer = nil
        tileCache = nil
    }

    /// Clear the sticky failure state after the shell has handled it.
    func clearError() {
        lastError = nil
    }

    private func acceptContent(_ content: SCShareableContent, epoch: UInt64) {
        guard epoch == self.epoch else { return }
        guard let display = content.displays.first(where: { $0.displayID == displayID }) else {
            lastError = "目标显示器已断开"
            return
        }
        let ownApps = content.applications.filter { $0.processID == getpid() }
        if ownApps.isEmpty {
            lastError = "无法从采集中排除本程序，放大镜已停止"
            return
        }
        let filter = SCContentFilter(
            display: display,
            excludingApplications: ownApps,
            exceptingWindows: []
        )
        let configuration = SCStreamConfiguration()
        configuration.width = width
        configuration.height = height
        configuration.minimumFrameInterval = CMTime(value: 1, timescale: 30)
        configuration.queueDepth = 3
        configuration.showsCursor = false
        configuration.capturesAudio = false
        let newStream = SCStream(filter: filter, configuration: configuration, delegate: self)
        do {
            try newStream.addStreamOutput(
                self,
                type: .screen,
                sampleHandlerQueue: DispatchQueue.main
            )
        } catch {
            lastError = error.localizedDescription
            return
        }
        stream = newStream
        newStream.startCapture { [weak self] error in
            DispatchQueue.main.async {
                guard let self, self.epoch == epoch else { return }
                if let error {
                    self.lastError = error.localizedDescription
                }
            }
        }
    }

    /// Rasterizes only the padded tile around `center` (view points), reusing
    /// the cached one while the frame is unchanged and the magnifier circle
    /// still fits inside it. Returns the frame sequence, the point rectangle the
    /// image covers and the image itself.
    func tile(
        center: CGPoint,
        radius: CGFloat,
        zoom: CGFloat,
        scale: CGFloat,
        viewSize: CGSize
    ) -> (sequence: UInt64, pointRect: CGRect, image: CGImage)? {
        guard let source else { return nil }
        let sequence = self.sequence
        let needed = magnifierNeedRect(
            center: center,
            radius: radius,
            zoom: zoom,
            viewSize: viewSize
        )
        if let cached = tileCache, cached.covers(sequence: sequence, needed: needed) {
            return (sequence, cached.pointRect, cached.image)
        }
        guard let tile = magnifierTile(
            source: source,
            pixelBuffer: pixelBuffer,
            context: Self.sharedContext,
            center: center,
            radius: radius,
            zoom: zoom,
            scale: scale
        ) else {
            return nil
        }
        tileCache = CachedTile(sequence: sequence, pointRect: tile.pointRect, image: tile.image)
        return (sequence, tile.pointRect, tile.image)
    }

    /// Whether a frame is available, without cloning the image to check it.
    var hasFrame: Bool {
        source != nil
    }

    var error: String? {
        lastError
    }

    // MARK: SCStreamOutput

    /// The output queue is explicitly DispatchQueue.main. Ignore callbacks
    /// from a stopped/replaced stream, including late frames during switching.
    func stream(
        _ stream: SCStream,
        didOutputSampleBuffer sampleBuffer: CMSampleBuffer,
        of type: SCStreamOutputType
    ) {
        guard type == .screen, let current = self.stream, current === stream else {
            return
        }
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else {
            return
        }
        // Only the lazy source is stored. Rasterizing a whole 4K/5K screen here
        // stalled the main queue up to 30 times per second; the tile is now
        // cropped on demand in `tile`.
        source = CIImage(cvPixelBuffer: pixelBuffer)
        self.pixelBuffer = pixelBuffer
        sequence &+= 1
    }

    // MARK: SCStreamDelegate

    /// ScreenCaptureKit does not promise this callback's thread; hop to main
    /// before touching mutable state.
    func stream(_ stream: SCStream, didStopWithError error: Error) {
        DispatchQueue.main.async { [weak self] in
            guard let self, let current = self.stream, current === stream else {
                return
            }
            self.lastError = error.localizedDescription
            self.source = nil
            self.pixelBuffer = nil
            self.tileCache = nil
        }
    }
}

/// Region (in view points) the magnifier circle samples for the current
/// pointer, clamped to the view so an off-screen pointer yields an empty rect.
func magnifierNeedRect(
    center: CGPoint,
    radius: CGFloat,
    zoom: CGFloat,
    viewSize: CGSize
) -> CGRect {
    let needHalf = radius / zoom + NEED_MARGIN_POINTS
    let x0 = min(max(center.x - needHalf, 0.0), viewSize.width)
    let y0 = min(max(center.y - needHalf, 0.0), viewSize.height)
    let x1 = min(max(center.x + needHalf, 0.0), viewSize.width)
    let y1 = min(max(center.y + needHalf, 0.0), viewSize.height)
    return CGRect(x: x0, y: y0, width: x1 - x0, height: y1 - y0)
}

/// Crops the padded tile for `center`, preferring a direct BGRA copy and
/// falling back to CoreImage for other pixel formats.
func magnifierTile(
    source: CIImage,
    pixelBuffer: CVPixelBuffer?,
    context: CIContext,
    center: CGPoint,
    radius: CGFloat,
    zoom: CGFloat,
    scale: CGFloat
) -> (pointRect: CGRect, image: CGImage)? {
    guard let (pixelRect, pointRect) = tileBounds(
        extent: source.extent,
        center: center,
        radius: radius,
        zoom: zoom,
        scale: scale
    ) else {
        return nil
    }
    if let pixelBuffer,
       let image = cropPixelBufferTile(pixelBuffer, extent: source.extent, pixelRect: pixelRect) {
        return (pointRect, image)
    }
    guard let image = context.createCGImage(source, from: pixelRect) else {
        return nil
    }
    return (pointRect, image)
}

/// Copies the tile straight out of a BGRA capture buffer instead of rendering
/// through CoreImage (~0.1ms vs ~1.9ms for a 632x632 tile on a 4K frame).
/// Returns nil for any other pixel format so the caller falls back to
/// CoreImage and keeps color handling unchanged.
func cropPixelBufferTile(
    _ pixelBuffer: CVPixelBuffer,
    extent: CGRect,
    pixelRect: CGRect
) -> CGImage? {
    guard CVPixelBufferGetPixelFormatType(pixelBuffer) == kCVPixelFormatType_32BGRA else {
        return nil
    }
    let x0 = Int((pixelRect.minX - extent.origin.x).rounded())
    let x1 = Int((pixelRect.maxX - extent.origin.x).rounded())
    let y0 = Int((pixelRect.minY - extent.origin.y).rounded())
    let y1 = Int((pixelRect.maxY - extent.origin.y).rounded())
    let fullWidth = CVPixelBufferGetWidth(pixelBuffer)
    let fullHeight = CVPixelBufferGetHeight(pixelBuffer)
    guard x0 >= 0, y0 >= 0, x1 <= fullWidth, y1 <= fullHeight, x1 > x0, y1 > y0 else {
        return nil
    }
    CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
    defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }
    guard let base = CVPixelBufferGetBaseAddress(pixelBuffer) else { return nil }
    let bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)
    let width = x1 - x0
    let height = y1 - y0
    let tileRowBytes = width * 4
    // CoreImage rects are y-up; pixel buffer rows are y-down.
    let top = fullHeight - y1
    var data = Data(count: tileRowBytes * height)
    data.withUnsafeMutableBytes { destination in
        guard let out = destination.bindMemory(to: UInt8.self).baseAddress else { return }
        for row in 0..<height {
            let sourceRow = base.advanced(by: (top + row) * bytesPerRow + x0 * 4)
            memcpy(out + row * tileRowBytes, sourceRow, tileRowBytes)
        }
    }
    guard let provider = CGDataProvider(data: data as CFData) else { return nil }
    let colorSpace = CVImageBufferGetColorSpace(pixelBuffer)?.takeUnretainedValue()
        ?? CGColorSpaceCreateDeviceRGB()
    return CGImage(
        width: width,
        height: height,
        bitsPerComponent: 8,
        bitsPerPixel: 32,
        bytesPerRow: tileRowBytes,
        space: colorSpace,
        bitmapInfo: CGBitmapInfo(
            rawValue: CGImageAlphaInfo.premultipliedFirst.rawValue
                | CGBitmapInfo.byteOrder32Little.rawValue
        ),
        provider: provider,
        decode: nil,
        shouldInterpolate: false,
        intent: .defaultIntent
    )
}

/// Computes integer-aligned `(pixelRect, pointRect)` for a padded tile around
/// `center` (in view points), clamped to `extent` (in pixels).
func tileBounds(
    extent: CGRect,
    center: CGPoint,
    radius: CGFloat,
    zoom: CGFloat,
    scale: CGFloat
) -> (pixelRect: CGRect, pointRect: CGRect)? {
    let half = radius / zoom + TILE_MARGIN_POINTS
    let maxX = extent.origin.x + extent.size.width
    let maxY = extent.origin.y + extent.size.height
    func clamp(_ value: CGFloat, _ low: CGFloat, _ high: CGFloat) -> CGFloat {
        min(max(value, low), high)
    }
    let x0 = clamp(
        (extent.origin.x + (center.x - half) * scale).rounded(.down),
        extent.origin.x,
        maxX
    )
    let y0 = clamp(
        (extent.origin.y + (center.y - half) * scale).rounded(.down),
        extent.origin.y,
        maxY
    )
    let x1 = clamp(
        (extent.origin.x + (center.x + half) * scale).rounded(.up),
        extent.origin.x,
        maxX
    )
    let y1 = clamp(
        (extent.origin.y + (center.y + half) * scale).rounded(.up),
        extent.origin.y,
        maxY
    )
    if x1 <= x0 || y1 <= y0 {
        return nil
    }
    let pixelRect = CGRect(
        x: x0,
        y: y0,
        width: x1 - x0,
        height: y1 - y0
    )
    let pointRect = CGRect(
        x: (x0 - extent.origin.x) / scale,
        y: (y0 - extent.origin.y) / scale,
        width: (x1 - x0) / scale,
        height: (y1 - y0) / scale
    )
    return (pixelRect, pointRect)
}

/// Whether a cached tile still covers everything the magnifier circle samples.
/// An empty need (the pointer is off screen) is always covered.
func rectContains(outer: CGRect, inner: CGRect) -> Bool {
    let tolerance: CGFloat = 1e-6
    return inner.size.width <= 0.0
        || inner.size.height <= 0.0
        || (inner.origin.x >= outer.origin.x - tolerance
            && inner.origin.y >= outer.origin.y - tolerance
            && inner.origin.x + inner.size.width <= outer.origin.x + outer.size.width + tolerance
            && inner.origin.y + inner.size.height <= outer.origin.y + outer.size.height + tolerance)
}
