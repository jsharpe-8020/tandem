import AppKit
import CoreGraphics
import CoreText
import CoreMedia
import CoreVideo
import Foundation
import ImageIO
import ScreenCaptureKit
import UniformTypeIdentifiers
import VideoToolbox
import Vision

/// On-device Vision OCR detection in returned image pixel coordinates (top-left origin).
public struct OCRBox: Sendable {
    public let text: String
    public let confidence: Double
    public let rect: ImageRect

    public func toDict() -> [String: Any] {
        [
            "text": text,
            "confidence": (confidence * 1000).rounded() / 1000,
            "rect": rect.toArray(),
            "center": [Int(rect.center.x.rounded()), Int(rect.center.y.rounded())]
        ]
    }
}

/// Zero-ML Set-of-Marks bounding box drawn in image pixel coordinates (top-left origin).
public struct SOMBox: Sendable {
    public let ref: String
    public let rect: ImageRect

    public init(ref: String, rect: ImageRect) {
        self.ref = ref
        self.rect = rect
    }
}

/// Result of a window-targeted ScreenCaptureKit screenshot + coordinate transform.
public struct CaptureResult {
    public let imageId: String
    public let imagePath: String
    public let mimeType: String
    public let base64Data: String
    public let width: Int
    public let height: Int
    public let transform: ImageTransform
    public let cgImage: CGImage
    public let redactedSecretCount: Int
    public let captureSource: String
    public let dirtyRegions: [ImageRect]
    public let somCount: Int

    public init(
        imageId: String,
        imagePath: String,
        mimeType: String,
        base64Data: String,
        width: Int,
        height: Int,
        transform: ImageTransform,
        cgImage: CGImage,
        redactedSecretCount: Int,
        captureSource: String = "cold_sck",
        dirtyRegions: [ImageRect] = [],
        somCount: Int = 0
    ) {
        self.imageId = imageId
        self.imagePath = imagePath
        self.mimeType = mimeType
        self.base64Data = base64Data
        self.width = width
        self.height = height
        self.transform = transform
        self.cgImage = cgImage
        self.redactedSecretCount = redactedSecretCount
        self.captureSource = captureSource
        self.dirtyRegions = dirtyRegions
        self.somCount = somCount
    }
}

/// Pure testable snapshot descriptor for warm `SCStream` frame reuse validation.
public struct WarmFrameMetadata: Sendable {
    public let windowId: CGWindowID
    public let windowFrame: GlobalRect
    public let capturedAt: CFAbsoluteTime
    public let dirtyRects: [ImageRect]

    public init(windowId: CGWindowID, windowFrame: GlobalRect, capturedAt: CFAbsoluteTime, dirtyRects: [ImageRect] = []) {
        self.windowId = windowId
        self.windowFrame = windowFrame
        self.capturedAt = capturedAt
        self.dirtyRects = dirtyRects
    }

    /// Returns true strictly when the warm frame matches `windowId`, is within `maxAgeSec`,
    /// was captured strictly AFTER `lastMutationTime`, and matches window bounds within `1.0` pt.
    public func isReusable(
        forWindowId targetWindowId: CGWindowID,
        targetFrame: GlobalRect,
        now: CFAbsoluteTime,
        lastMutationTime: CFAbsoluteTime,
        maxAgeSec: CFAbsoluteTime = 0.150
    ) -> Bool {
        guard windowId == targetWindowId else { return false }
        guard capturedAt > lastMutationTime else { return false }
        guard (now - capturedAt) >= 0 && (now - capturedAt) < maxAgeSec else { return false }
        let dx = abs(windowFrame.x - targetFrame.x)
        let dy = abs(windowFrame.y - targetFrame.y)
        let dw = abs(windowFrame.width - targetFrame.width)
        let dh = abs(windowFrame.height - targetFrame.height)
        return dx <= 1.0 && dy <= 1.0 && dw <= 1.0 && dh <= 1.0
    }
}

