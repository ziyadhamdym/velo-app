import AppKit
import CoreGraphics
@preconcurrency import CoreImage
import CoreImage.CIFilterBuiltins
@preconcurrency import CoreVideo
import Foundation
import Metal
import os
#if canImport(VeloDomain)
import VeloDomain
#endif

/// GPU-backed (Metal + CoreImage) real-time frame compositor using a bounded `CVPixelBufferPool`.
/// Renders optional privacy region blur, auto-zoom on intentional clicks, cursor highlight + click ripples,
/// live screen annotations, and circular/rounded-card camera PiP directly into recorded frames.
public final class FrameCompositor: @unchecked Sendable {
    private let ciContext: CIContext
    private var pixelBufferPool: CVPixelBufferPool?
    private var poolDimensions: (width: Int, height: Int) = (0, 0)

    private struct OverlayState: @unchecked Sendable {
        var strokes: [AnnotationStroke] = []
        var cachedAnnotationImage: CIImage?
        var annotationsDirty: Bool = false
        var lastClickTimestamp: CFAbsoluteTime = 0
        var lastClickNormalized: NormalizedPoint = NormalizedPoint(x: 0.5, y: 0.5)
        var wasMouseDown: Bool = false
        var smoothedZoomScale: Double = 1.0
        var smoothedZoomCenter: NormalizedPoint = NormalizedPoint(x: 0.5, y: 0.5)
    }

    private let stateLock = OSAllocatedUnfairLock(initialState: OverlayState())

    public init() {
        if let device = MTLCreateSystemDefaultDevice() {
            self.ciContext = CIContext(mtlDevice: device, options: [
                .cacheIntermediates: false,
                .priorityRequestLow: false
            ])
        } else {
            self.ciContext = CIContext(options: [.cacheIntermediates: false])
        }
    }

    public func updateAnnotations(_ strokes: [AnnotationStroke]) {
        stateLock.withLock { state in
            state.strokes = strokes
            state.annotationsDirty = true
        }
    }

    public func clearAnnotations() {
        stateLock.withLock { state in
            state.strokes.removeAll()
            state.cachedAnnotationImage = nil
            state.annotationsDirty = false
        }
    }

    public func requiresComposition(
        config: RecordingConfiguration,
        cameraEnabledAndFramePresent: Bool
    ) -> Bool {
        if cameraEnabledAndFramePresent { return true }
        if !config.privacy.blurredRegions.isEmpty { return true }
        if config.cursorEffects.highlightCursor || config.cursorEffects.showClickIndicators || config.cursorEffects.enableAutoZoomOnClicks {
            return true
        }
        let hasStrokes = stateLock.withLock { !$0.strokes.isEmpty }
        return hasStrokes
    }

