@preconcurrency import AVFoundation
import Foundation
import os
@preconcurrency import ScreenCaptureKit
#if canImport(VeloDomain)
import VeloDomain
#endif

/// Opt-in "Record the Past" rolling clip buffer (Section 10.5).
/// - Strictly disabled by default; requires explicit user consent and exposes an active indicator.
/// - Uses native `SCClipBufferingOutput` (`@available(macOS 27.0, *)`) for 15-second hardware buffering on macOS 27+.
/// - Falls back to a bounded 10-second segmented local MP4 ring buffer on macOS 26 (or when 30s / 60s is chosen),
///   strictly pruning older segments so local disk consumption stays bounded.
public final class RollingBufferController: NSObject, SCStreamDelegate, SCRecordingOutputDelegate, @unchecked Sendable {
    private var stream: SCStream?
    private var nativeClipOutputBox: AnyObject?
    private var activeSegmentOutput: SCRecordingOutput?
    private var rotationTimer: DispatchSourceTimer?
    private let queue = DispatchQueue(label: "com.velo.rollingbuffer", qos: .utility)

    private struct RingState {
        var duration: RollingBufferDuration = .disabled
        var isActive: Bool = false
        var segmentURLs: [URL] = []
        var activeSegmentURL: URL?
    }

    private let stateLock = OSAllocatedUnfairLock(initialState: RingState())
    private let ringDirectoryURL: URL

    public override init() {
        self.ringDirectoryURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("com.velo.rollingbuffer", isDirectory: true)
        super.init()
    }

    public var isBufferingActive: Bool {
        stateLock.withLock { $0.isActive }
    }

    public func startOptInBuffering(duration: RollingBufferDuration) async throws {
        await stopBuffering()
        guard duration != .disabled else { return }

        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard let display = content.displays.first else {
            throw VeloError.noAvailableRecordingSource
        }

        let filter = SCContentFilter(display: display, excludingWindows: [])
        let config = SCStreamConfiguration()
        config.width = min(Int(display.width), 1920)
        config.height = min(Int(display.height), 1080)
        config.minimumFrameInterval = CMTime(value: 1, timescale: 30)
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.capturesAudio = true

        let captureStream = SCStream(filter: filter, configuration: config, delegate: self)

        if #available(macOS 27.0, *), duration == .seconds15 {
            let clipOutput = SCClipBufferingOutput(delegate: nil)
            try captureStream.addClipBufferingOutput(clipOutput)
            self.nativeClipOutputBox = clipOutput
            self.stream = captureStream
            try await captureStream.startCapture()
            stateLock.withLock {
                $0.duration = duration
                $0.isActive = true
            }
            return
        }

        // Bounded segmented ring buffer for macOS 26 or 30s / 60s buffers
        try? FileManager.default.removeItem(at: ringDirectoryURL)
        try FileManager.default.createDirectory(at: ringDirectoryURL, withIntermediateDirectories: true)

        self.stream = captureStream
        try attachNextSegment(to: captureStream, maxSegments: max(2, (duration.rawValue / 10) + 1))
        try await captureStream.startCapture()