private final class WarmFrameBuffer: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var pixelBuffer: CVPixelBuffer?
    private var metadata: WarmFrameMetadata?
    private(set) var activeWindowId: CGWindowID?
    private var activeFrame: GlobalRect = GlobalRect(x: 0, y: 0, width: 0, height: 0)
    private var stream: SCStream?
    private let sampleQueue = DispatchQueue(label: "tandem.warm-stream", qos: .userInteractive)

    func configure(windowId: CGWindowID, frame: GlobalRect, stream: SCStream) {
        lock.lock()
        self.activeWindowId = windowId
        self.activeFrame = frame
        self.stream = stream
        self.pixelBuffer = nil
        self.metadata = nil
        lock.unlock()
    }

    func updateFrameBounds(_ frame: GlobalRect) {
        lock.lock()
        self.activeFrame = frame
        lock.unlock()
    }

    func latestReusableImage(
        windowId: CGWindowID,
        windowFrame: GlobalRect,
        lastMutationTime: CFAbsoluteTime,
        maxAgeSec: CFAbsoluteTime = 0.150
    ) -> (image: CGImage, frame: GlobalRect, dirtyRects: [ImageRect])? {
        let now = CFAbsoluteTimeGetCurrent()
        lock.lock()
        guard let meta = metadata,
              let pb = pixelBuffer,
              meta.isReusable(
                forWindowId: windowId,
                targetFrame: windowFrame,
                now: now,
                lastMutationTime: lastMutationTime,
                maxAgeSec: maxAgeSec
              ) else {
            lock.unlock()
            return nil
        }
        let dirty = meta.dirtyRects
        lock.unlock()

        var cgOut: CGImage?
        let status = VTCreateCGImageFromCVPixelBuffer(pb, options: nil, imageOut: &cgOut)
        guard status == noErr, let img = cgOut else { return nil }
        return (img, meta.windowFrame, dirty)
    }

    func stop() -> SCStream? {
        lock.lock()
        let s = stream
        stream = nil
        activeWindowId = nil
        pixelBuffer = nil
        metadata = nil
        lock.unlock()
        return s
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen,
              let pb = CMSampleBufferGetImageBuffer(sampleBuffer) else {
            return
        }
        var dirty: [ImageRect] = []
        if let rawAttachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[String: Any]],
           let first = rawAttachments.first,
           let rectDicts = first[SCStreamFrameInfo.dirtyRects.rawValue] as? [CFDictionary] {
            dirty.reserveCapacity(rectDicts.count)
            for dict in rectDicts {
                if let r = CGRect(dictionaryRepresentation: dict), r.width > 0, r.height > 0 {
                    dirty.append(ImageRect(x: Double(r.origin.x), y: Double(r.origin.y), width: Double(r.size.width), height: Double(r.size.height)))
                }
            }
        }
        let now = CFAbsoluteTimeGetCurrent()
        lock.lock()
        guard self.stream === stream, let wid = activeWindowId else {
            lock.unlock()
            return
        }
        self.pixelBuffer = pb
        self.metadata = WarmFrameMetadata(windowId: wid, windowFrame: activeFrame, capturedAt: now, dirtyRects: dirty)
        lock.unlock()
    }

    func stream(_ stream: SCStream, didStopWithError error: any Error) {
        lock.lock()
        if self.stream === stream {
            self.stream = nil
            self.activeWindowId = nil
            self.pixelBuffer = nil
            self.metadata = nil
        }
        lock.unlock()
    }
}

/// Window-targeted ScreenCaptureKit capture, warm `SCStream` frame cache, secret-rect pixel redaction, grid overlay, and Apple Vision OCR.
public final class CaptureEngine {
    private let slotLock = NSLock()
    private var captureInFlight = false
    private let warmBuffer = WarmFrameBuffer()
    private var warmStarting = false
    private var warmGeneration: UInt64 = 0

    public init() {}

    public func hasScreenRecordingPermission() -> Bool {
        CGPreflightScreenCaptureAccess()
    }

    public func tryAcquireCaptureSlot() -> Bool {
        slotLock.lock()
        defer { slotLock.unlock() }
        if captureInFlight { return false }
        captureInFlight = true
        return true
    }

    public func releaseCaptureSlot() {
        slotLock.lock()
        captureInFlight = false
        slotLock.unlock()
    }

    public func stopWarmStream() {
        slotLock.lock()
        warmStarting = false
        warmGeneration &+= 1
        slotLock.unlock()
        if let s = warmBuffer.stop() {
            Task.detached(priority: .utility) {
                try? await s.stopCapture()
            }
        }
    }

