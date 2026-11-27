import AppKit
@preconcurrency import AVFoundation
@preconcurrency import CoreImage
@preconcurrency import CoreMedia
@preconcurrency import CoreVideo
import Foundation
import os
@preconcurrency import ScreenCaptureKit
import VideoToolbox
#if canImport(VeloDomain)
import VeloDomain
#endif

public struct ShareableDisplayItem: Sendable, Equatable, Identifiable, Hashable {
    public var id: UInt32
    public var name: String
    public var width: Int
    public var height: Int
    public var frame: CGRect

    public init(id: UInt32, name: String, width: Int, height: Int, frame: CGRect) {
        self.id = id
        self.name = name
        self.width = width
        self.height = height
        self.frame = frame
    }
}

public struct ShareableWindowItem: Sendable, Equatable, Identifiable, Hashable {
    public var id: UInt32
    public var title: String
    public var appName: String
    public var bundleIdentifier: String
    public var frame: CGRect

    public init(id: UInt32, title: String, appName: String, bundleIdentifier: String, frame: CGRect) {
        self.id = id
        self.title = title
        self.appName = appName
        self.bundleIdentifier = bundleIdentifier
        self.frame = frame
    }
}

public struct ShareableAppItem: Sendable, Equatable, Identifiable, Hashable {
    public var id: String { bundleIdentifier }
    public var bundleIdentifier: String
    public var appName: String
    public var processID: Int32

    public init(bundleIdentifier: String, appName: String, processID: Int32) {
        self.bundleIdentifier = bundleIdentifier
        self.appName = appName
        self.processID = processID
    }
}

public struct ShareableCatalog: Sendable, Equatable {
    public var displays: [ShareableDisplayItem]
    public var windows: [ShareableWindowItem]
    public var applications: [ShareableAppItem]

    public init(
        displays: [ShareableDisplayItem] = [],
        windows: [ShareableWindowItem] = [],
        applications: [ShareableAppItem] = []
    ) {
        self.displays = displays
        self.windows = windows
        self.applications = applications
    }
}