    public func compositeFrame(
        sourceBuffer: CVPixelBuffer,
        outputWidth: Int,
        outputHeight: Int,
        capturedScreenFrameInPoints: CGRect,
        config: RecordingConfiguration,
        cameraImage: CIImage?
    ) -> CVPixelBuffer? {
        let canvasRect = CGRect(x: 0, y: 0, width: outputWidth, height: outputHeight)
        var composed = CIImage(cvPixelBuffer: sourceBuffer)

        // Scale source to target output canvas if dimensions differ
        let srcExtent = composed.extent
        if Int(srcExtent.width) != outputWidth || Int(srcExtent.height) != outputHeight,
           srcExtent.width > 0, srcExtent.height > 0 {
            let sx = CGFloat(outputWidth) / srcExtent.width
            let sy = CGFloat(outputHeight) / srcExtent.height
            composed = composed.transformed(by: CGAffineTransform(scaleX: sx, y: sy)).cropped(to: canvasRect)
        }

        // 1. Privacy Region Blur (verified across every frame when configured)
        for region in config.privacy.blurredRegions where region.width > 0.005 && region.height > 0.005 {
            // Convert top-left normalized coordinates into bottom-left CoreImage coordinates
            let rect = CGRect(
                x: region.x * Double(outputWidth),
                y: (1.0 - region.y - region.height) * Double(outputHeight),
                width: region.width * Double(outputWidth),
                height: region.height * Double(outputHeight)
            ).intersection(canvasRect)
            if !rect.isEmpty {
                let blurred = composed
                    .clampedToExtent()
                    .applyingGaussianBlur(sigma: 22.0)
                    .cropped(to: rect)
                composed = blurred.composited(over: composed)
            }
        }

        // 2. Pointer sampling (uses standard NSEvent properties — zero Accessibility permissions required)
        let now = CFAbsoluteTimeGetCurrent()
        let mouseLoc = NSEvent.mouseLocation
        let pressedButtons = NSEvent.pressedMouseButtons
        let isMouseDown = (pressedButtons & 0x1) != 0

        var normalizedPointer: NormalizedPoint?
        if capturedScreenFrameInPoints.width > 0, capturedScreenFrameInPoints.height > 0,
           capturedScreenFrameInPoints.contains(mouseLoc) {
            let nx = (mouseLoc.x - capturedScreenFrameInPoints.minX) / capturedScreenFrameInPoints.width
            // NSEvent.mouseLocation is already bottom-left origin in global screen coordinates;
            // normalize to top-left [0, 1] for consistency, then convert when rendering in CI
            let nyTop = 1.0 - ((mouseLoc.y - capturedScreenFrameInPoints.minY) / capturedScreenFrameInPoints.height)
            normalizedPointer = NormalizedPoint(x: nx, y: nyTop)
        }

        let (clickAge, clickNorm, zoomScale, zoomCenter) = stateLock.withLockUnchecked { state -> (Double, NormalizedPoint, Double, NormalizedPoint) in
            if isMouseDown && !state.wasMouseDown, let ptr = normalizedPointer {
                state.lastClickTimestamp = now
                state.lastClickNormalized = ptr
            }
            state.wasMouseDown = isMouseDown

            // Prune transient laser pointer strokes older than 1.8s
            let cutoff = Date().addingTimeInterval(-1.8)
            let beforeCount = state.strokes.count
            state.strokes.removeAll { $0.tool == .laserPointer && $0.createdAt < cutoff }
            if state.strokes.count != beforeCount {
                state.annotationsDirty = true
            }

            let age = now - state.lastClickTimestamp
            if config.cursorEffects.enableAutoZoomOnClicks {
                let targetScale = age < 2.2 ? 1.32 : 1.0
                let targetCenter = age < 2.2 ? state.lastClickNormalized : NormalizedPoint(x: 0.5, y: 0.5)
                state.smoothedZoomScale += (targetScale - state.smoothedZoomScale) * 0.12
                state.smoothedZoomCenter = NormalizedPoint(
                    x: state.smoothedZoomCenter.x + (targetCenter.x - state.smoothedZoomCenter.x) * 0.12,
                    y: state.smoothedZoomCenter.y + (targetCenter.y - state.smoothedZoomCenter.y) * 0.12
                )
            } else {
                state.smoothedZoomScale = 1.0
            }
            return (age, state.lastClickNormalized, state.smoothedZoomScale, state.smoothedZoomCenter)
        }

        // 3. Cursor Highlight & Click Ripple Overlay
        if config.cursorEffects.highlightCursor || (config.cursorEffects.showClickIndicators && clickAge < 0.45) {
            if let cursorOverlay = renderCursorEffectsImage(
                width: outputWidth,
                height: outputHeight,
                pointer: normalizedPointer,
                highlightCursor: config.cursorEffects.highlightCursor,
                showClickRipple: config.cursorEffects.showClickIndicators && clickAge < 0.45,
                clickPoint: clickNorm,
                clickProgress: min(1.0, max(0.0, clickAge / 0.45))
            ) {
                composed = cursorOverlay.composited(over: composed)
            }
        }

        // 4. Live Screen Annotations Layer
        if let annotationImg = annotationLayerImage(width: outputWidth, height: outputHeight) {
            composed = annotationImg.composited(over: composed)
        }

        // 5. Intentional Auto-Zoom (applied before Camera PiP so Camera PiP stays anchored cleanly in corner!)
        if zoomScale > 1.01 {
            let cropW = Double(outputWidth) / zoomScale
            let cropH = Double(outputHeight) / zoomScale
            let cx = zoomCenter.x * Double(outputWidth)
            let cy = (1.0 - zoomCenter.y) * Double(outputHeight)
            let minX = min(max(0.0, cx - cropW / 2.0), Double(outputWidth) - cropW)
            let minY = min(max(0.0, cy - cropH / 2.0), Double(outputHeight) - cropH)
            let zoomed = composed
                .cropped(to: CGRect(x: minX, y: minY, width: cropW, height: cropH))
                .transformed(by: CGAffineTransform(translationX: -minX, y: -minY))
                .transformed(by: CGAffineTransform(scaleX: zoomScale, y: zoomScale))
                .cropped(to: canvasRect)
            composed = zoomed
        }

        // 6. Camera PiP Overlay (Circle or Rounded Card)
        if config.camera.isEnabled, let rawCam = cameraImage {
            if let pipLayer = renderCameraPiP(
                cameraImage: rawCam,
                cameraConfig: config.camera,
                canvasWidth: outputWidth,
                canvasHeight: outputHeight
            ) {
                composed = pipLayer.composited(over: composed)
            }
        }

        guard let outBuffer = dequeueOutputBuffer(width: outputWidth, height: outputHeight) else {
            return nil
        }
        ciContext.render(composed, to: outBuffer, bounds: canvasRect, colorSpace: CGColorSpaceCreateDeviceRGB())
        return outBuffer
    }

