import Foundation

/// Normalized rectangle in `[0.0, 1.0]` coordinates.
public struct NormalizedRect: Sendable, Codable, Equatable, Hashable {
    public var x: Double
    public var y: Double
    public var width: Double
    public var height: Double

    public init(x: Double, y: Double, width: Double, height: Double) {
        self.x = min(max(x, 0.0), 1.0)
        self.y = min(max(y, 0.0), 1.0)
        self.width = min(max(width, 0.0), 1.0 - self.x)
        self.height = min(max(height, 0.0), 1.0 - self.y)
    }

    public static let full = NormalizedRect(x: 0, y: 0, width: 1, height: 1)
}

public enum CaptureSourceSelection: Sendable, Codable, Equatable, Hashable {
    case entireDisplay(displayID: UInt32, displayName: String, width: Int, height: Int)
    case window(windowID: UInt32, windowTitle: String, bundleIdentifier: String, appName: String)
    case application(bundleIdentifier: String, appName: String, displayID: UInt32)
    case customRegion(displayID: UInt32, displayName: String, normalizedRect: NormalizedRect, pixelWidth: Int, pixelHeight: Int)

    public var summaryLabel: String {
        switch self {
        case .entireDisplay(_, let name, let w, let h):
            return "\(name) (\(w)×\(h))"
        case .window(_, let title, _, let appName):
            return title.isEmpty ? appName : "\(appName) — \(title)"
        case .application(_, let appName, _):
            return "App: \(appName)"
        case .customRegion(_, let name, _, let w, let h):
            return "Region on \(name) (\(w)×\(h))"
        }
    }
}

public enum VideoQualityPreset: String, Sendable, Codable, CaseIterable, Identifiable {
    case p720 = "720p"
    case p1080 = "1080p"
    case native = "native"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .p720: return "720p HD"
        case .p1080: return "1080p Full HD"
        case .native: return "Native Retina"
        }
    }

    public var maxVerticalPixels: Int? {
        switch self {
        case .p720: return 720
        case .p1080: return 1080
        case .native: return nil
        }
    }

    /// Target H.264 hardware encoder bitrate in bits per second.
    public func targetBitrate(frameRate: Int) -> Int {
        let fpsMultiplier = frameRate >= 60 ? 1.45 : 1.0
        switch self {
        case .p720:
            return Int(4_500_000.0 * fpsMultiplier)
        case .p1080:
            return Int(8_500_000.0 * fpsMultiplier)
        case .native:
            return Int(16_000_000.0 * fpsMultiplier)
        }
    }

    public func scaledDimensions(sourceWidth: Int, sourceHeight: Int) -> (width: Int, height: Int) {
        let safeW = max(2, sourceWidth)
        let safeH = max(2, sourceHeight)
        guard let maxH = maxVerticalPixels, safeH > maxH else {
            // H.264 hardware encoders require even dimensions
            return (safeW - (safeW % 2), safeH - (safeH % 2))
        }
        let scale = Double(maxH) / Double(safeH)
        let scaledW = max(2, Int((Double(safeW) * scale).rounded()))
        let evenW = scaledW - (scaledW % 2)
        let evenH = maxH - (maxH % 2)
        return (evenW, evenH)
    }
}

public enum FrameRatePreset: Int, Sendable, Codable, CaseIterable, Identifiable {
    case fps30 = 30
    case fps60 = 60

    public var id: Int { rawValue }
    public var displayName: String { "\(rawValue) FPS" }
}

public enum CountdownDuration: Int, Sendable, Codable, CaseIterable, Identifiable {
    case none = 0
    case threeSeconds = 3
    case fiveSeconds = 5

    public var id: Int { rawValue }
    public var displayName: String {
        rawValue == 0 ? "No Countdown" : "\(rawValue)s"
    }
}

public enum CameraOverlayShape: String, Sendable, Codable, CaseIterable, Identifiable {
    case circle
    case roundedRectangle

    public var id: String { rawValue }
    public var displayName: String {
        switch self {
        case .circle: return "Circle"
        case .roundedRectangle: return "Rounded Card"
        }
    }
}

public enum CameraOverlayPosition: String, Sendable, Codable, CaseIterable, Identifiable {
    case bottomLeft
    case bottomRight
    case topLeft
    case topRight

    public var id: String { rawValue }
    public var displayName: String {
        switch self {
        case .bottomLeft: return "Bottom Left"
        case .bottomRight: return "Bottom Right"
        case .topLeft: return "Top Left"
        case .topRight: return "Top Right"
        }
    }
}

public struct CameraConfiguration: Sendable, Codable, Equatable {
    public var isEnabled: Bool
    public var deviceUniqueID: String?
    public var shape: CameraOverlayShape
    public var position: CameraOverlayPosition
    /// Width fraction of the recorded canvas (`0.12 ... 0.35`).
    public var relativeWidth: Double
    public var isMirrored: Bool

    public init(
        isEnabled: Bool = true,
        deviceUniqueID: String? = nil,
        shape: CameraOverlayShape = .roundedRectangle,
        position: CameraOverlayPosition = .bottomRight,
        relativeWidth: Double = 0.20,
        isMirrored: Bool = true
    ) {
        self.isEnabled = isEnabled
        self.deviceUniqueID = deviceUniqueID
        self.shape = shape
        self.position = position
        self.relativeWidth = min(max(relativeWidth, 0.12), 0.35)
        self.isMirrored = isMirrored
    }
}

public struct AudioConfiguration: Sendable, Codable, Equatable {
    public var captureMicrophone: Bool
    public var microphoneDeviceUniqueID: String?
    public var captureSystemAudio: Bool
    public var isMicrophoneMuted: Bool