/// Production ScreenCaptureKit + VideoToolbox H.264/AAC MP4 recording engine (Sections 8 & 9).
/// Supports:
/// - Full display, multi-monitor, single window, single application, and custom region capture
/// - Hardware-accelerated H.264 + 48 kHz AAC MP4 with fast-start progressive web playback (`shouldOptimizeForNetworkUse`)
/// - Seamless Pause & Resume with presentation-timestamp (PTS) offset adjustment across video, system audio, and mic audio
/// - Real-time GPU composition of Camera PiP, Privacy Region Blur, Click Ripples, Auto-Zoom, and Live Screen Annotations
/// - Graceful recovery when displays disconnect or system sleeps mid-recording
public final class NativeScreenRecorder: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    public let cameraService: CameraCaptureService
    public let audioService: AudioCaptureService
    public let compositor: FrameCompositor
    public let permissionManager: PermissionManager
    public let postProcessor: VideoPostProcessor

    private let videoSampleQueue = DispatchQueue(label: "com.velo.recorder.video", qos: .userInteractive)
    private let audioSampleQueue = DispatchQueue(label: "com.velo.recorder.audio", qos: .userInteractive)
    private let writerQueue = DispatchQueue(label: "com.velo.recorder.writer", qos: .userInitiated)

    private struct SessionContext: @unchecked Sendable {
        var isCapturing: Bool = false
        var isPaused: Bool = false
        var wasPausedSinceLastSample: Bool = false
        var pauseStartedPTS: CMTime = .invalid
        var totalPausedOffset: CMTime = .zero
        var lastVideoPTS: CMTime = .invalid
        var hasStartedWriterSession: Bool = false
        var outputWidth: Int = 1920
        var outputHeight: Int = 1080
        var frameRate: Int = 60
        var capturedScreenFrameInPoints: CGRect = .zero
        var config: RecordingConfiguration = RecordingConfiguration()
        var outputURL: URL?
        var droppedFrames: Int = 0
        var framesWritten: Int = 0
        var lastDiskCheckTime: CFAbsoluteTime = 0

        var stream: SCStream?
        var assetWriter: AVAssetWriter?
        var videoInput: AVAssetWriterInput?
        var systemAudioInput: AVAssetWriterInput?
        var microphoneAudioInput: AVAssetWriterInput?
        var pixelBufferAdaptor: AVAssetWriterInputPixelBufferAdaptor?

        var unexpectedInterruptionHandler: (@Sendable (VeloError) -> Void)?
    }

    private let contextLock = OSAllocatedUnfairLock(initialState: SessionContext())

    public init(
        cameraService: CameraCaptureService = CameraCaptureService(),
        audioService: AudioCaptureService = AudioCaptureService(),
        compositor: FrameCompositor = FrameCompositor(),
        permissionManager: PermissionManager = PermissionManager(),
        postProcessor: VideoPostProcessor = VideoPostProcessor()
    ) {
        self.cameraService = cameraService
        self.audioService = audioService
        self.compositor = compositor
        self.permissionManager = permissionManager
        self.postProcessor = postProcessor
        super.init()

        NSWorkspace.shared.notificationCenter.addObserver(
            self,
            selector: #selector(handleScreenSleep(_:)),
            name: NSWorkspace.screensDidSleepNotification,
            object: nil
        )
    }

    deinit {
        NSWorkspace.shared.notificationCenter.removeObserver(self)
    }

    public func refreshShareableCatalog() async throws -> ShareableCatalog {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        let ownBundleID = Bundle.main.bundleIdentifier ?? ProductIdentity.default.bundleIdentifier

        let displays: [ShareableDisplayItem] = content.displays.enumerated().map { index, disp in
            let friendlyName = NSScreen.screens.first(where: {
                ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == disp.displayID
            })?.localizedName ?? "Display \(index + 1)"

            return ShareableDisplayItem(
                id: disp.displayID,
                name: friendlyName,
                width: Int(disp.width),
                height: Int(disp.height),
                frame: disp.frame
            )
        }

        let windows: [ShareableWindowItem] = content.windows.compactMap { win in
            guard win.isOnScreen,
                  win.windowLayer == 0,
                  win.frame.width >= 80,
                  win.frame.height >= 80,
                  let app = win.owningApplication,
                  app.bundleIdentifier != ownBundleID else {
                return nil
            }
            let title = (win.title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            return ShareableWindowItem(
                id: win.windowID,
                title: title,
                appName: app.applicationName,
                bundleIdentifier: app.bundleIdentifier,
                frame: win.frame
            )
        }

        let apps: [ShareableAppItem] = content.applications.compactMap { app in
            guard !app.bundleIdentifier.isEmpty,
                  !app.applicationName.isEmpty,
                  app.bundleIdentifier != ownBundleID else {
                return nil
            }
            return ShareableAppItem(
                bundleIdentifier: app.bundleIdentifier,
                appName: app.applicationName,
                processID: app.processID
            )
        }.sorted { $0.appName.localizedCaseInsensitiveCompare($1.appName) == .orderedAscending }

        return ShareableCatalog(displays: displays, windows: windows, applications: apps)
    }

    public func startRecording(
        configuration: RecordingConfiguration,
        outputURL: URL,
        excludedControlWindowNumbers: [Int] = [],
        onUnexpectedInterruption: @escaping @Sendable (VeloError) -> Void
    ) async throws {
        let parentDir = outputURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parentDir, withIntermediateDirectories: true)
        try permissionManager.verifySufficientDiskSpace(at: parentDir)

        if FileManager.default.fileExists(atPath: outputURL.path) {
            try FileManager.default.removeItem(at: outputURL)
        }

        let shareable = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        guard !shareable.displays.isEmpty else {
            throw VeloError.noAvailableRecordingSource
        }

        let (filter, sourcePixelWidth, sourcePixelHeight, sourceRectInPoints, screenFramePoints) =
            try buildFilterAndDimensions(
                for: configuration,
                shareable: shareable,
                excludedControlWindowNumbers: excludedControlWindowNumbers
            )

        let (targetWidth, targetHeight) = configuration.quality.scaledDimensions(
            sourceWidth: sourcePixelWidth,
            sourceHeight: sourcePixelHeight
        )
        let fps = configuration.frameRate.rawValue

        // Configure AVAssetWriter (MP4 + H.264 High Profile + AAC stereo)
        let writer = try AVAssetWriter(outputURL: outputURL, fileType: .mp4)
        writer.shouldOptimizeForNetworkUse = true

        let compressionProps: [String: Any] = [
            AVVideoAverageBitRateKey: configuration.quality.targetBitrate(frameRate: fps),
            AVVideoExpectedSourceFrameRateKey: fps,
            AVVideoMaxKeyFrameIntervalKey: fps * 2,
            AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel
        ]
        let videoSettings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: targetWidth,
            AVVideoHeightKey: targetHeight,
            AVVideoCompressionPropertiesKey: compressionProps
        ]
        let videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
        videoInput.expectsMediaDataInRealTime = true
        guard writer.canAdd(videoInput) else {
            throw VeloError.encoderFailure(reason: "Hardware H.264 encoder rejected \(targetWidth)×\(targetHeight) configuration.")
        }
        writer.add(videoInput)

        let adaptorAttrs: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_32BGRA),
            kCVPixelBufferWidthKey as String: targetWidth,
            kCVPixelBufferHeightKey as String: targetHeight,
            kCVPixelBufferMetalCompatibilityKey as String: true
        ]
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: videoInput,
            sourcePixelBufferAttributes: adaptorAttrs
        )

        let aacSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: 48_000,
            AVNumberOfChannelsKey: 2,
            AVEncoderBitRateKey: 160_000
        ]

        var sysAudioInput: AVAssetWriterInput?
        if configuration.audio.captureSystemAudio {
            let input = AVAssetWriterInput(mediaType: .audio, outputSettings: aacSettings)
            input.expectsMediaDataInRealTime = true
            if writer.canAdd(input) {
                writer.add(input)
                sysAudioInput = input
            }
        }

        var micAudioInput: AVAssetWriterInput?
        if configuration.audio.captureMicrophone {
            let input = AVAssetWriterInput(mediaType: .audio, outputSettings: aacSettings)
            input.expectsMediaDataInRealTime = true
            if writer.canAdd(input) {
                writer.add(input)
                micAudioInput = input
            }
        }

        guard writer.startWriting() else {
            let reason = writer.error?.localizedDescription ?? "AVAssetWriter failed to start."
            throw VeloError.encoderFailure(reason: reason)
        }

        // Configure ScreenCaptureKit stream
        let streamConfig = SCStreamConfiguration()
        streamConfig.width = targetWidth
        streamConfig.height = targetHeight
        streamConfig.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(fps))
        streamConfig.pixelFormat = kCVPixelFormatType_32BGRA
        streamConfig.queueDepth = 6
        streamConfig.showsCursor = configuration.cursorEffects.showCursor
        streamConfig.capturesAudio = configuration.audio.captureSystemAudio
        streamConfig.sampleRate = 48_000
        streamConfig.channelCount = 2
        if let sourceRectInPoints {
            streamConfig.sourceRect = sourceRectInPoints
        }

        let stream = SCStream(filter: filter, configuration: streamConfig, delegate: self)
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: videoSampleQueue)
        if configuration.audio.captureSystemAudio {
            try stream.addStreamOutput(self, type: .audio, sampleHandlerQueue: audioSampleQueue)
        }

        // Start optional Camera & Microphone capture
        if configuration.camera.isEnabled {
            try await cameraService.startCapture(deviceUniqueID: configuration.camera.deviceUniqueID)
        }

        if configuration.audio.captureMicrophone {
            try await audioService.startMicrophoneCapture(
                deviceUniqueID: configuration.audio.microphoneDeviceUniqueID,
                initiallyMuted: configuration.audio.isMicrophoneMuted
            ) { [weak self] sampleBuffer in
                self?.handleMicrophoneSampleBuffer(sampleBuffer)
            }
        }

        contextLock.withLockUnchecked { ctx in
            ctx = SessionContext(
                isCapturing: true,
                isPaused: false,
                wasPausedSinceLastSample: false,
                pauseStartedPTS: .invalid,
                totalPausedOffset: .zero,
                lastVideoPTS: .invalid,
                hasStartedWriterSession: false,
                outputWidth: targetWidth,
                outputHeight: targetHeight,
                frameRate: fps,
                capturedScreenFrameInPoints: screenFramePoints,
                config: configuration,
                outputURL: outputURL,
                droppedFrames: 0,
                framesWritten: 0,
                lastDiskCheckTime: CFAbsoluteTimeGetCurrent(),
                stream: stream,
                assetWriter: writer,
                videoInput: videoInput,
                systemAudioInput: sysAudioInput,
                microphoneAudioInput: micAudioInput,
                pixelBufferAdaptor: adaptor,
                unexpectedInterruptionHandler: onUnexpectedInterruption
            )
        }

        do {
            try await stream.startCapture()
        } catch {
            await cleanupInputsAfterFailure()
            throw VeloError.sourceUnavailable(reason: error.localizedDescription)
        }
    }

    public func pauseRecording() {
        contextLock.withLock { ctx in
            guard ctx.isCapturing, !ctx.isPaused else { return }
            ctx.isPaused = true
            ctx.pauseStartedPTS = ctx.lastVideoPTS
        }
    }

    public func resumeRecording() {
        contextLock.withLock { ctx in
            guard ctx.isCapturing, ctx.isPaused else { return }
            ctx.isPaused = false
            ctx.wasPausedSinceLastSample = true
        }
    }

    public func updateLiveConfiguration(_ updated: RecordingConfiguration) {
        contextLock.withLock { ctx in
            ctx.config = updated
        }
        audioService.setMuted(updated.audio.isMicrophoneMuted)
    }

    public func stopAndFinalize() async throws -> FinalizedMediaInspection {
        let (stream, outputURL) = contextLock.withLockUnchecked { ctx -> (SCStream?, URL?) in
            ctx.isCapturing = false
            ctx.isPaused = false
            return (ctx.stream, ctx.outputURL)
        }

        if let stream {
            try? await stream.stopCapture()
        }
        cameraService.stopCapture()
        audioService.stopMicrophoneCapture()
        compositor.clearAnnotations()

        guard let finalURL = outputURL else {
            throw VeloError.recordingFinalizationFailed(reason: "Missing output file URL.")
        }

        try await finalizeWriter()
        return try await postProcessor.inspectVideo(at: finalURL)
    }

    public func cancelAndDiscard() async {
        let (stream, writer, outputURL) = contextLock.withLockUnchecked { ctx -> (SCStream?, AVAssetWriter?, URL?) in
            ctx.isCapturing = false
            ctx.isPaused = false
            let s = ctx.stream
            let w = ctx.assetWriter
            let u = ctx.outputURL
            ctx = SessionContext()
            return (s, w, u)
        }

        if let stream {
            try? await stream.stopCapture()
        }
        cameraService.stopCapture()
        audioService.stopMicrophoneCapture()
        compositor.clearAnnotations()
        writer?.cancelWriting()
        if let outputURL {
            try? FileManager.default.removeItem(at: outputURL)
        }
    }

    // MARK: - SCStreamOutput & SCStreamDelegate

    public nonisolated func stream(
        _ stream: SCStream,
        didOutputSampleBuffer sampleBuffer: CMSampleBuffer,
        of outputType: SCStreamOutputType
    ) {
        guard CMSampleBufferIsValid(sampleBuffer) else { return }

        switch outputType {
        case .screen:
            handleScreenSampleBuffer(sampleBuffer)
        case .audio:
            handleSystemAudioSampleBuffer(sampleBuffer)
        case .microphone:
            break
        @unknown default:
            break
        }
    }

    public nonisolated func stream(_ stream: SCStream, didStopWithError error: Error) {
        let handler = contextLock.withLock { ctx -> (@Sendable (VeloError) -> Void)? in
            guard ctx.isCapturing else { return nil }
            ctx.isCapturing = false
            return ctx.unexpectedInterruptionHandler
        }
        handler?(.displayDisconnected)
    }

    @objc private func handleScreenSleep(_ notification: Notification) {
        let handler = contextLock.withLock { ctx -> (@Sendable (VeloError) -> Void)? in
            guard ctx.isCapturing else { return nil }
            ctx.isCapturing = false
            return ctx.unexpectedInterruptionHandler
        }
        handler?(.sourceUnavailable(reason: "Mac display went to sleep. Recording is being saved locally."))
    }

    // MARK: - Sample Buffer Writing

    private func handleScreenSampleBuffer(_ sampleBuffer: CMSampleBuffer) {
        // Verify ScreenCaptureKit frame status attachment (ignore idle/blank status frames without pixel buffer)
        guard let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let statusRaw = attachments.first?[.status] as? Int,
              let status = SCFrameStatus(rawValue: statusRaw),
              status == .complete,
              let imageBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else {
            return
        }

        let rawPTS = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        guard rawPTS.isValid else { return }

        let cameraFrame = cameraService.latestCameraImage()

        writerQueue.async { [weak self] in
            guard let self else { return }
            var diskExhaustedHandler: (@Sendable (VeloError) -> Void)?
            var lowDiskError: VeloError?

            self.contextLock.withLockUnchecked { ctx in
                guard ctx.isCapturing, !ctx.isPaused,
                      let writer = ctx.assetWriter,
                      writer.status == .writing,
                      let videoInput = ctx.videoInput else {
                    return
                }

                // Periodic free-disk check every 5 seconds during long recordings
                let now = CFAbsoluteTimeGetCurrent()
                if now - ctx.lastDiskCheckTime > 5.0, let outURL = ctx.outputURL {
                    ctx.lastDiskCheckTime = now
                    let free = self.permissionManager.availableDiskSpaceBytes(at: outURL.deletingLastPathComponent())
                    if free < 128 * 1024 * 1024 {
                        ctx.isCapturing = false
                        diskExhaustedHandler = ctx.unexpectedInterruptionHandler
                        lowDiskError = .insufficientDiskSpace(availableBytes: free, requiredBytes: 128 * 1024 * 1024)
                        return
                    }
                }

                if ctx.wasPausedSinceLastSample {
                    if ctx.pauseStartedPTS.isValid {
                        let delta = CMTimeSubtract(rawPTS, ctx.pauseStartedPTS)
                        if CMTimeCompare(delta, .zero) > 0 {
                            ctx.totalPausedOffset = CMTimeAdd(ctx.totalPausedOffset, delta)
                        }
                    }
                    ctx.wasPausedSinceLastSample = false
                    ctx.pauseStartedPTS = .invalid
                }

                let adjustedPTS = CMTimeSubtract(rawPTS, ctx.totalPausedOffset)
                if ctx.lastVideoPTS.isValid && CMTimeCompare(adjustedPTS, ctx.lastVideoPTS) <= 0 {
                    return
                }
                ctx.lastVideoPTS = adjustedPTS

                if !ctx.hasStartedWriterSession {
                    writer.startSession(atSourceTime: adjustedPTS)
                    ctx.hasStartedWriterSession = true
                }

                guard videoInput.isReadyForMoreMediaData else {
                    ctx.droppedFrames += 1
                    return
                }

                let useCompositor = self.compositor.requiresComposition(
                    config: ctx.config,
                    cameraEnabledAndFramePresent: ctx.config.camera.isEnabled && cameraFrame != nil
                )

                if useCompositor,
                   let adaptor = ctx.pixelBufferAdaptor,
                   let composedBuffer = self.compositor.compositeFrame(
                       sourceBuffer: imageBuffer,
                       outputWidth: ctx.outputWidth,
                       outputHeight: ctx.outputHeight,
                       capturedScreenFrameInPoints: ctx.capturedScreenFrameInPoints,
                       config: ctx.config,
                       cameraImage: cameraFrame
                   ) {
                    if adaptor.append(composedBuffer, withPresentationTime: adjustedPTS) {
                        ctx.framesWritten += 1
                    }
                } else if let retimed = Self.retimeSampleBuffer(sampleBuffer, bySubtracting: ctx.totalPausedOffset) {
                    if videoInput.append(retimed) {
                        ctx.framesWritten += 1
                    }
                }
            }

            if let diskExhaustedHandler, let lowDiskError {
                diskExhaustedHandler(lowDiskError)
            }
        }
    }

    private func handleSystemAudioSampleBuffer(_ sampleBuffer: CMSampleBuffer) {
        writerQueue.async { [weak self] in
            guard let self else { return }
            self.contextLock.withLockUnchecked { ctx in
                guard ctx.isCapturing,
                      !ctx.isPaused,
                      ctx.hasStartedWriterSession,
                      let writer = ctx.assetWriter,
                      writer.status == .writing,
                      let audioInput = ctx.systemAudioInput,
                      audioInput.isReadyForMoreMediaData,
                      let retimed = Self.retimeSampleBuffer(sampleBuffer, bySubtracting: ctx.totalPausedOffset) else {
                    return
                }
                _ = audioInput.append(retimed)
            }
        }
    }

    private func handleMicrophoneSampleBuffer(_ sampleBuffer: CMSampleBuffer) {
        writerQueue.async { [weak self] in
            guard let self else { return }
            self.contextLock.withLockUnchecked { ctx in
                guard ctx.isCapturing,
                      !ctx.isPaused,
                      ctx.hasStartedWriterSession,
                      let writer = ctx.assetWriter,
                      writer.status == .writing,
                      let micInput = ctx.microphoneAudioInput,
                      micInput.isReadyForMoreMediaData,
                      let retimed = Self.retimeSampleBuffer(sampleBuffer, bySubtracting: ctx.totalPausedOffset) else {
                    return
                }
                _ = micInput.append(retimed)
            }
        }
    }

    private static func retimeSampleBuffer(_ sampleBuffer: CMSampleBuffer, bySubtracting offset: CMTime) -> CMSampleBuffer? {
        if !offset.isValid || CMTimeCompare(offset, .zero) == 0 {
            return sampleBuffer
        }
        var count: CMItemCount = 0
        guard CMSampleBufferGetSampleTimingInfoArray(sampleBuffer, entryCount: 0, arrayToFill: nil, entriesNeededOut: &count) == noErr,
              count > 0 else {
            return sampleBuffer
        }
        var timingArray = [CMSampleTimingInfo](
            repeating: CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: .invalid, decodeTimeStamp: .invalid),
            count: count
        )
        guard CMSampleBufferGetSampleTimingInfoArray(sampleBuffer, entryCount: count, arrayToFill: &timingArray, entriesNeededOut: &count) == noErr else {
            return sampleBuffer
        }
        for idx in 0..<count {
            if timingArray[idx].presentationTimeStamp.isValid {
                timingArray[idx].presentationTimeStamp = CMTimeSubtract(timingArray[idx].presentationTimeStamp, offset)
            }
            if timingArray[idx].decodeTimeStamp.isValid {
                timingArray[idx].decodeTimeStamp = CMTimeSubtract(timingArray[idx].decodeTimeStamp, offset)
            }
        }
        var copy: CMSampleBuffer?
        let status = CMSampleBufferCreateCopyWithNewTiming(
            allocator: kCFAllocatorDefault,
            sampleBuffer: sampleBuffer,
            sampleTimingEntryCount: count,
            sampleTimingArray: &timingArray,
            sampleBufferOut: &copy
        )
        return status == noErr ? copy : nil
    }

    private func finalizeWriter() async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            writerQueue.async { [weak self] in
                guard let self else {
                    continuation.resume()
                    return
                }
                let (writer, videoIn, sysIn, micIn, hadFrames) = self.contextLock.withLockUnchecked { ctx -> (AVAssetWriter?, AVAssetWriterInput?, AVAssetWriterInput?, AVAssetWriterInput?, Bool) in
                    let tuple = (ctx.assetWriter, ctx.videoInput, ctx.systemAudioInput, ctx.microphoneAudioInput, ctx.hasStartedWriterSession)
                    ctx = SessionContext()
                    return tuple
                }

                guard let writer else {
                    continuation.resume(throwing: VeloError.recordingFinalizationFailed(reason: "Writer unavailable."))
                    return
                }

                if !hadFrames {
                    writer.cancelWriting()
                    continuation.resume(throwing: VeloError.recordingFinalizationFailed(reason: "No video frames were captured before stopping."))
                    return
                }

                videoIn?.markAsFinished()
                sysIn?.markAsFinished()
                micIn?.markAsFinished()

                writer.finishWriting {
                    if writer.status == .completed {
                        continuation.resume()
                    } else {
                        let errDesc = writer.error?.localizedDescription ?? "Writer ended with status \(writer.status.rawValue)"
                        continuation.resume(throwing: VeloError.recordingFinalizationFailed(reason: errDesc))
                    }
                }
            }
        }
    }

    private func cleanupInputsAfterFailure() async {
        cameraService.stopCapture()
        audioService.stopMicrophoneCapture()
        let writer = contextLock.withLockUnchecked { ctx -> AVAssetWriter? in
            let w = ctx.assetWriter
            ctx = SessionContext()
            return w
        }
        writer?.cancelWriting()
    }

    private func buildFilterAndDimensions(
        for configuration: RecordingConfiguration,
        shareable: SCShareableContent,
        excludedControlWindowNumbers: [Int]
    ) throws -> (SCContentFilter, Int, Int, CGRect?, CGRect) {
        let excludedBundleIDs = Set(configuration.privacy.excludedApplicationBundleIDs)
        var excludedWindowIDs = Set(configuration.privacy.excludedWindowIDs)
        if configuration.privacy.excludeOwnFloatingControls {
            excludedWindowIDs.formUnion(excludedControlWindowNumbers.compactMap { UInt32(exactly: $0) })
        }
        let excludedApps = shareable.applications.filter { excludedBundleIDs.contains($0.bundleIdentifier) }
        let excludedWindows = shareable.windows.filter { window in
            excludedWindowIDs.contains(window.windowID)
                && !excludedBundleIDs.contains(window.owningApplication?.bundleIdentifier ?? "")
        }

        func display(withID id: UInt32) throws -> SCDisplay {
            if id == 0, let first = shareable.displays.first { return first }
            guard let selected = shareable.displays.first(where: { $0.displayID == id }) else {
                throw VeloError.sourceUnavailable(reason: "The selected display is no longer connected.")
            }
            return selected
        }

        func displayFilter(_ display: SCDisplay) -> SCContentFilter {
            SCContentFilter(display: display, excludingApplications: excludedApps, exceptingWindows: excludedWindows)
        }

        switch configuration.source {
        case .entireDisplay(let displayID, _, _, _):
            let display = try display(withID: displayID)
            let filter = displayFilter(display)
            let scale = max(1.0, Double(filter.pointPixelScale))
            let pxW = max(Int(Double(display.frame.width) * scale), Int(display.width))
            let pxH = max(Int(Double(display.frame.height) * scale), Int(display.height))
            return (filter, pxW, pxH, nil, display.frame)

        case .window(let windowID, _, let bundleID, _):
            guard let window = shareable.windows.first(where: {
                $0.windowID == windowID && $0.owningApplication?.bundleIdentifier == bundleID
            }), window.isOnScreen else {
                throw VeloError.sourceUnavailable(reason: "Selected window was closed or minimized.")
            }
            let filter = SCContentFilter(desktopIndependentWindow: window)
            let scale = max(1.0, Double(filter.pointPixelScale))
            let pxW = max(2, Int((window.frame.width * scale).rounded()))
            let pxH = max(2, Int((window.frame.height * scale).rounded()))
            return (filter, pxW, pxH, nil, window.frame)

        case .application(let bundleID, _, let displayID):
            let display = try display(withID: displayID)
            guard let targetApp = shareable.applications.first(where: { $0.bundleIdentifier == bundleID }) else {
                throw VeloError.sourceUnavailable(reason: "Selected application is no longer running.")
            }
            let filter = SCContentFilter(display: display, including: [targetApp], exceptingWindows: [])
            let scale = max(1.0, Double(filter.pointPixelScale))
            let pxW = max(Int(Double(display.frame.width) * scale), Int(display.width))
            let pxH = max(Int(Double(display.frame.height) * scale), Int(display.height))
            return (filter, pxW, pxH, nil, display.frame)

        case .customRegion(let displayID, _, let normRect, _, _):
            let display = try display(withID: displayID)
            let filter = displayFilter(display)
            let scale = max(1.0, Double(filter.pointPixelScale))
            let regionPoints = CGRect(
                x: normRect.x * display.frame.width,
                y: normRect.y * display.frame.height,
                width: max(64, normRect.width * display.frame.width),
                height: max(64, normRect.height * display.frame.height)
            )
            let pxW = max(64, Int((regionPoints.width * scale).rounded()))
            let pxH = max(64, Int((regionPoints.height * scale).rounded()))
            return (filter, pxW, pxH, regionPoints, display.frame)
        }
    }
}
