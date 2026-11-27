import Foundation

public enum StorageProviderKind: String, Sendable, Codable, CaseIterable, Identifiable {
    case localOnly = "local_only"
    case googleDrive = "google_drive"
    case oneDrive = "onedrive"
    case dropbox = "dropbox"
    case youtube = "youtube"
    case s3Compatible = "s3_compatible"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .localOnly: return "Local Mac Storage"
        case .googleDrive: return "Google Drive"
        case .oneDrive: return "Microsoft OneDrive (Planned)"
        case .dropbox: return "Dropbox (Planned)"
        case .youtube: return "YouTube Unlisted (Optional)"
        case .s3Compatible: return "Personal S3 / R2 (Planned)"
        }
    }

    public var isImplementedInInitialRelease: Bool {
        switch self {
        case .localOnly, .googleDrive:
            return true
        case .oneDrive, .dropbox, .youtube, .s3Compatible:
            return false
        }
    }
}

public struct ProviderCapabilities: Sendable, Codable, Equatable {
    public var resumableUploads: Bool
    public var publicLinkSharing: Bool
    public var restrictedSharing: Bool
    public var directBrowserPlayback: Bool
    public var embeddedIframePlayback: Bool
    public var privateAuthenticatedPlayback: Bool
    public var programmaticPlaybackControl: Bool
    public var inPlaceFileReplacement: Bool
    public var storageQuotaReporting: Bool

    public init(
        resumableUploads: Bool,
        publicLinkSharing: Bool,
        restrictedSharing: Bool,
        directBrowserPlayback: Bool,
        embeddedIframePlayback: Bool,
        privateAuthenticatedPlayback: Bool,
        programmaticPlaybackControl: Bool,
        inPlaceFileReplacement: Bool,
        storageQuotaReporting: Bool
    ) {
        self.resumableUploads = resumableUploads
        self.publicLinkSharing = publicLinkSharing
        self.restrictedSharing = restrictedSharing
        self.directBrowserPlayback = directBrowserPlayback
        self.embeddedIframePlayback = embeddedIframePlayback
        self.privateAuthenticatedPlayback = privateAuthenticatedPlayback
        self.programmaticPlaybackControl = programmaticPlaybackControl
        self.inPlaceFileReplacement = inPlaceFileReplacement
        self.storageQuotaReporting = storageQuotaReporting
    }

    /// Evidence-based Google Drive capability profile verified in Phase 0:
    /// - Supports 256 KiB-aligned resumable uploads, public & restricted sharing, `/preview` iframe playback,
    ///   in-place file revision replacement (`PATCH /upload/drive/v3/files/{fileId}`), and `about.get` storage quota.
    /// - Does NOT support reliable unproxied `<video>` direct playback (>100 MB HTML virus-scan warning, CORS,
    ///   and OAuth bearer header limitations) and does NOT expose programmatic `postMessage` iframe controls.
    public static let googleDriveVerified = ProviderCapabilities(
        resumableUploads: true,
        publicLinkSharing: true,
        restrictedSharing: true,
        directBrowserPlayback: false,
        embeddedIframePlayback: true,
        privateAuthenticatedPlayback: true,
        programmaticPlaybackControl: false,
        inPlaceFileReplacement: true,
        storageQuotaReporting: true
    )

    public static let localOnlyVerified = ProviderCapabilities(
        resumableUploads: false,
        publicLinkSharing: false,
        restrictedSharing: false,
        directBrowserPlayback: true,
        embeddedIframePlayback: false,
        privateAuthenticatedPlayback: false,
        programmaticPlaybackControl: true,
        inPlaceFileReplacement: true,
        storageQuotaReporting: true
    )

    public static let directCORSObjectStorageVerified = ProviderCapabilities(
        resumableUploads: true,
        publicLinkSharing: true,
        restrictedSharing: true,
        directBrowserPlayback: true,
        embeddedIframePlayback: false,
        privateAuthenticatedPlayback: true,
        programmaticPlaybackControl: true,
        inPlaceFileReplacement: true,
        storageQuotaReporting: false
    )
}

public enum PlaybackMode: String, Sendable, Codable, Equatable {
    case googleDriveEmbed = "google_drive_embed"
    case directMediaHTML5 = "direct_media_html5"
    case youtubeEmbed = "youtube_embed"
}