    public init(
        captureMicrophone: Bool = true,
        microphoneDeviceUniqueID: String? = nil,
        captureSystemAudio: Bool = true,
        isMicrophoneMuted: Bool = false
    ) {
        self.captureMicrophone = captureMicrophone
        self.microphoneDeviceUniqueID = microphoneDeviceUniqueID
        self.captureSystemAudio = captureSystemAudio
        self.isMicrophoneMuted = isMicrophoneMuted
    }
}

public struct CursorEffectsConfiguration: Sendable, Codable, Equatable {
    public var showCursor: Bool
    public var highlightCursor: Bool
    public var showClickIndicators: Bool
    public var smoothPointerMotion: Bool
    public var enableAutoZoomOnClicks: Bool

    public init(
        showCursor: Bool = true,
        highlightCursor: Bool = false,
        showClickIndicators: Bool = true,
        smoothPointerMotion: Bool = false,
        enableAutoZoomOnClicks: Bool = false
    ) {
        self.showCursor = showCursor
        self.highlightCursor = highlightCursor
        self.showClickIndicators = showClickIndicators
        self.smoothPointerMotion = smoothPointerMotion
        self.enableAutoZoomOnClicks = enableAutoZoomOnClicks
    }
}

public struct PrivacyConfiguration: Sendable, Codable, Equatable {
    public var excludedApplicationBundleIDs: [String]
    public var excludedWindowIDs: [UInt32]
    public var blurredRegions: [NormalizedRect]
    public var excludeOwnFloatingControls: Bool

    public init(
        excludedApplicationBundleIDs: [String] = [],
        excludedWindowIDs: [UInt32] = [],
        blurredRegions: [NormalizedRect] = [],
        excludeOwnFloatingControls: Bool = true
    ) {
        self.excludedApplicationBundleIDs = excludedApplicationBundleIDs
        self.excludedWindowIDs = excludedWindowIDs
        self.blurredRegions = blurredRegions
        self.excludeOwnFloatingControls = excludeOwnFloatingControls
    }
}

/// Opt-in "Record the Past" rolling clip buffer duration. Disabled by default per privacy policy.
public enum RollingBufferDuration: Int, Sendable, Codable, CaseIterable, Identifiable {
    case disabled = 0
    case seconds15 = 15
    case seconds30 = 30
    case seconds60 = 60

    public var id: Int { rawValue }
    public var displayName: String {
        rawValue == 0 ? "Disabled (Default)" : "Last \(rawValue) Seconds"
    }
}

public enum AnnotationToolKind: String, Sendable, Codable, CaseIterable, Identifiable {
    case pen
    case arrow
    case rectangle
    case circle
    case highlight
    case laserPointer

    public var id: String { rawValue }
    public var displayName: String {
        switch self {
        case .pen: return "Pen"
        case .arrow: return "Arrow"
        case .rectangle: return "Rectangle"
        case .circle: return "Ellipse"
        case .highlight: return "Highlighter"
        case .laserPointer: return "Laser"
        }
    }
}

public struct NormalizedPoint: Sendable, Codable, Equatable, Hashable {
    public var x: Double
    public var y: Double

    public init(x: Double, y: Double) {
        self.x = min(max(x, 0.0), 1.0)
        self.y = min(max(y, 0.0), 1.0)
    }
}

public struct AnnotationStroke: Sendable, Codable, Equatable, Identifiable {
    public var id: UUID
    public var tool: AnnotationToolKind
    public var points: [NormalizedPoint]
    public var colorHex: String
    public var lineWidth: Double
    public var createdAt: Date

    public init(
        id: UUID = UUID(),
        tool: AnnotationToolKind,
        points: [NormalizedPoint],
        colorHex: String = "#FF3B30",
        lineWidth: Double = 4.0,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.tool = tool
        self.points = points
        self.colorHex = colorHex
        self.lineWidth = lineWidth
        self.createdAt = createdAt
    }
}

public struct RecordingConfiguration: Sendable, Codable, Equatable {
    public var source: CaptureSourceSelection
    public var quality: VideoQualityPreset
    public var frameRate: FrameRatePreset
    public var countdown: CountdownDuration
    public var camera: CameraConfiguration
    public var audio: AudioConfiguration
    public var cursorEffects: CursorEffectsConfiguration
    public var privacy: PrivacyConfiguration
    public var destinationProvider: StorageProviderKind
    public var autoUploadWhenConnected: Bool
    public var defaultSharingVisibility: SharingVisibility

    public init(
        source: CaptureSourceSelection = .entireDisplay(displayID: 0, displayName: "Main Display", width: 1920, height: 1080),
        quality: VideoQualityPreset = .p1080,
        frameRate: FrameRatePreset = .fps60,
        countdown: CountdownDuration = .none,
        camera: CameraConfiguration = CameraConfiguration(),
        audio: AudioConfiguration = AudioConfiguration(),
        cursorEffects: CursorEffectsConfiguration = CursorEffectsConfiguration(),
        privacy: PrivacyConfiguration = PrivacyConfiguration(),
        destinationProvider: StorageProviderKind = .googleDrive,
        autoUploadWhenConnected: Bool = true,
        defaultSharingVisibility: SharingVisibility = .anyoneWithLink
    ) {
        self.source = source
        self.quality = quality
        self.frameRate = frameRate
        self.countdown = countdown
        self.camera = camera
        self.audio = audio
        self.cursorEffects = cursorEffects
        self.privacy = privacy
        self.destinationProvider = destinationProvider
        self.autoUploadWhenConnected = autoUploadWhenConnected
        self.defaultSharingVisibility = defaultSharingVisibility
    }
}