    private func ensureWarmStream(for scWindow: SCWindow, frame: GlobalRect) {
        guard TandemEnv.get("TANDEM_WARM_STREAM", legacy: "AGY_CU_WARM_STREAM") != "0" else { return }
        if warmBuffer.activeWindowId == scWindow.windowID {
            warmBuffer.updateFrameBounds(frame)
            return
        }
        slotLock.lock()
        if warmStarting {
            slotLock.unlock()
            return
        }
        warmStarting = true
        slotLock.unlock()

        stopWarmStream()
        let gen = slotLock.withLock { () -> UInt64 in
            warmStarting = true
            return warmGeneration
        }
        let wid = scWindow.windowID
        let buffer = warmBuffer
        Task.detached(priority: .utility) { [weak self] in
            defer {
                if let self {
                    self.slotLock.withLock {
                        if self.warmGeneration == gen {
                            self.warmStarting = false
                        }
                    }
                }
            }
            guard let self, self.slotLock.withLock({ self.warmGeneration == gen }) else { return }
            let filter = SCContentFilter(desktopIndependentWindow: scWindow)
            let config = SCStreamConfiguration()
            let scale = max(1.0, Double(filter.pointPixelScale))
            config.width = max(1, Int((Double(scWindow.frame.width) * scale).rounded()))
            config.height = max(1, Int((Double(scWindow.frame.height) * scale).rounded()))
            config.minimumFrameInterval = CMTime(value: 1, timescale: 15)
            config.queueDepth = 1
            config.showsCursor = false
            config.capturesAudio = false
            let stream = SCStream(filter: filter, configuration: config, delegate: buffer)
            do {
                try stream.addStreamOutput(buffer, type: .screen, sampleHandlerQueue: DispatchQueue(label: "tandem.warm-stream.out", qos: .userInteractive))
                guard self.slotLock.withLock({ self.warmGeneration == gen }) else { return }
                buffer.configure(windowId: wid, frame: frame, stream: stream)
                try await stream.startCapture()
                if !self.slotLock.withLock({ self.warmGeneration == gen }) {
                    _ = buffer.stop()
                    try? await stream.stopCapture()
                }
            } catch {
                _ = buffer.stop()
            }
        }
    }

    /// Merge, pad, noise-filter, and clamp ScreenCaptureKit dirty rectangles (adapted from OnlyTerp/gpuview).
    public static func mergeDirtyRects(
        _ rects: [ImageRect],
        bounds: ImageRect,
        minAreaPx: Double = 400,
        padPx: Double = 12,
        mergeGapPx: Double = 24,
        maxRegions: Int = 6
    ) -> [ImageRect] {
        guard bounds.width > 0, bounds.height > 0 else { return [] }
        var filtered: [ImageRect] = []
        for r in rects {
            guard r.width > 0, r.height > 0, (r.width * r.height) >= minAreaPx else { continue }
            let x1 = max(bounds.x, r.x - padPx)
            let y1 = max(bounds.y, r.y - padPx)
            let x2 = min(bounds.maxX, r.maxX + padPx)
            let y2 = min(bounds.maxY, r.maxY + padPx)
            if x2 > x1 && y2 > y1 {
                filtered.append(ImageRect(x: x1, y: y1, width: x2 - x1, height: y2 - y1))
            }
        }
        var changed = true
        while changed && filtered.count > 1 {
            changed = false
            outer: for i in 0..<filtered.count {
                for j in (i + 1)..<filtered.count {
                    let a = filtered[i]
                    let b = filtered[j]
                    let near = !(a.maxX + mergeGapPx < b.x || b.maxX + mergeGapPx < a.x ||
                                 a.maxY + mergeGapPx < b.y || b.maxY + mergeGapPx < a.y)
                    if near {
                        let ux1 = min(a.x, b.x)
                        let uy1 = min(a.y, b.y)
                        let ux2 = max(a.maxX, b.maxX)
                        let uy2 = max(a.maxY, b.maxY)
                        filtered[i] = ImageRect(x: ux1, y: uy1, width: ux2 - ux1, height: uy2 - uy1)
                        filtered.remove(at: j)
                        changed = true
                        break outer
                    }
                }
            }
        }
        filtered.sort { ($0.width * $0.height) > ($1.width * $1.height) }
        if filtered.count > maxRegions {
            filtered = Array(filtered.prefix(maxRegions))
        }
        return filtered
    }

