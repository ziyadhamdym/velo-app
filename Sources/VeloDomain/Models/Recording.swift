import Foundation

/// Complete offline-first Recording entity (Section 11).
public struct Recording: Sendable, Codable, Equatable, Identifiable {
    public var id: UUID
    public var title: String
    public var createdAt: Date
    public var updatedAt: Date
    public var durationSeconds: Double
    public var width: Int
    public var height: Int
    public var frameRate: Int
    public var fileSizeBytes: Int64
    public var localFilePath: String?
    public var thumbnailPath: String?
    public var storageProvider: StorageProviderKind
    public var uploadState: UploadLifecycleState
    public var sharingVisibility: SharingVisibility
    public var sharingStatus: SharingStatus
    public var publicShareID: String?
    public var brandedShareURL: String?
    public var providerFileID: String?
    public var providerResourceKey: String?
    public var providerWebViewURL: String?
    public var providerFolderID: String?
    public var backendRecordingID: String?
    public var version: Int
    public var hasCameraTrack: Bool
    public var hasMicrophoneAudio: Bool
    public var hasSystemAudio: Bool
    public var lastErrorMessage: String?
    public var aiInsights: RecordingAIInsights?

    public init(
        id: UUID = UUID(),
        title: String,
        createdAt: Date = Date(),
        updatedAt: Date = Date(),
        durationSeconds: Double,
        width: Int,
        height: Int,
        frameRate: Int,
        fileSizeBytes: Int64,
        localFilePath: String?,
        thumbnailPath: String? = nil,
        storageProvider: StorageProviderKind = .localOnly,
        uploadState: UploadLifecycleState = .localOnly,
        sharingVisibility: SharingVisibility = .privateAccess,
        sharingStatus: SharingStatus = .notShared,
        publicShareID: String? = nil,
        brandedShareURL: String? = nil,
        providerFileID: String? = nil,
        providerResourceKey: String? = nil,
        providerWebViewURL: String? = nil,
        providerFolderID: String? = nil,
        backendRecordingID: String? = nil,
        version: Int = 1,
        hasCameraTrack: Bool = false,
        hasMicrophoneAudio: Bool = true,
        hasSystemAudio: Bool = true,
        lastErrorMessage: String? = nil,
        aiInsights: RecordingAIInsights? = nil
    ) {
        self.id = id
        self.title = title
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.durationSeconds = durationSeconds
        self.width = width
        self.height = height
        self.frameRate = frameRate
        self.fileSizeBytes = fileSizeBytes
        self.localFilePath = localFilePath
        self.thumbnailPath = thumbnailPath
        self.storageProvider = storageProvider
        self.uploadState = uploadState
        self.sharingVisibility = sharingVisibility
        self.sharingStatus = sharingStatus
        self.publicShareID = publicShareID
        self.brandedShareURL = brandedShareURL
        self.providerFileID = providerFileID
        self.providerResourceKey = providerResourceKey
        self.providerWebViewURL = providerWebViewURL
        self.providerFolderID = providerFolderID
        self.backendRecordingID = backendRecordingID
        self.version = version
        self.hasCameraTrack = hasCameraTrack
        self.hasMicrophoneAudio = hasMicrophoneAudio
        self.hasSystemAudio = hasSystemAudio
        self.lastErrorMessage = lastErrorMessage
        self.aiInsights = aiInsights
    }

    public var resolutionLabel: String {
        "\(width)×\(height)"
    }

    public var hasLocalCopy: Bool {
        guard let localFilePath, !localFilePath.isEmpty else { return false }
        return FileManager.default.fileExists(atPath: localFilePath)
    }

    public var hasCloudCopy: Bool {
        guard let providerFileID, !providerFileID.isEmpty else { return false }
        return sharingStatus != .remoteDeleted
    }
}

public enum RecordingSortOrder: String, Sendable, Codable, CaseIterable, Identifiable {
    case newestFirst = "newest"
    case oldestFirst = "oldest"
    case longestDuration = "longest"
    case largestSize = "largest"
    case alphabetical = "title"

    public var id: String { rawValue }
    public var displayName: String {
        switch self {
        case .newestFirst: return "Newest First"
        case .oldestFirst: return "Oldest First"
        case .longestDuration: return "Longest Duration"
        case .largestSize: return "Largest File Size"
        case .alphabetical: return "Title (A–Z)"
        }
    }
}

public enum RecordingFilterScope: String, Sendable, Codable, CaseIterable, Identifiable {
    case all
    case sharedOnly
    case cloudUploaded
    case localOnly
    case pendingUploads
    case attentionNeeded

    public var id: String { rawValue }
    public var displayName: String {
        switch self {
        case .all: return "All Recordings"
        case .sharedOnly: return "Shared Links"
        case .cloudUploaded: return "In Cloud Storage"
        case .localOnly: return "Local Only"
        case .pendingUploads: return "Uploading / Queued"
        case .attentionNeeded: return "Needs Attention"
        }
    }
}