    private func renderCameraPiP(
        cameraImage: CIImage,
        cameraConfig: CameraConfiguration,
        canvasWidth: Int,
        canvasHeight: Int
    ) -> CIImage? {
        let srcExtent = cameraImage.extent
        guard srcExtent.width > 0, srcExtent.height > 0 else { return nil }

        let pipWidth = max(120.0, Double(canvasWidth) * cameraConfig.relativeWidth)
        let pipHeight = cameraConfig.shape == .circle ? pipWidth : (pipWidth * 0.75)
        let margin = max(20.0, Double(min(canvasWidth, canvasHeight)) * 0.025)

        let targetOrigin: CGPoint
        switch cameraConfig.position {
        case .bottomLeft:
            targetOrigin = CGPoint(x: margin, y: margin)
        case .bottomRight:
            targetOrigin = CGPoint(x: Double(canvasWidth) - pipWidth - margin, y: margin)
        case .topLeft:
            targetOrigin = CGPoint(x: margin, y: Double(canvasHeight) - pipHeight - margin)
        case .topRight:
            targetOrigin = CGPoint(x: Double(canvasWidth) - pipWidth - margin, y: Double(canvasHeight) - pipHeight - margin)
        }

        var cam = cameraImage.transformed(by: CGAffineTransform(translationX: -srcExtent.minX, y: -srcExtent.minY))
        if cameraConfig.isMirrored {
            cam = cam
                .transformed(by: CGAffineTransform(scaleX: -1, y: 1))
                .transformed(by: CGAffineTransform(translationX: srcExtent.width, y: 0))
        }

        // Aspect-fill crop into pipWidth × pipHeight
        let scale = max(pipWidth / srcExtent.width, pipHeight / srcExtent.height)
        cam = cam.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        let scaledW = srcExtent.width * scale
        let scaledH = srcExtent.height * scale
        let cropX = (scaledW - pipWidth) / 2.0
        let cropY = (scaledH - pipHeight) / 2.0
        cam = cam
            .cropped(to: CGRect(x: cropX, y: cropY, width: pipWidth, height: pipHeight))
            .transformed(by: CGAffineTransform(translationX: targetOrigin.x - cropX, y: targetOrigin.y - cropY))

        let pipRect = CGRect(origin: targetOrigin, size: CGSize(width: pipWidth, height: pipHeight))

        if cameraConfig.shape == .circle {
            let radius = pipWidth / 2.0
            let radial = CIFilter.radialGradient()
            radial.center = CGPoint(x: pipRect.midX, y: pipRect.midY)
            radial.radius0 = Float(radius - 1.5)
            radial.radius1 = Float(radius)
            radial.color0 = CIColor(red: 1, green: 1, blue: 1, alpha: 1)
            radial.color1 = CIColor(red: 1, green: 1, blue: 1, alpha: 0)
            if let mask = radial.outputImage?.cropped(to: pipRect) {
                let blend = CIFilter.blendWithMask()
                blend.inputImage = cam
                blend.backgroundImage = CIImage.empty()
                blend.maskImage = mask
                return blend.outputImage
            }
        } else {
            let roundedGen = CIFilter.roundedRectangleGenerator()
            roundedGen.extent = pipRect
            roundedGen.radius = Float(min(pipWidth, pipHeight) * 0.14)
            roundedGen.color = CIColor(red: 1, green: 1, blue: 1, alpha: 1)
            if let mask = roundedGen.outputImage?.cropped(to: pipRect) {
                let blend = CIFilter.blendWithMask()
                blend.inputImage = cam
                blend.backgroundImage = CIImage.empty()
                blend.maskImage = mask
                return blend.outputImage
            }
        }
        return cam
    }