    /// Capture the target window (or an ROI within it), redact secret rects, resize to `maxEdge`, optionally draw grid, and save/encode.
    public func captureWindow(
        windowId: CGWindowID,
        windowFrame: GlobalRect,
        windowEpoch: Int,
        roiInWindow: WindowRect?,
        maxEdge: Int = 1568,
        format: String = "jpeg",
        quality: Double = 0.82,
        grid: Bool = false,
        secretRects: [GlobalRect] = [],
        lastMutationTime: CFAbsoluteTime = 0,
        dirtyCrops: Bool = false,
        somNodes: [(ref: String, rect: GlobalRect)] = []
    ) async throws -> CaptureResult {
        guard hasScreenRecordingPermission() else {
            throw CUError(
                .needsPermission,
                "Screen Recording permission is not granted for the host terminal/agent process. Open System Settings -> Privacy & Security -> Screen & System Audio Recording, enable your terminal host (e.g. Rex), and restart the session.",
                details: [
                    "ax_trusted": AXIsProcessTrusted(),
                    "screen_recording": false,
                    "remediation": "System Settings -> Privacy & Security -> Screen & System Audio Recording"
                ]
            )
        }
        guard tryAcquireCaptureSlot() else {
            throw CUError(
                .captureBusy,
                "A ScreenCaptureKit capture is already in progress; retry after it settles."
            )
        }
        defer { releaseCaptureSlot() }

        let fullCG: CGImage
        let effectiveWindowFrame: GlobalRect
        let captureSource: String
        var rawDirtyRects: [ImageRect] = []

        if windowFrame.width > 0, windowFrame.height > 0,
           let warm = warmBuffer.latestReusableImage(
               windowId: windowId,
               windowFrame: windowFrame,
               lastMutationTime: lastMutationTime,
               maxAgeSec: 0.150
           ) {
            fullCG = warm.image
            effectiveWindowFrame = warm.frame
            rawDirtyRects = warm.dirtyRects
            captureSource = "warm_stream"
        } else {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            guard let scWindow = content.windows.first(where: { $0.windowID == windowId }) else {
                throw CUError(.outOfScope, "ScreenCaptureKit could not find window_id \(windowId) on screen.")
            }

            let filter = SCContentFilter(desktopIndependentWindow: scWindow)
            let config = SCStreamConfiguration()
            let scale = max(1.0, Double(filter.pointPixelScale))
            config.width = max(1, Int((Double(scWindow.frame.width) * scale).rounded()))
            config.height = max(1, Int((Double(scWindow.frame.height) * scale).rounded()))
            config.showsCursor = false
            config.capturesAudio = false

            fullCG = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)

            effectiveWindowFrame = GlobalRect(
                x: Double(scWindow.frame.origin.x),
                y: Double(scWindow.frame.origin.y),
                width: Double(scWindow.frame.width),
                height: Double(scWindow.frame.height)
            )
            captureSource = "cold_sck"
            ensureWarmStream(for: scWindow, frame: effectiveWindowFrame)
        }

        let fullBounds = ImageRect(x: 0, y: 0, width: Double(fullCG.width), height: Double(fullCG.height))
        let mergedDirty = rawDirtyRects.isEmpty ? [] : CaptureEngine.mergeDirtyRects(rawDirtyRects, bounds: fullBounds)
        var effectiveROI = roiInWindow
        if dirtyCrops && effectiveROI == nil && !mergedDirty.isEmpty && effectiveWindowFrame.width > 0 && effectiveWindowFrame.height > 0 {
            let ux1 = mergedDirty.map(\.x).min() ?? 0
            let uy1 = mergedDirty.map(\.y).min() ?? 0
            let ux2 = mergedDirty.map(\.maxX).max() ?? 0
            let uy2 = mergedDirty.map(\.maxY).max() ?? 0
            let unionArea = (ux2 - ux1) * (uy2 - uy1)
            let fullArea = fullBounds.width * fullBounds.height
            if fullArea > 0 && unionArea > 0 && unionArea < (fullArea * 0.5) {
                let pxPerPtX = Double(fullCG.width) / effectiveWindowFrame.width
                let pxPerPtY = Double(fullCG.height) / effectiveWindowFrame.height
                effectiveROI = WindowRect(
                    x: ux1 / pxPerPtX,
                    y: uy1 / pxPerPtY,
                    width: (ux2 - ux1) / pxPerPtX,
                    height: (uy2 - uy1) / pxPerPtY
                )
            }
        }

