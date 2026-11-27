import Foundation

public struct ConnectedAccountProfile: Sendable, Codable, Equatable {
    public var provider: StorageProviderKind
    public var accountSubject: String
    public var email: String
    public var displayName: String
    public var dedicatedFolderID: String?
    public var dedicatedFolderName: String?
    public var connectedAt: Date

    public init(
        provider: StorageProviderKind,
        accountSubject: String,
        email: String,
        displayName: String,
        dedicatedFolderID: String? = nil,
        dedicatedFolderName: String? = nil,
        connectedAt: Date = Date()
    ) {
        self.provider = provider
        self.accountSubject = accountSubject
        self.email = email
        self.displayName = displayName
        self.dedicatedFolderID = dedicatedFolderID
        self.dedicatedFolderName = dedicatedFolderName
        self.connectedAt = connectedAt
    }
}

public struct StorageQuotaSnapshot: Sendable, Codable, Equatable {
    public var limitBytes: Int64?
    public var usageBytes: Int64
    public var usageInDriveBytes: Int64
    public var fetchedAt: Date

    public init(limitBytes: Int64?, usageBytes: Int64, usageInDriveBytes: Int64, fetchedAt: Date = Date()) {
        self.limitBytes = limitBytes
        self.usageBytes = usageBytes
        self.usageInDriveBytes = usageInDriveBytes
        self.fetchedAt = fetchedAt
    }

    public var remainingBytes: Int64? {
        guard let limitBytes else { return nil }
        return max(0, limitBytes - usageBytes)
    }
}

public struct RemoteFileMetadata: Sendable, Codable, Equatable {
    public var fileID: String
    public var name: String
    public var mimeType: String
    public var sizeBytes: Int64
    public var resourceKey: String?
    public var webViewLink: URL?
    public var isTrashed: Bool
    public var isVideoProcessed: Bool
    public var shared: Bool

    public init(
        fileID: String,
        name: String,
        mimeType: String,
        sizeBytes: Int64,
        resourceKey: String? = nil,
        webViewLink: URL? = nil,
        isTrashed: Bool = false,
        isVideoProcessed: Bool = true,
        shared: Bool = false
    ) {
        self.fileID = fileID
        self.name = name
        self.mimeType = mimeType
        self.sizeBytes = sizeBytes
        self.resourceKey = resourceKey
        self.webViewLink = webViewLink
        self.isTrashed = isTrashed
        self.isVideoProcessed = isVideoProcessed
        self.shared = shared
    }
}

public struct UploadProgressSnapshot: Sendable, Equatable {
    public var recordingID: UUID
    public var bytesSent: Int64
    public var totalBytes: Int64
    public var bytesPerSecond: Double
    public var estimatedSecondsRemaining: Double?

    public init(
        recordingID: UUID,
        bytesSent: Int64,
        totalBytes: Int64,
        bytesPerSecond: Double,
        estimatedSecondsRemaining: Double?
    ) {
        self.recordingID = recordingID
        self.bytesSent = bytesSent
        self.totalBytes = totalBytes
        self.bytesPerSecond = bytesPerSecond
        self.estimatedSecondsRemaining = estimatedSecondsRemaining
    }

    public var fractionCompleted: Double {
        guard totalBytes > 0 else { return 0 }
        return min(1.0, max(0.0, Double(bytesSent) / Double(totalBytes)))
    }
}

/// Provider-agnostic storage abstraction (Section 19).
/// Never forces unsupported capabilities on a provider; UI inspects `capabilities`.
public protocol StorageProvider: Sendable {
    var kind: StorageProviderKind { get }
    var capabilities: ProviderCapabilities { get }

    func authenticate() async throws -> ConnectedAccountProfile
    func disconnect() async throws
    func refreshAuthorizationIfNeeded() async throws
    func currentAccount() async -> ConnectedAccountProfile?

    func ensureDestinationFolder(preferredFolderID: String?, preferredName: String) async throws -> (folderID: String, folderName: String)

    func uploadRecording(
        recordingID: UUID,
        localFileURL: URL,
        remoteTitle: String,
        destinationFolderID: String,
        existingProviderFileIDForReplacement: String?,
        resumableSessionKeychainKey: String,
        onProgress: @Sendable @escaping (UploadProgressSnapshot) -> Void
    ) async throws -> RemoteFileMetadata

    func cancelUpload(recordingID: UUID) async
    func fetchFileMetadata(fileID: String) async throws -> RemoteFileMetadata
    func applySharingPermissions(fileID: String, visibility: SharingVisibility, allowedEmails: [String]) async throws -> RemoteFileMetadata
    func revokeSharing(fileID: String) async throws
    func resolvePlaybackDescriptor(fileMetadata: RemoteFileMetadata) -> PlaybackDescriptor
    func deleteRemoteRecording(fileID: String) async throws
    func checkProviderHealth() async -> Bool
    func fetchStorageQuota() async throws -> StorageQuotaSnapshot
}