    private func renderCursorEffectsImage(
        width: Int,
        height: Int,
        pointer: NormalizedPoint?,
        highlightCursor: Bool,
        showClickRipple: Bool,
        clickPoint: NormalizedPoint,
        clickProgress: Double
    ) -> CIImage? {
        guard let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return nil
        }

        if highlightCursor, let ptr = pointer {
            let cx = ptr.x * Double(width)
            let cy = (1.0 - ptr.y) * Double(height)
            let radius = 26.0
            ctx.setFillColor(CGColor(red: 1.0, green: 0.84, blue: 0.12, alpha: 0.30))
            ctx.fillEllipse(in: CGRect(x: cx - radius, y: cy - radius, width: radius * 2, height: radius * 2))
        }

        if showClickRipple {
            let cx = clickPoint.x * Double(width)
            let cy = (1.0 - clickPoint.y) * Double(height)
            let radius = 12.0 + clickProgress * 34.0
            let alpha = max(0.0, 0.85 * (1.0 - clickProgress))
            ctx.setStrokeColor(CGColor(red: 0.22, green: 0.58, blue: 1.0, alpha: alpha))
            ctx.setLineWidth(3.0)
            ctx.strokeEllipse(in: CGRect(x: cx - radius, y: cy - radius, width: radius * 2, height: radius * 2))
        }