        let fullWindowROI = WindowRect(x: 0, y: 0, width: effectiveWindowFrame.width, height: effectiveWindowFrame.height)
        let activeROI: WindowRect
        let croppedCG: CGImage

        if let roi = effectiveROI, effectiveWindowFrame.width > 0, effectiveWindowFrame.height > 0 {
            let clampedX1 = max(0.0, min(effectiveWindowFrame.width, roi.x))
            let clampedY1 = max(0.0, min(effectiveWindowFrame.height, roi.y))
            let clampedX2 = max(0.0, min(effectiveWindowFrame.width, roi.maxX))
            let clampedY2 = max(0.0, min(effectiveWindowFrame.height, roi.maxY))
            guard clampedX2 - clampedX1 >= 4, clampedY2 - clampedY1 >= 4 else {
                throw CUError(.outOfBounds, "Requested ROI does not overlap window \(windowId) bounds.")
            }

            let pxPerPtX = Double(fullCG.width) / effectiveWindowFrame.width
            let pxPerPtY = Double(fullCG.height) / effectiveWindowFrame.height
            let pxX1 = max(0, Int((clampedX1 * pxPerPtX).rounded(.down)))
            let pxY1 = max(0, Int((clampedY1 * pxPerPtY).rounded(.down)))
            let pxX2 = min(fullCG.width, Int((clampedX2 * pxPerPtX).rounded(.up)))
            let pxY2 = min(fullCG.height, Int((clampedY2 * pxPerPtY).rounded(.up)))
            let cropRect = CGRect(x: pxX1, y: pxY1, width: max(1, pxX2 - pxX1), height: max(1, pxY2 - pxY1))

            guard let cropped = fullCG.cropping(to: cropRect) else {
                throw CUError(.actionFailed, "Failed to crop captured window image to ROI \(cropRect).")
            }
            croppedCG = cropped
            // Derive exact activeROI from the actual cropped integer pixel rectangle to eliminate rounding drift
            activeROI = WindowRect(
                x: Double(pxX1) / pxPerPtX,
                y: Double(pxY1) / pxPerPtY,
                width: Double(cropped.width) / pxPerPtX,
                height: Double(cropped.height) / pxPerPtY
            )
        } else {
            croppedCG = fullCG
            activeROI = fullWindowROI
        }

        // Resize if long edge exceeds maxEdge (never upscale)
        let boundedMaxEdge = max(320, min(2400, maxEdge))
        let srcW = croppedCG.width
        let srcH = croppedCG.height
        let longEdge = max(srcW, srcH)
        let targetW: Int
        let targetH: Int
        if longEdge > boundedMaxEdge {
            let ratio = Double(boundedMaxEdge) / Double(longEdge)
            targetW = max(1, Int((Double(srcW) * ratio).rounded()))
            targetH = max(1, Int((Double(srcH) * ratio).rounded()))
        } else {
            targetW = srcW
            targetH = srcH
        }

        let resolvedTransformFrame = (windowFrame.width > 0 && windowFrame.height > 0)
            ? windowFrame
            : effectiveWindowFrame
        let imageId = "img_\(Int(Date().timeIntervalSince1970))_\(UUID().uuidString.prefix(6))"
        let transform = ImageTransform(
            imageId: imageId,
            windowId: windowId,
            windowEpoch: windowEpoch,
            windowFrame: resolvedTransformFrame,
            roiInWindow: activeROI,
            imageWidth: targetW,
            imageHeight: targetH
        )

        let somBoxes: [SOMBox] = somNodes.compactMap { entry in
            guard let imgRect = transform.toImageRect(entry.rect) else { return nil }
            return SOMBox(ref: entry.ref, rect: imgRect)
        }

        // Render resized image, optionally draw Set-of-Marks BEFORE blacking out secret fields in pixel space, and optionally draw grid
        let rendered = try renderImage(
            croppedCG,
            targetWidth: targetW,
            targetHeight: targetH,
            transform: transform,
            secretRects: secretRects,
            drawGrid: grid,
            somBoxes: somBoxes
        )

        // Encode to JPEG (default) or PNG
        let usePNG = format.lowercased() == "png"
        let (encodedData, mimeType, ext) = try encodeImage(rendered.image, asPNG: usePNG, quality: quality)

