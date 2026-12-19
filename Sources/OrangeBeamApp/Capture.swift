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
private struct CachedTile {
    let sequence: UInt64
    let pointRect: CGRect
    let image: CGImage
}

/// ScreenCaptureKit capture, with own-process windows excluded from the stream.
/// Frame delivery and mutable state are confined to the main dispatch queue.
final class ScreenCapture: NSObject, SCStreamOutput, SCStreamDelegate {
    private var epoch: UInt64 = 0
    private var displayID: UInt32?
    private var width = 0
    private var height = 0
    private var stream: SCStream?
    private var ciContext: CIContext?
    /// Latest captured frame, kept lazy: the output callback must not rasterize.
    private var source: CIImage?
    private var tileCache: CachedTile?
    private var sequence: UInt64 = 0
    private var lastError: String?

    /// Start or keep capturing a display; changing display bumps the epoch so
    /// late callbacks from the previous stream are rejected.
    func start(displayID: UInt32, width: Int, height: Int) {
        if self.displayID == displayID {
            return
        }
        stop()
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
        tileCache = nil
        ciContext = nil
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
        // A circle of `radius` drawn at `zoom` samples this much of the screen.
        let needHalf = radius / zoom + NEED_MARGIN_POINTS
        let nx0 = min(max(center.x - needHalf, 0.0), viewSize.width)
        let ny0 = min(max(center.y - needHalf, 0.0), viewSize.height)
        let nx1 = min(max(center.x + needHalf, 0.0), viewSize.width)
        let ny1 = min(max(center.y + needHalf, 0.0), viewSize.height)
        let needed = CGRect(x: nx0, y: ny0, width: nx1 - nx0, height: ny1 - ny0)
        if let cached = tileCache,
           cached.sequence == sequence,
           rectContains(outer: cached.pointRect, inner: needed) {
            return (sequence, cached.pointRect, cached.image)
        }
        guard let (pixelRect, pointRect) = tileBounds(
            extent: source.extent,
            center: center,
            radius: radius,
            zoom: zoom,
            scale: scale
        ) else {
            return nil
        }
        let context: CIContext
        if let existing = ciContext {
            context = existing
        } else {
            let created = CIContext(options: nil)
            ciContext = created
            context = created
        }
        guard let image = context.createCGImage(source, from: pixelRect) else {
            return nil
        }
        tileCache = CachedTile(sequence: sequence, pointRect: pointRect, image: image)
        return (sequence, pointRect, image)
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
            self.tileCache = nil
        }
    }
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
