import Foundation
import Security

/// Spatial coordinate normalization relative to the actual rendered video content rectangle
/// inside an aspect-fit player container (handling letterboxing, pillarboxing, fullscreen, and resizing).
public enum SpatialCoordinateCalculator {
    public struct ContentRect: Sendable, Equatable {
        public let originX: Double
        public let originY: Double
        public let width: Double
        public let height: Double

        public init(originX: Double, originY: Double, width: Double, height: Double) {
            self.originX = originX
            self.originY = originY
            self.width = width
            self.height = height
        }
    }

    /// Computes the aspect-fit video content rectangle inside `containerWidth × containerHeight`.
    public static func containedVideoRect(
        containerWidth: Double,
        containerHeight: Double,
        videoWidth: Double,
        videoHeight: Double
    ) -> ContentRect? {
        guard containerWidth > 0, containerHeight > 0, videoWidth > 0, videoHeight > 0 else {
            return nil
        }
        let containerAspect = containerWidth / containerHeight
        let videoAspect = videoWidth / videoHeight

        if containerAspect > videoAspect {
            // Pillarbox (horizontal bars on left/right)
            let renderedHeight = containerHeight
            let renderedWidth = renderedHeight * videoAspect
            let offsetX = (containerWidth - renderedWidth) / 2.0
            return ContentRect(originX: offsetX, originY: 0.0, width: renderedWidth, height: renderedHeight)
        } else {
            // Letterbox (vertical bars on top/bottom) or exact match
            let renderedWidth = containerWidth
            let renderedHeight = renderedWidth / videoAspect
            let offsetY = (containerHeight - renderedHeight) / 2.0
            return ContentRect(originX: 0.0, originY: offsetY, width: renderedWidth, height: renderedHeight)
        }
    }

    /// Converts a point in container space into normalized `[0, 1]` video coordinates.
    /// Returns `nil` if the click falls outside the visible video content (e.g. inside letterbox bars).
    public static func normalizePoint(
        containerX: Double,
        containerY: Double,
        containerWidth: Double,
        containerHeight: Double,
        videoWidth: Double,
        videoHeight: Double
    ) -> NormalizedPoint? {
        guard let rect = containedVideoRect(
            containerWidth: containerWidth,
            containerHeight: containerHeight,
            videoWidth: videoWidth,
            videoHeight: videoHeight
        ) else {
            return nil
        }

        let eps = 1e-6
        guard containerX >= rect.originX - eps,
              containerX <= rect.originX + rect.width + eps,
              containerY >= rect.originY - eps,
              containerY <= rect.originY + rect.height + eps else {
            return nil
        }

        let normX = (containerX - rect.originX) / rect.width
        let normY = (containerY - rect.originY) / rect.height
        return NormalizedPoint(x: normX, y: normY)
    }

    /// Projects normalized `[0, 1]` video coordinates back into container pixel coordinates.
    public static func projectToContainer(
        anchor: SpatialAnnotationAnchor,
        containerWidth: Double,
        containerHeight: Double,
        videoWidth: Double,
        videoHeight: Double
    ) -> ContentRect? {
        guard let rect = containedVideoRect(
            containerWidth: containerWidth,
            containerHeight: containerHeight,
            videoWidth: videoWidth,
            videoHeight: videoHeight
        ) else {
            return nil
        }
        let px = rect.originX + anchor.x * rect.width
        let py = rect.originY + anchor.y * rect.height
        let pw = (anchor.width ?? 0) * rect.width
        let ph = (anchor.height ?? 0) * rect.height
        return ContentRect(originX: px, originY: py, width: pw, height: ph)
    }
}