        stateLock.withLock {
            $0.duration = duration
            $0.isActive = true
        }

        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 10.0, repeating: 10.0)
        timer.setEventHandler { [weak self] in
            guard let self, let activeStream = self.stream else { return }
            let maxSegs = max(2, (duration.rawValue / 10) + 1)
            try? self.rotateSegment(on: activeStream, maxSegments: maxSegs)
        }
        timer.resume()
        self.rotationTimer = timer
    }

    public func stopBuffering() async {
        rotationTimer?.cancel()
        rotationTimer = nil

        if let stream {
            if #available(macOS 27.0, *), let clipOutput = nativeClipOutputBox as? SCClipBufferingOutput {
                try? stream.removeClipBufferingOutput(clipOutput)
            }
            if let segOut = activeSegmentOutput {
                try? stream.removeRecordingOutput(segOut)
            }
            try? await stream.stopCapture()
        }
        stream = nil
        nativeClipOutputBox = nil
        activeSegmentOutput = nil

        stateLock.withLock { state in
            state.isActive = false
            state.duration = .disabled
            state.segmentURLs.removeAll()
            state.activeSegmentURL = nil
        }
        try? FileManager.default.removeItem(at: ringDirectoryURL)
    }

    public func exportRecentClip(to destinationURL: URL) async throws {
        let (isActive, duration) = stateLock.withLock { ($0.isActive, $0.duration) }
        guard isActive, duration != .disabled else {
            throw VeloError.sourceUnavailable(reason: "Rolling buffer is not active.")
        }

        try FileManager.default.createDirectory(at: destinationURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        if FileManager.default.fileExists(atPath: destinationURL.path) {
            try FileManager.default.removeItem(at: destinationURL)
        }

        if #available(macOS 27.0, *), let clipOutput = nativeClipOutputBox as? SCClipBufferingOutput {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                clipOutput.exportClip(to: destinationURL, duration: TimeInterval(duration.rawValue)) { error in
                    if let error {
                        continuation.resume(throwing: VeloError.recordingFinalizationFailed(reason: error.localizedDescription))
                    } else {
                        continuation.resume()
                    }
                }
            }
            return
        }

        // Stitch completed ring segments via AVMutableComposition
        let segments = stateLock.withLock { $0.segmentURLs }
        guard !segments.isEmpty else {
            throw VeloError.recordingFinalizationFailed(reason: "Not enough buffered footage yet (wait a few seconds).")
        }

        let composition = AVMutableComposition()
        guard let compVideo = composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid) else {
            throw VeloError.recordingFinalizationFailed(reason: "Could not initialize clip composition track.")
        }
        let compAudio = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)

        var cursor = CMTime.zero
        for segURL in segments where FileManager.default.fileExists(atPath: segURL.path) {
            let asset = AVURLAsset(url: segURL)
            let segDuration = (try? await asset.load(.duration)) ?? .zero
            guard CMTimeGetSeconds(segDuration) > 0.05 else { continue }
            let range = CMTimeRange(start: .zero, duration: segDuration)
            if let vTrack = (try? await asset.loadTracks(withMediaType: .video))?.first {
                try? compVideo.insertTimeRange(range, of: vTrack, at: cursor)
            }
            if let aTrack = (try? await asset.loadTracks(withMediaType: .audio))?.first {
                try? compAudio?.insertTimeRange(range, of: aTrack, at: cursor)
            }
            cursor = CMTimeAdd(cursor, segDuration)
        }

        guard let export = AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetHighestQuality) else {
            throw VeloError.recordingFinalizationFailed(reason: "Could not export rolling buffer clip.")
        }
        export.shouldOptimizeForNetworkUse = true
        try await export.export(to: destinationURL, as: .mp4)
    }

    private func attachNextSegment(to stream: SCStream, maxSegments: Int) throws {
        let segURL = ringDirectoryURL.appendingPathComponent("seg-\(UUID().uuidString).mp4")
        let recConfig = SCRecordingOutputConfiguration()
        recConfig.outputURL = segURL
        recConfig.outputFileType = .mp4
        recConfig.videoCodecType = .h264
        let out = SCRecordingOutput(configuration: recConfig, delegate: self)
        try stream.addRecordingOutput(out)
        activeSegmentOutput = out
        stateLock.withLock { $0.activeSegmentURL = segURL }
    }

    private func rotateSegment(on stream: SCStream, maxSegments: Int) throws {
        let finishedURL = stateLock.withLock { $0.activeSegmentURL }
        if let currentOut = activeSegmentOutput {
            try? stream.removeRecordingOutput(currentOut)
        }
        try attachNextSegment(to: stream, maxSegments: maxSegments)

        if let finishedURL {
            let evicted: [URL] = stateLock.withLock { state in
                state.segmentURLs.append(finishedURL)
                var removed: [URL] = []
                while state.segmentURLs.count > maxSegments {
                    removed.append(state.segmentURLs.removeFirst())
                }
                return removed
            }
            for oldURL in evicted {
                try? FileManager.default.removeItem(at: oldURL)
            }
        }
    }
}