        guard let cgImg = ctx.makeImage() else { return nil }
        return CIImage(cgImage: cgImg)
    }

    private func annotationLayerImage(width: Int, height: Int) -> CIImage? {
        let (strokes, cached, dirty) = stateLock.withLockUnchecked {
            ($0.strokes, $0.cachedAnnotationImage, $0.annotationsDirty)
        }
        guard !strokes.isEmpty else { return nil }
        if !dirty, let cached, Int(cached.extent.width) == width, Int(cached.extent.height) == height {
            return cached
        }

        guard let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return nil
        }

        ctx.setLineCap(.round)
        ctx.setLineJoin(.round)

        for stroke in strokes where !stroke.points.isEmpty {
            let baseColor = Self.cgColor(fromHex: stroke.colorHex, alpha: stroke.tool == .highlight ? 0.36 : 0.95)
            ctx.setStrokeColor(baseColor)
            ctx.setLineWidth(stroke.tool == .highlight ? stroke.lineWidth * 3.5 : stroke.lineWidth)

            let mapped = stroke.points.map { pt in
                CGPoint(x: pt.x * Double(width), y: (1.0 - pt.y) * Double(height))
            }

            switch stroke.tool {
            case .pen, .highlight, .laserPointer:
                ctx.beginPath()
                ctx.move(to: mapped[0])
                for pt in mapped.dropFirst() { ctx.addLine(to: pt) }
                ctx.strokePath()
            case .rectangle:
                if let first = mapped.first, let last = mapped.last {
                    let rect = CGRect(
                        x: min(first.x, last.x),
                        y: min(first.y, last.y),
                        width: abs(last.x - first.x),
                        height: abs(last.y - first.y)
                    )
                    ctx.stroke(rect)
                }
            case .circle:
                if let first = mapped.first, let last = mapped.last {
                    let rect = CGRect(
                        x: min(first.x, last.x),
                        y: min(first.y, last.y),
                        width: abs(last.x - first.x),
                        height: abs(last.y - first.y)
                    )
                    ctx.strokeEllipse(in: rect)
                }
            case .arrow:
                if let start = mapped.first, let end = mapped.last {
                    ctx.beginPath()
                    ctx.move(to: start)
                    ctx.addLine(to: end)
                    let angle = atan2(end.y - start.y, end.x - start.x)
                    let headLen: CGFloat = 18.0
                    let p1 = CGPoint(x: end.x - headLen * cos(angle - .pi / 6), y: end.y - headLen * sin(angle - .pi / 6))
                    let p2 = CGPoint(x: end.x - headLen * cos(angle + .pi / 6), y: end.y - headLen * sin(angle + .pi / 6))
                    ctx.move(to: end)
                    ctx.addLine(to: p1)
                    ctx.move(to: end)
                    ctx.addLine(to: p2)
                    ctx.strokePath()
                }
            }
        }

        guard let cgImg = ctx.makeImage() else { return nil }
        let ciImg = CIImage(cgImage: cgImg)
        stateLock.withLockUnchecked { state in
            state.cachedAnnotationImage = ciImg
            state.annotationsDirty = false
        }
        return ciImg
    }

    private func dequeueOutputBuffer(width: Int, height: Int) -> CVPixelBuffer? {
        if pixelBufferPool == nil || poolDimensions != (width, height) {
            let poolAttrs: [CFString: Any] = [
                kCVPixelBufferPoolMinimumBufferCountKey: 4
            ]
            let bufferAttrs: [CFString: Any] = [
                kCVPixelBufferPixelFormatTypeKey: Int(kCVPixelFormatType_32BGRA),
                kCVPixelBufferWidthKey: width,
                kCVPixelBufferHeightKey: height,
                kCVPixelBufferIOSurfacePropertiesKey: [:],
                kCVPixelBufferMetalCompatibilityKey: true
            ]
            var newPool: CVPixelBufferPool?
            CVPixelBufferPoolCreate(kCFAllocatorDefault, poolAttrs as CFDictionary, bufferAttrs as CFDictionary, &newPool)
            pixelBufferPool = newPool
            poolDimensions = (width, height)
        }
        if let pool = pixelBufferPool {
            var outBuffer: CVPixelBuffer?
            let rc = CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &outBuffer)
            if rc == kCVReturnSuccess, let outBuffer {
                return outBuffer
            }
        }
        // Fallback non-IOSurface allocation for headless / CI environments where IOSurface XPC is unavailable
        var fallbackBuffer: CVPixelBuffer?
        let fallbackAttrs: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: Int(kCVPixelFormatType_32BGRA),
            kCVPixelBufferWidthKey: width,
            kCVPixelBufferHeightKey: height
        ]
        let rc = CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA, fallbackAttrs as CFDictionary, &fallbackBuffer)
        return rc == kCVReturnSuccess ? fallbackBuffer : nil
    }

    private static func cgColor(fromHex hex: String, alpha: CGFloat) -> CGColor {
        let cleaned = hex.trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
        var rgb: UInt64 = 0xFF3B30
        Scanner(string: cleaned).scanHexInt64(&rgb)
        let r = CGFloat((rgb >> 16) & 0xFF) / 255.0
        let g = CGFloat((rgb >> 8) & 0xFF) / 255.0
        let b = CGFloat(rgb & 0xFF) / 255.0
        return CGColor(red: r, green: g, blue: b, alpha: alpha)
    }
}
