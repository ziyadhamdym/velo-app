import AVFoundation
import CoreGraphics
import Foundation
#if canImport(VeloDomain)
import VeloDomain
#endif

public struct FinalizedMediaInspection: Sendable, Equatable {
    public var durationSeconds: Double
    public var width: Int
    public var height: Int
    public var frameRate: Int
    public var fileSizeBytes: Int64
}

/// Native AVFoundation media inspection, bounded thumbnail generation, fast-start web optimization, and lossless trimming.
public final class VideoPostProcessor: Sendable {
    public init() {}

    public func inspectVideo(at fileURL: URL) async throws -> FinalizedMediaInspection {
        let asset = AVURLAsset(url: fileURL)
        let duration = try await asset.load(.duration)
        let videoTracks = try await asset.loadTracks(withMediaType: .video)

        var width = 1920
        var height = 1080
        var fps = 30

        if let track = videoTracks.first {
            let naturalSize = try await track.load(.naturalSize)
            let transform = try await track.load(.preferredTransform)
            let transformed = naturalSize.applying(transform)
            width = max(2, Int(abs(transformed.width).rounded()))
            height = max(2, Int(abs(transformed.height).rounded()))
            let nominalFPS = try await track.load(.nominalFrameRate)
            if nominalFPS > 0 {
                fps = Int(nominalFPS.rounded())
            }
        }

        let attrs = try? FileManager.default.attributesOfItem(atPath: fileURL.path)
        let sizeBytes = (attrs?[.size] as? NSNumber)?.int64Value ?? 0

        return FinalizedMediaInspection(
            durationSeconds: max(0.0, CMTimeGetSeconds(duration)),
            width: width,
            height: height,
            frameRate: fps,
            fileSizeBytes: sizeBytes
        )
    }

    /// Generates a bounded thumbnail (`640×360` max) without loading full-resolution frames repeatedly.
    public func generateThumbnail(for videoURL: URL, destinationURL: URL) async throws {
        let asset = AVURLAsset(url: videoURL)
        let duration = try await asset.load(.duration)
        let previewSeconds = min(max(0.2, CMTimeGetSeconds(duration) * 0.15), 2.0)
        let targetTime = CMTime(seconds: previewSeconds.isFinite ? previewSeconds : 0.0, preferredTimescale: 600)

        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 640, height: 360)

        let (cgImage, _) = try await generator.image(at: targetTime)
        let bitmapRep = NSBitmapImageRep(cgImage: cgImage)
        guard let jpegData = bitmapRep.representation(using: .jpeg, properties: [.compressionFactor: 0.82]) else {
            throw VeloError.recordingFinalizationFailed(reason: "Could not encode JPEG thumbnail.")
        }
        try FileManager.default.createDirectory(at: destinationURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try jpegData.write(to: destinationURL, options: .atomic)
    }

    /// Trims a local MP4 recording to `[startSeconds, endSeconds]` using native `AVAssetExportSession`
    /// with `shouldOptimizeForNetworkUse = true` (fast-start `moov` atom at file front for progressive playback).
    public func trimVideo(
        sourceURL: URL,
        startSeconds: Double,
        endSeconds: Double,
        destinationURL: URL
    ) async throws -> FinalizedMediaInspection {
        guard endSeconds > startSeconds + 0.1 else {
            throw VeloError.trimFailed(reason: "Trim end time must be at least 0.1s after start time.")
        }
        let asset = AVURLAsset(url: sourceURL)
        let preset = AVAssetExportPresetPassthrough
        guard let exportSession = AVAssetExportSession(asset: asset, presetName: preset) else {
            throw VeloError.trimFailed(reason: "Could not create native AVAssetExportSession.")
        }

        if FileManager.default.fileExists(atPath: destinationURL.path) {
            try FileManager.default.removeItem(at: destinationURL)
        }
        try FileManager.default.createDirectory(at: destinationURL.deletingLastPathComponent(), withIntermediateDirectories: true)

        let start = CMTime(seconds: max(0, startSeconds), preferredTimescale: 600)
        let end = CMTime(seconds: endSeconds, preferredTimescale: 600)
        exportSession.timeRange = CMTimeRange(start: start, end: end)
        exportSession.shouldOptimizeForNetworkUse = true

        try await exportSession.export(to: destinationURL, as: .mp4)
        return try await inspectVideo(at: destinationURL)
    }
}

import AppKit