        StoragePaths.ensureDirectories()
        StoragePaths.pruneExpiredCaptures(maxAgeSeconds: 600)
        let filePath = (StoragePaths.capturesDir as NSString).appendingPathComponent("\(imageId).\(ext)")
        try SafeFileSink.writeFileSafe(
            data: encodedData,
            to: filePath,
            mode: 0o600,
            allowedRoots: [StoragePaths.capturesDir]
        )

        return CaptureResult(
            imageId: imageId,
            imagePath: filePath,
            mimeType: mimeType,
            base64Data: encodedData.base64EncodedString(),
            width: targetW,
            height: targetH,
            transform: transform,
            cgImage: rendered.image,
            redactedSecretCount: rendered.redactedCount,
            captureSource: captureSource,
            dirtyRegions: mergedDirty,
            somCount: rendered.somCount
        )
    }

    /// Render source CGImage to target pixel dimensions, optionally draw Set-of-Marks, redact secret rectangles LAST, and optionally draw grid.
    public func renderImage(
        _ source: CGImage,
        targetWidth: Int,
        targetHeight: Int,
        transform: ImageTransform,
        secretRects: [GlobalRect],
        drawGrid: Bool,
        somBoxes: [SOMBox] = []
    ) throws -> (image: CGImage, redactedCount: Int, somCount: Int) {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue
        guard let ctx = CGContext(
            data: nil,
            width: targetWidth,
            height: targetHeight,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else {
            throw CUError(.actionFailed, "Failed to allocate CGContext for image rendering.")
        }

        ctx.interpolationQuality = .high
        ctx.draw(source, in: CGRect(x: 0, y: 0, width: targetWidth, height: targetHeight))

        var somCount = 0
        if !somBoxes.isEmpty {
            somCount = drawSetOfMarks(in: ctx, imageWidth: targetWidth, imageHeight: targetHeight, boxes: somBoxes)
        }

        // CRITICAL INVARIANT: redact secret fields AFTER drawing SOM overlays so zero labels or secret fringe survive.
        var redactedCount = 0
        if !secretRects.isEmpty {
            let imageRects = secretRects.compactMap { transform.toImageRect($0) }
            redactedCount = redactSecretRects(in: ctx, imageHeight: targetHeight, rects: imageRects)
        }

        if drawGrid {
            drawCoordinateGrid(in: ctx, width: targetWidth, height: targetHeight)
        }

        guard let out = ctx.makeImage() else {
            throw CUError(.actionFailed, "Failed to finalize rendered CGImage.")
        }
        return (out, redactedCount, somCount)
    }

    /// Draw compact, non-overlapping zero-ML Set-of-Marks (`e1`, `e2`, ...) badges in top-left image space.
    @discardableResult
    public func drawSetOfMarks(
        in ctx: CGContext,
        imageWidth: Int,
        imageHeight: Int,
        boxes: [SOMBox],
        maxMarks: Int = 80
    ) -> Int {
        guard !boxes.isEmpty, imageWidth > 0, imageHeight > 0 else { return 0 }
        ctx.saveGState()
        let font = CTFontCreateWithName("Menlo-Bold" as CFString, 10.0, nil)
        let fgColor = CGColor(red: 1, green: 1, blue: 1, alpha: 1)
        let badgeBg = CGColor(red: 0.09, green: 0.34, blue: 0.86, alpha: 0.92)
        let strokeColor = CGColor(red: 0.12, green: 0.45, blue: 0.96, alpha: 0.82)
        let attrs: [NSAttributedString.Key: Any] = [
            kCTFontAttributeName as NSAttributedString.Key: font,
            kCTForegroundColorAttributeName as NSAttributedString.Key: fgColor
        ]

        var occupiedCells = Set<Int>()
        var drawn = 0
        for box in boxes {
            if drawn >= maxMarks { break }
            let r = box.rect
            guard r.width >= 8, r.height >= 8 else { continue }
            guard r.x < Double(imageWidth), r.y < Double(imageHeight), r.maxX > 0, r.maxY > 0 else { continue }

            let cellX = Int((max(0, r.x)) / 24.0)
            let cellY = Int((max(0, r.y)) / 16.0)
            let cellKey = cellY * 10000 + cellX
            if occupiedCells.contains(cellKey) { continue }
            occupiedCells.insert(cellKey)

            let bx = max(0.0, r.x)
            let by = max(0.0, r.y)
            let bw = min(Double(imageWidth) - bx, r.width)
            let bh = min(Double(imageHeight) - by, r.height)
            guard bw >= 8, bh >= 8 else { continue }

            let cgRectY = Double(imageHeight) - (by + bh)
            ctx.setStrokeColor(strokeColor)
            ctx.setLineWidth(1.5)
            ctx.stroke(CGRect(x: bx, y: cgRectY, width: bw, height: bh))

            let attrStr = NSAttributedString(string: box.ref, attributes: attrs)
            let line = CTLineCreateWithAttributedString(attrStr)
            let bounds = CTLineGetBoundsWithOptions(line, .useOpticalBounds)
            let pillW = ceil(bounds.width) + 6
            let pillH = ceil(bounds.height) + 4
            let pillX = min(max(0.0, bx), max(0.0, Double(imageWidth) - pillW))
            let pillTopY = min(max(0.0, by), max(0.0, Double(imageHeight) - pillH))
            let pillCGY = Double(imageHeight) - pillTopY - pillH

            ctx.setFillColor(badgeBg)
            ctx.fill(CGRect(x: pillX, y: pillCGY, width: pillW, height: pillH))
            ctx.textPosition = CGPoint(x: pillX + 3, y: pillCGY + 2)
            CTLineDraw(line, ctx)
            drawn += 1
        }
        ctx.restoreGState()
        return drawn
    }

    /// Black out secret rectangles (top-left `ImageRect` space) inside a standard bottom-left `CGContext`.
    /// Exposed publicly for deterministic unit testing without Screen Recording TCC.
    @discardableResult
    public func redactSecretRects(in ctx: CGContext, imageHeight: Int, rects: [ImageRect]) -> Int {
        guard !rects.isEmpty else { return 0 }
        ctx.saveGState()
        ctx.setShouldAntialias(false)
        ctx.setFillColor(CGColor(red: 0, green: 0, blue: 0, alpha: 1))
        var count = 0
        for r in rects {
            // Integer-snap outward (+2px pad) and disable antialiasing so zero secret fringe survives downscaling
            let pad = 2.0
            let x1 = floor(r.x - pad)
            let y1 = floor(r.y - pad)
            let x2 = ceil(r.x + r.width + pad)
            let y2 = ceil(r.y + r.height + pad)
            let cgY = Double(imageHeight) - y2
            let cgRect = CGRect(x: x1, y: cgY, width: max(1, x2 - x1), height: max(1, y2 - y1))
            ctx.fill(cgRect)
            count += 1
        }
        ctx.restoreGState()
        return count
    }

    /// Convenience helper for tests: redact secret rects directly on a `CGImage`.
    public func redactSecretRectsOnImage(_ source: CGImage, rects: [ImageRect]) throws -> CGImage {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: source.width,
            height: source.height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            throw CUError(.actionFailed, "Failed to allocate CGContext for redaction.")
        }
        ctx.draw(source, in: CGRect(x: 0, y: 0, width: source.width, height: source.height))
        redactSecretRects(in: ctx, imageHeight: source.height, rects: rects)
        guard let out = ctx.makeImage() else {
            throw CUError(.actionFailed, "Failed to extract redacted CGImage.")
        }
        return out
    }

    private func drawCoordinateGrid(in ctx: CGContext, width: Int, height: Int) {
        let step = max(width, height) > 1000 ? 200 : 100
        ctx.saveGState()

        ctx.setStrokeColor(CGColor(red: 1.0, green: 0.25, blue: 0.15, alpha: 0.35))
        ctx.setLineWidth(1.0)
        for x in stride(from: step, to: width, by: step) {
            ctx.move(to: CGPoint(x: Double(x) + 0.5, y: 0))
            ctx.addLine(to: CGPoint(x: Double(x) + 0.5, y: Double(height)))
        }
        for yTop in stride(from: step, to: height, by: step) {
            let cgY = Double(height) - (Double(yTop) + 0.5)
            ctx.move(to: CGPoint(x: 0, y: cgY))
            ctx.addLine(to: CGPoint(x: Double(width), y: cgY))
        }
        ctx.strokePath()

        let font = CTFontCreateWithName("Menlo-Bold" as CFString, 10.0, nil)
        let fgColor = CGColor(red: 1, green: 1, blue: 1, alpha: 1)
        let bgColor = CGColor(red: 0, green: 0, blue: 0, alpha: 0.72)

        func drawLabel(_ text: String, topLeftX: Double, topLeftY: Double) {
            let attrs: [NSAttributedString.Key: Any] = [
                kCTFontAttributeName as NSAttributedString.Key: font,
                kCTForegroundColorAttributeName as NSAttributedString.Key: fgColor
            ]
            let attrStr = NSAttributedString(string: text, attributes: attrs)
            let line = CTLineCreateWithAttributedString(attrStr)
            let bounds = CTLineGetBoundsWithOptions(line, .useOpticalBounds)
            let boxW = ceil(bounds.width) + 6
            let boxH = ceil(bounds.height) + 4
            let cgY = Double(height) - topLeftY - boxH

            ctx.setFillColor(bgColor)
            ctx.fill(CGRect(x: topLeftX, y: cgY, width: boxW, height: boxH))
            ctx.textPosition = CGPoint(x: topLeftX + 3, y: cgY + 3)
            CTLineDraw(line, ctx)
        }

        for x in stride(from: step, to: width, by: step) {
            drawLabel("\(x)", topLeftX: Double(x) + 2, topLeftY: 2)
        }
        for yTop in stride(from: step, to: height, by: step) {
            drawLabel("\(yTop)", topLeftX: 2, topLeftY: Double(yTop) + 2)
        }

        ctx.restoreGState()
    }

    public func encodeImage(_ image: CGImage, asPNG: Bool, quality: Double) throws -> (Data, String, String) {
        if asPNG {
            let data = NSMutableData()
            guard let dest = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else {
                throw CUError(.actionFailed, "Failed to create PNG image destination.")
            }
            CGImageDestinationAddImage(dest, image, nil)
            guard CGImageDestinationFinalize(dest) else {
                throw CUError(.actionFailed, "Failed to finalize PNG encoding.")
            }
            return (data as Data, "image/png", "png")
        }

        var q = max(0.35, min(0.95, quality))
        var smallestData: Data?
        for attempt in 0..<3 {
            let data = NSMutableData()
            guard let dest = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else {
                throw CUError(.actionFailed, "Failed to create JPEG image destination.")
            }
            let props = [kCGImageDestinationLossyCompressionQuality: q] as CFDictionary
            CGImageDestinationAddImage(dest, image, props)
            guard CGImageDestinationFinalize(dest) else {
                throw CUError(.actionFailed, "Failed to finalize JPEG encoding.")
            }
            let swiftData = data as Data
            if smallestData == nil || swiftData.count < (smallestData?.count ?? Int.max) {
                smallestData = swiftData
            }
            if swiftData.count <= 1_200_000 || attempt == 2 || q <= 0.45 {
                return (swiftData, "image/jpeg", "jpg")
            }
            q = max(0.35, q - 0.18)
        }

        if let fallback = smallestData {
            return (fallback, "image/jpeg", "jpg")
        }
        throw CUError(.actionFailed, "Failed to encode JPEG image within size limit.")
    }

    /// Run on-device Apple Vision text recognition on an image and return boxes in top-left image pixels.
    public func runOCR(cgImage: CGImage) throws -> [OCRBox] {
        var ocrBoxes: [OCRBox] = []
        var requestError: Error?

        let req = VNRecognizeTextRequest { request, error in
            if let error {
                requestError = error
                return
            }
            guard let observations = request.results as? [VNRecognizedTextObservation] else { return }
            let w = Double(cgImage.width)
            let h = Double(cgImage.height)
            for obs in observations {
                guard let candidate = obs.topCandidates(1).first else { continue }
                let bb = obs.boundingBox
                // Vision boundingBox is normalized [0,1] with bottom-left origin -> convert to top-left pixel ImageRect
                let rect = ImageRect(
                    x: Double(bb.origin.x) * w,
                    y: (1.0 - Double(bb.origin.y) - Double(bb.size.height)) * h,
                    width: Double(bb.size.width) * w,
                    height: Double(bb.size.height) * h
                )
                ocrBoxes.append(OCRBox(text: candidate.string, confidence: Double(candidate.confidence), rect: rect))
            }
        }
        req.recognitionLevel = .accurate
        req.usesLanguageCorrection = true

        let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
        try handler.perform([req])
        if let requestError {
            throw requestError
        }
        return ocrBoxes
    }
}
