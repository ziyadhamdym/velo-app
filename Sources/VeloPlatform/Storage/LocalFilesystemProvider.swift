import Foundation
#if canImport(VeloDomain)
import VeloDomain
#endif

/// Offline-first Local Filesystem Storage Provider conforming to `StorageProvider`.
public final class LocalFilesystemProvider: StorageProvider, Sendable {
    public let kind: StorageProviderKind = .localOnly
    public let capabilities: ProviderCapabilities = .localOnlyVerified
    public let rootDirectoryURL: URL

    public init(rootDirectoryURL: URL) {
        self.rootDirectoryURL = rootDirectoryURL
    }

    public func authenticate() async throws -> ConnectedAccountProfile {
        ConnectedAccountProfile(
            provider: .localOnly,
            accountSubject: "local-mac-user",
            email: "Local Mac Storage",
            displayName: Host.current().localizedName ?? "This Mac",
            dedicatedFolderID: rootDirectoryURL.path,
            dedicatedFolderName: rootDirectoryURL.lastPathComponent
        )
    }

    public func disconnect() async throws {}
    public func refreshAuthorizationIfNeeded() async throws {}

    public func currentAccount() async -> ConnectedAccountProfile? {
        try? await authenticate()
    }

    public func ensureDestinationFolder(preferredFolderID: String?, preferredName: String) async throws -> (folderID: String, folderName: String) {
        try FileManager.default.createDirectory(at: rootDirectoryURL, withIntermediateDirectories: true)
        return (rootDirectoryURL.path, rootDirectoryURL.lastPathComponent)
    }

    public func uploadRecording(
        recordingID: UUID,
        localFileURL: URL,
        remoteTitle: String,
        destinationFolderID: String,
        existingProviderFileIDForReplacement: String?,
        resumableSessionKeychainKey: String,
        onProgress: @Sendable @escaping (UploadProgressSnapshot) -> Void
    ) async throws -> RemoteFileMetadata {
        let attrs = try FileManager.default.attributesOfItem(atPath: localFileURL.path)
        let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
        onProgress(UploadProgressSnapshot(
            recordingID: recordingID,
            bytesSent: size,
            totalBytes: size,
            bytesPerSecond: Double(size),
            estimatedSecondsRemaining: 0
        ))
        return RemoteFileMetadata(
            fileID: localFileURL.path,
            name: localFileURL.lastPathComponent,
            mimeType: "video/mp4",
            sizeBytes: size,
            isTrashed: false,
            isVideoProcessed: true,
            shared: false
        )
    }

    public func cancelUpload(recordingID: UUID) async {}

    public func fetchFileMetadata(fileID: String) async throws -> RemoteFileMetadata {
        guard FileManager.default.fileExists(atPath: fileID) else {
            throw VeloError.remoteFileDeleted(providerFileID: fileID)
        }
        let attrs = try FileManager.default.attributesOfItem(atPath: fileID)
        let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
        return RemoteFileMetadata(
            fileID: fileID,
            name: URL(fileURLWithPath: fileID).lastPathComponent,
            mimeType: "video/mp4",
            sizeBytes: size
        )
    }

    public func applySharingPermissions(fileID: String, visibility: SharingVisibility, allowedEmails: [String]) async throws -> RemoteFileMetadata {
        throw VeloError.unsupportedProviderCapability(capability: "Cloud Link Sharing", provider: kind.displayName)
    }

    public func revokeSharing(fileID: String) async throws {}

    public func resolvePlaybackDescriptor(fileMetadata: RemoteFileMetadata) -> PlaybackDescriptor {
        PlaybackDescriptor(
            mode: .directMediaHTML5,
            playbackURL: URL(fileURLWithPath: fileMetadata.fileID),
            capabilities: .directHTML5Media
        )
    }

    public func deleteRemoteRecording(fileID: String) async throws {
        if FileManager.default.fileExists(atPath: fileID) {
            try FileManager.default.removeItem(atPath: fileID)
        }
    }

    public func checkProviderHealth() async -> Bool { true }

    public func fetchStorageQuota() async throws -> StorageQuotaSnapshot {
        let values = try? rootDirectoryURL.resourceValues(forKeys: [.volumeTotalCapacityKey, .volumeAvailableCapacityForImportantUsageKey])
        let total = values?.volumeTotalCapacity.map(Int64.init)
        let avail = values?.volumeAvailableCapacityForImportantUsage ?? 0
        let used = total.map { max(0, $0 - avail) } ?? 0
        return StorageQuotaSnapshot(limitBytes: total, usageBytes: used, usageInDriveBytes: used)
    }
}