public enum TimestampFormatter {
    public static func formatMilliseconds(_ ms: Int64) -> String {
        let clamped = max(0, ms)
        let totalSeconds = clamped / 1000
        let hours = totalSeconds / 3600
        let minutes = (totalSeconds % 3600) / 60
        let seconds = totalSeconds % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, seconds)
        }
        return String(format: "%02d:%02d", minutes, seconds)
    }

    public static func formatDurationSeconds(_ duration: Double) -> String {
        formatMilliseconds(Int64((duration * 1000.0).rounded()))
    }

    /// Parses `"MM:SS"` or `"HH:MM:SS"` into milliseconds.
    public static func parseToMilliseconds(_ input: String) -> Int64? {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = trimmed.split(separator: ":")
        guard parts.count == 2 || parts.count == 3 else { return nil }
        let numbers = parts.compactMap { Int64($0) }
        guard numbers.count == parts.count else { return nil }

        if numbers.count == 2 {
            let minutes = numbers[0]
            let seconds = numbers[1]
            guard minutes >= 0, (0..<60).contains(seconds) else { return nil }
            return (minutes * 60 + seconds) * 1000
        } else {
            let hours = numbers[0]
            let minutes = numbers[1]
            let seconds = numbers[2]
            guard hours >= 0, (0..<60).contains(minutes), (0..<60).contains(seconds) else { return nil }
            return (hours * 3600 + minutes * 60 + seconds) * 1000
        }
    }
}

public enum PublicIDGenerator {
    private static let alphabet = Array("0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz")

    /// Generates a cryptographically secure, non-sequential Base62 identifier (default 12 chars ≈ 71.4 bits of entropy).
    public static func generate(length: Int = 12) -> String {
        let safeLength = max(8, min(32, length))
        var bytes = [UInt8](repeating: 0, count: safeLength * 2)
        let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        if status != errSecSuccess {
            var rng = SystemRandomNumberGenerator()
            for idx in bytes.indices {
                bytes[idx] = UInt8.random(in: 0...255, using: &rng)
            }
        }
        var result: [Character] = []
        result.reserveCapacity(safeLength)
        // Rejection sampling below 248 (62 * 4) eliminates modulo bias
        for byte in bytes where byte < 248 {
            result.append(alphabet[Int(byte) % 62])
            if result.count == safeLength {
                return String(result)
            }
        }
        var rng = SystemRandomNumberGenerator()
        while result.count < safeLength {
            result.append(alphabet[Int.random(in: 0..<62, using: &rng)])
        }
        return String(result)
    }
}

public struct RetryPolicy: Sendable, Equatable {
    public static let googleDriveChunkAlignmentBytes: Int64 = 256 * 1024 // 262,144 bytes

    public var maxAttempts: Int
    public var baseDelaySeconds: Double
    public var maxDelaySeconds: Double

    public init(maxAttempts: Int = 5, baseDelaySeconds: Double = 1.0, maxDelaySeconds: Double = 32.0) {
        self.maxAttempts = max(1, maxAttempts)
        self.baseDelaySeconds = max(0.1, baseDelaySeconds)
        self.maxDelaySeconds = max(self.baseDelaySeconds, maxDelaySeconds)
    }

    /// Truncated exponential backoff with full jitter to prevent retry storms (Section 23).
    public func delaySeconds(forAttempt attempt: Int, jitterFraction: Double? = nil) -> Double {
        let exp = pow(2.0, Double(max(0, attempt - 1)))
        let ceiling = min(maxDelaySeconds, baseDelaySeconds * exp)
        let jitter = jitterFraction.map { min(max($0, 0.0), 1.0) } ?? Double.random(in: 0.25...1.0)
        return ceiling * jitter
    }

    /// Computes a Google Drive resumable upload chunk length guaranteed to be an exact multiple of 256 KiB
    /// for all non-final chunks (per Google Drive API v3 specification).
    public static func alignedChunkLength(
        preferredChunkSize: Int64 = 8 * 1024 * 1024,
        remainingBytes: Int64
    ) -> Int64 {
        guard remainingBytes > 0 else { return 0 }
        let alignedPreferred = max(
            googleDriveChunkAlignmentBytes,
            (preferredChunkSize / googleDriveChunkAlignmentBytes) * googleDriveChunkAlignmentBytes
        )
        if remainingBytes <= alignedPreferred {
            // Final chunk may be any size up to remainingBytes
            return remainingBytes
        }
        return alignedPreferred
    }
}