public struct PlayerCapabilities: Sendable, Codable, Equatable {
    public var canPlayPauseProgrammatically: Bool
    public var canSeekProgrammatically: Bool
    public var canReadCurrentTime: Bool
    public var canReadDuration: Bool
    public var emitsPlaybackEvents: Bool
    public var canChangePlaybackSpeed: Bool
    public var supportsFullscreen: Bool
    public var supportsSpatialAnnotations: Bool
    public var supportsAutoSyncedTimestamps: Bool
    public var supportsManualTimestamps: Bool
    public var supportsCustomControls: Bool

    public init(
        canPlayPauseProgrammatically: Bool,
        canSeekProgrammatically: Bool,
        canReadCurrentTime: Bool,
        canReadDuration: Bool,
        emitsPlaybackEvents: Bool,
        canChangePlaybackSpeed: Bool,
        supportsFullscreen: Bool,
        supportsSpatialAnnotations: Bool,
        supportsAutoSyncedTimestamps: Bool,
        supportsManualTimestamps: Bool,
        supportsCustomControls: Bool
    ) {
        self.canPlayPauseProgrammatically = canPlayPauseProgrammatically
        self.canSeekProgrammatically = canSeekProgrammatically
        self.canReadCurrentTime = canReadCurrentTime
        self.canReadDuration = canReadDuration
        self.emitsPlaybackEvents = emitsPlaybackEvents
        self.canChangePlaybackSpeed = canChangePlaybackSpeed
        self.supportsFullscreen = supportsFullscreen
        self.supportsSpatialAnnotations = supportsSpatialAnnotations
        self.supportsAutoSyncedTimestamps = supportsAutoSyncedTimestamps
        self.supportsManualTimestamps = supportsManualTimestamps
        self.supportsCustomControls = supportsCustomControls
    }

    public static let googleDriveEmbedded = PlayerCapabilities(
        canPlayPauseProgrammatically: false,
        canSeekProgrammatically: false,
        canReadCurrentTime: false,
        canReadDuration: false,
        emitsPlaybackEvents: false,
        canChangePlaybackSpeed: false,
        supportsFullscreen: true,
        supportsSpatialAnnotations: false,
        supportsAutoSyncedTimestamps: false,
        supportsManualTimestamps: true,
        supportsCustomControls: false
    )

    public static let directHTML5Media = PlayerCapabilities(
        canPlayPauseProgrammatically: true,
        canSeekProgrammatically: true,
        canReadCurrentTime: true,
        canReadDuration: true,
        emitsPlaybackEvents: true,
        canChangePlaybackSpeed: true,
        supportsFullscreen: true,
        supportsSpatialAnnotations: true,
        supportsAutoSyncedTimestamps: true,
        supportsManualTimestamps: true,
        supportsCustomControls: true
    )

    public static let youtubeEmbedded = PlayerCapabilities(
        canPlayPauseProgrammatically: true,
        canSeekProgrammatically: true,
        canReadCurrentTime: true,
        canReadDuration: true,
        emitsPlaybackEvents: true,
        canChangePlaybackSpeed: true,
        supportsFullscreen: true,
        supportsSpatialAnnotations: false,
        supportsAutoSyncedTimestamps: true,
        supportsManualTimestamps: true,
        supportsCustomControls: false
    )
}

public struct PlaybackDescriptor: Sendable, Codable, Equatable {
    public var mode: PlaybackMode
    public var playbackURL: URL
    public var fallbackWebViewURL: URL?
    public var resourceKey: String?
    public var isProcessingOnProvider: Bool
    public var capabilities: PlayerCapabilities

    public init(
        mode: PlaybackMode,
        playbackURL: URL,
        fallbackWebViewURL: URL? = nil,
        resourceKey: String? = nil,
        isProcessingOnProvider: Bool = false,
        capabilities: PlayerCapabilities
    ) {
        self.mode = mode
        self.playbackURL = playbackURL
        self.fallbackWebViewURL = fallbackWebViewURL
        self.resourceKey = resourceKey
        self.isProcessingOnProvider = isProcessingOnProvider
        self.capabilities = capabilities
    }
}
