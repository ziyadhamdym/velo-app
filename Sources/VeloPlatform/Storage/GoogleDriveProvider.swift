import Foundation
import os
#if canImport(VeloDomain)
import VeloDomain
#endif

/// Direct device-to-Google-Drive storage provider (Sections 12 & 19).
/// - Uses minimal `drive.file` scope
/// - Maintains a stable dedicated folder via Drive ID + `appProperties` reconciliation
/// - Streams 256 KiB-aligned chunks directly from disk via `FileHandle` (never buffering whole videos in RAM)
/// - Stores resumable upload session URIs in Keychain and reconciles uncertain uploads via `veloRecordingID`
/// - Applies and verifies explicit per-file sharing permissions without ever exposing owner OAuth credentials
public final class GoogleDriveProvider: StorageProvider, @unchecked Sendable {
    public let kind: StorageProviderKind = .googleDrive
    public let capabilities: ProviderCapabilities = .googleDriveVerified

    private let authService: GoogleDriveAuthService
    private let credentialStore: CredentialStoreProtocol
    private let urlSession: URLSession
    private let retryPolicy: RetryPolicy
    private let preferredChunkBytes: Int64
    private let cancelledUploadsLock = OSAllocatedUnfairLock<Set<UUID>>(initialState: [])

    public init(
        authService: GoogleDriveAuthService,
        credentialStore: CredentialStoreProtocol,
        urlSession: URLSession = .shared,
        retryPolicy: RetryPolicy = RetryPolicy(),
        preferredChunkBytes: Int64 = 8 * 1024 * 1024 // 8 MiB = 32 × 256 KiB
    ) {
        self.authService = authService
        self.credentialStore = credentialStore
        self.urlSession = urlSession
        self.retryPolicy = retryPolicy
        self.preferredChunkBytes = preferredChunkBytes
    }

    public func authenticate() async throws -> ConnectedAccountProfile {
        try await authService.signInInteractively()
    }

    public func disconnect() async throws {
        try await authService.disconnect()
    }

    public func refreshAuthorizationIfNeeded() async throws {
        _ = try await authService.validAccessToken()
    }

    public func currentAccount() async -> ConnectedAccountProfile? {
        await authService.currentAccountProfile()
    }

    // MARK: - Dedicated Folder Discovery, Creation & Recovery (Section 12.2)

    public func ensureDestinationFolder(
        preferredFolderID: String?,
        preferredName: String
    ) async throws -> (folderID: String, folderName: String) {
        // 1. Verify stored folder ID first (handles user folder renames transparently)
        if let preferredFolderID, !preferredFolderID.isEmpty {
            if let verified = try await checkExistingFolder(folderID: preferredFolderID) {
                return verified
            }
        }

        // 2. Discover existing Velo-managed folder via `appProperties` to prevent duplicates
        let query = "mimeType = 'application/vnd.google-apps.folder' and trashed = false and appProperties has { key='veloManagedFolder' and value='true' }"
        var comps = URLComponents(string: "https://www.googleapis.com/drive/v3/files")!
        comps.queryItems = [
            URLQueryItem(name: "q", value: query),
            URLQueryItem(name: "fields", value: "files(id,name,trashed)"),
            URLQueryItem(name: "pageSize", value: "5"),
            URLQueryItem(name: "spaces", value: "drive")
        ]
        let listData = try await authorizedRequest(url: comps.url!, method: "GET")
        struct FolderList: Decodable {
            struct Item: Decodable { let id: String; let name: String; let trashed: Bool? }
            let files: [Item]
        }
        let existingList = try JSONDecoder().decode(FolderList.self, from: listData)
        if let existing = existingList.files.first(where: { $0.trashed != true }) {
            try await persistFolderInAccountProfile(folderID: existing.id, folderName: existing.name)
            return (existing.id, existing.name)
        }

        // 3. Create new private dedicated folder (never publicly shared)
        let folderName = preferredName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? ProductIdentity.default.dedicatedCloudFolderName
            : preferredName
        let body: [String: Any] = [
            "name": folderName,
            "mimeType": "application/vnd.google-apps.folder",
            "appProperties": [
                "veloManagedFolder": "true"
            ]
        ]
        let createURL = URL(string: "https://www.googleapis.com/drive/v3/files?fields=id,name")!
        let createdData = try await authorizedRequest(
            url: createURL,
            method: "POST",
            jsonBody: try JSONSerialization.data(withJSONObject: body)
        )
        struct CreatedFolder: Decodable { let id: String; let name: String }
        let created = try JSONDecoder().decode(CreatedFolder.self, from: createdData)
        try await persistFolderInAccountProfile(folderID: created.id, folderName: created.name)
        return (created.id, created.name)
    }

    private func checkExistingFolder(folderID: String) async throws -> (String, String)? {
        let escaped = folderID.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? folderID
        let url = URL(string: "https://www.googleapis.com/drive/v3/files/\(escaped)?fields=id,name,trashed,mimeType")!
        do {
            let data = try await authorizedRequest(url: url, method: "GET")
            struct FolderMeta: Decodable {
                let id: String
                let name: String
                let trashed: Bool?
                let mimeType: String?
            }
            let meta = try JSONDecoder().decode(FolderMeta.self, from: data)
            if meta.trashed == true || meta.mimeType != "application/vnd.google-apps.folder" {
                return nil
            }
            return (meta.id, meta.name)
        } catch VeloError.remoteFileDeleted {
            return nil
        }
    }

    private func persistFolderInAccountProfile(folderID: String, folderName: String) async throws {
        if var profile = await authService.currentAccountProfile() {
            profile.dedicatedFolderID = folderID
            profile.dedicatedFolderName = folderName
            try await authService.saveUpdatedAccountProfile(profile)
        }
    }

    // MARK: - Resumable Direct Upload Pipeline (Section 12.3)

    public func cancelUpload(recordingID: UUID) async {
        _ = cancelledUploadsLock.withLock { $0.insert(recordingID) }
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
        _ = cancelledUploadsLock.withLock { $0.remove(recordingID) }

        let attrs = try FileManager.default.attributesOfItem(atPath: localFileURL.path)
        let totalBytes = (attrs[.size] as? NSNumber)?.int64Value ?? 0
        guard totalBytes > 0 else {
            throw VeloError.recordingFinalizationFailed(reason: "Local recording file is empty.")
        }

        // 0. Reconcile uncertain prior upload if not replacing an existing file (prevents duplicate remote files!)
        if existingProviderFileIDForReplacement == nil,
           let reconciled = try await findExistingFileByRecordingID(recordingID: recordingID),
           reconciled.sizeBytes == totalBytes {
            try? credentialStore.deleteSecret(forKey: resumableSessionKeychainKey)
            onProgress(UploadProgressSnapshot(
                recordingID: recordingID,
                bytesSent: totalBytes,
                totalBytes: totalBytes,
                bytesPerSecond: 0,
                estimatedSecondsRemaining: 0
            ))
            return reconciled
        }

        // 1. Check storage quota proactively if reported
        if let quota = try? await fetchStorageQuota(),
           let remaining = quota.remainingBytes,
           remaining < totalBytes {
            throw VeloError.storageQuotaExceeded
        }

        // 2. Recover existing resumable session URI from Keychain or initiate a new session
        var sessionURL: URL
        var confirmedOffset: Int64 = 0

        if let savedData = try credentialStore.loadSecret(forKey: resumableSessionKeychainKey),
           let savedString = String(data: savedData, encoding: .utf8),
           let savedURL = URL(string: savedString) {
            switch try await queryResumableOffset(sessionURL: savedURL, totalBytes: totalBytes) {
            case .completed(let metadata):
                try? credentialStore.deleteSecret(forKey: resumableSessionKeychainKey)
                return metadata
            case .incomplete(let nextByte):
                sessionURL = savedURL
                confirmedOffset = nextByte
            case .expired:
                try? credentialStore.deleteSecret(forKey: resumableSessionKeychainKey)
                sessionURL = try await createResumableSession(
                    recordingID: recordingID,
                    remoteTitle: remoteTitle,
                    destinationFolderID: destinationFolderID,
                    existingFileID: existingProviderFileIDForReplacement,
                    totalBytes: totalBytes
                )
                try credentialStore.saveSecret(Data(sessionURL.absoluteString.utf8), forKey: resumableSessionKeychainKey)
            }
        } else {
            sessionURL = try await createResumableSession(
                recordingID: recordingID,
                remoteTitle: remoteTitle,
                destinationFolderID: destinationFolderID,
                existingFileID: existingProviderFileIDForReplacement,
                totalBytes: totalBytes
            )
            try credentialStore.saveSecret(Data(sessionURL.absoluteString.utf8), forKey: resumableSessionKeychainKey)
        }

        // 3. Stream 256 KiB-aligned chunks directly from local disk
        let fileHandle = try FileHandle(forReadingFrom: localFileURL)
        defer { try? fileHandle.close() }

        let startClock = CFAbsoluteTimeGetCurrent()
        let initialBytesAtSessionResume = confirmedOffset

        while confirmedOffset < totalBytes {
            let isCancelled = cancelledUploadsLock.withLock { $0.contains(recordingID) }
            if isCancelled {
                try? credentialStore.deleteSecret(forKey: resumableSessionKeychainKey)
                throw CancellationError()
            }

            let remaining = totalBytes - confirmedOffset
            let chunkLen = RetryPolicy.alignedChunkLength(
                preferredChunkSize: preferredChunkBytes,
                remainingBytes: remaining
            )

            try fileHandle.seek(toOffset: UInt64(confirmedOffset))
            guard let chunkData = try fileHandle.read(upToCount: Int(chunkLen)), !chunkData.isEmpty else {
                throw VeloError.recordingFinalizationFailed(reason: "Unexpected EOF while reading local MP4.")
            }

            let endByte = confirmedOffset + Int64(chunkData.count) - 1
            let contentRange = "bytes \(confirmedOffset)-\(endByte)/\(totalBytes)"

            var attempt = 0
            while true {
                attempt += 1
                do {
                    let result = try await sendChunk(
                        sessionURL: sessionURL,
                        chunkData: chunkData,
                        contentRange: contentRange
                    )
                    switch result {
                    case .chunkAccepted(let upperCommittedByte):
                        confirmedOffset = max(confirmedOffset + 1, upperCommittedByte + 1)
                        let elapsed = max(0.05, CFAbsoluteTimeGetCurrent() - startClock)
                        let speed = Double(confirmedOffset - initialBytesAtSessionResume) / elapsed
                        let eta = speed > 1024 ? Double(totalBytes - confirmedOffset) / speed : nil
                        onProgress(UploadProgressSnapshot(
                            recordingID: recordingID,
                            bytesSent: confirmedOffset,
                            totalBytes: totalBytes,
                            bytesPerSecond: max(0, speed),
                            estimatedSecondsRemaining: eta
                        ))
                    case .uploadCompleted(let metadata):
                        try? credentialStore.deleteSecret(forKey: resumableSessionKeychainKey)
                        onProgress(UploadProgressSnapshot(
                            recordingID: recordingID,
                            bytesSent: totalBytes,
                            totalBytes: totalBytes,
                            bytesPerSecond: 0,
                            estimatedSecondsRemaining: 0
                        ))
                        return metadata
                    }
                    break
                } catch VeloError.uploadSessionExpired {
                    try? credentialStore.deleteSecret(forKey: resumableSessionKeychainKey)
                    throw VeloError.uploadSessionExpired
                } catch let err as VeloError where attempt < retryPolicy.maxAttempts && Self.isTransientUploadError(err) {
                    let delay = retryPolicy.delaySeconds(forAttempt: attempt)
                    try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                    // Re-probe server offset before resending so we never send misaligned bytes
                    if case .incomplete(let serverOffset) = try await queryResumableOffset(sessionURL: sessionURL, totalBytes: totalBytes) {
                        confirmedOffset = serverOffset
                        break
                    }
                }
            }
        }

        // Final metadata fetch if loop exited at exact byte boundary
        if let reconciled = try await findExistingFileByRecordingID(recordingID: recordingID) {
            try? credentialStore.deleteSecret(forKey: resumableSessionKeychainKey)
            return reconciled
        }
        throw VeloError.uploadInterrupted(bytesUploaded: confirmedOffset)
    }

    // MARK: - Permissions & Sharing (Section 12.4)

    public func fetchFileMetadata(fileID: String) async throws -> RemoteFileMetadata {
        let escaped = fileID.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? fileID
        let fields = "id,name,mimeType,size,trashed,shared,resourceKey,webViewLink,videoMediaMetadata"
        let url = URL(string: "https://www.googleapis.com/drive/v3/files/\(escaped)?fields=\(fields)")!
        let data = try await authorizedRequest(url: url, method: "GET")
        return try Self.decodeDriveFileMetadata(from: data)
    }

    public func applySharingPermissions(
        fileID: String,
        visibility: SharingVisibility,
        allowedEmails: [String]
    ) async throws -> RemoteFileMetadata {
        let escaped = fileID.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? fileID

        switch visibility {
        case .privateAccess:
            try await revokeSharing(fileID: fileID)

        case .anyoneWithLink:
            let permURL = URL(string: "https://www.googleapis.com/drive/v3/files/\(escaped)/permissions")!
            let payload: [String: Any] = [
                "role": "reader",
                "type": "anyone",
                "allowFileDiscovery": false
            ]
            do {
                _ = try await authorizedRequest(
                    url: permURL,
                    method: "POST",
                    jsonBody: try JSONSerialization.data(withJSONObject: payload)
                )
            } catch let err as VeloError {
                throw VeloError.remotePermissionChangeFailed(reason: err.localizedDescription)
            }

        case .restricted:
            try await revokeAnyonePermissionIfPresent(fileID: fileID)
            let permURL = URL(string: "https://www.googleapis.com/drive/v3/files/\(escaped)/permissions?sendNotificationEmail=false")!
            for email in allowedEmails where email.contains("@") {
                let payload: [String: Any] = [
                    "role": "reader",
                    "type": "user",
                    "emailAddress": email.trimmingCharacters(in: .whitespacesAndNewlines)
                ]
                _ = try await authorizedRequest(
                    url: permURL,
                    method: "POST",
                    jsonBody: try JSONSerialization.data(withJSONObject: payload)
                )
            }
        }

        // Verify actual applied remote metadata & permission state
        let verified = try await fetchFileMetadata(fileID: fileID)
        if visibility == .anyoneWithLink && !verified.shared {
            throw VeloError.remotePermissionChangeFailed(
                reason: "Google Drive reported file is still not shared (Workspace policy may block public links)."
            )
        }
        return verified
    }

    public func revokeSharing(fileID: String) async throws {
        let escaped = fileID.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? fileID
        let listURL = URL(string: "https://www.googleapis.com/drive/v3/files/\(escaped)/permissions?fields=permissions(id,type,role)")!
        let data = try await authorizedRequest(url: listURL, method: "GET")
        struct PermList: Decodable {
            struct Item: Decodable { let id: String; let type: String; let role: String }
            let permissions: [Item]
        }
        let perms = try JSONDecoder().decode(PermList.self, from: data)
        for perm in perms.permissions where perm.role != "owner" {
            let delURL = URL(string: "https://www.googleapis.com/drive/v3/files/\(escaped)/permissions/\(perm.id)")!
            _ = try? await authorizedRequest(url: delURL, method: "DELETE")
        }
    }

    private func revokeAnyonePermissionIfPresent(fileID: String) async throws {
        let escaped = fileID.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? fileID
        let listURL = URL(string: "https://www.googleapis.com/drive/v3/files/\(escaped)/permissions?fields=permissions(id,type,role)")!
        let data = try await authorizedRequest(url: listURL, method: "GET")
        struct PermList: Decodable {
            struct Item: Decodable { let id: String; let type: String; let role: String }
            let permissions: [Item]
        }
        let perms = try JSONDecoder().decode(PermList.self, from: data)
        if let anyonePerm = perms.permissions.first(where: { $0.type == "anyone" }) {
            let delURL = URL(string: "https://www.googleapis.com/drive/v3/files/\(escaped)/permissions/\(anyonePerm.id)")!
            _ = try? await authorizedRequest(url: delURL, method: "DELETE")
        }
    }

    public func resolvePlaybackDescriptor(fileMetadata: RemoteFileMetadata) -> PlaybackDescriptor {
        var comps = URLComponents(string: "https://drive.google.com/file/d/\(fileMetadata.fileID)/preview")!
        if let rk = fileMetadata.resourceKey, !rk.isEmpty {
            comps.queryItems = [URLQueryItem(name: "resourcekey", value: rk)]
        }
        return PlaybackDescriptor(
            mode: .googleDriveEmbed,
            playbackURL: comps.url!,
            fallbackWebViewURL: fileMetadata.webViewLink,
            resourceKey: fileMetadata.resourceKey,
            isProcessingOnProvider: !fileMetadata.isVideoProcessed,
            capabilities: .googleDriveEmbedded
        )
    }

    public func deleteRemoteRecording(fileID: String) async throws {
        let escaped = fileID.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? fileID
        let url = URL(string: "https://www.googleapis.com/drive/v3/files/\(escaped)")!
        _ = try await authorizedRequest(url: url, method: "DELETE")
    }

    public func checkProviderHealth() async -> Bool {
        do {
            _ = try await fetchStorageQuota()
            return true
        } catch {
            return false
        }
    }

    public func fetchStorageQuota() async throws -> StorageQuotaSnapshot {
        let url = URL(string: "https://www.googleapis.com/drive/v3/about?fields=storageQuota")!
        let data = try await authorizedRequest(url: url, method: "GET")
        struct AboutResp: Decodable {
            struct Quota: Decodable {
                let limit: String?
                let usage: String?
                let usageInDrive: String?
            }
            let storageQuota: Quota
        }
        let decoded = try JSONDecoder().decode(AboutResp.self, from: data)
        return StorageQuotaSnapshot(
            limitBytes: decoded.storageQuota.limit.flatMap(Int64.init),
            usageBytes: decoded.storageQuota.usage.flatMap(Int64.init) ?? 0,
            usageInDriveBytes: decoded.storageQuota.usageInDrive.flatMap(Int64.init) ?? 0
        )
    }

    // MARK: - Resumable Protocol Internals

    private enum SessionProbeResult {
        case incomplete(nextByteOffset: Int64)
        case completed(RemoteFileMetadata)
        case expired
    }

    private enum ChunkSendOutcome {
        case chunkAccepted(upperCommittedByte: Int64)
        case uploadCompleted(RemoteFileMetadata)
    }

    private func createResumableSession(
        recordingID: UUID,
        remoteTitle: String,
        destinationFolderID: String,
        existingFileID: String?,
        totalBytes: Int64
    ) async throws -> URL {
        let safeFileName = remoteTitle.hasSuffix(".mp4") ? remoteTitle : "\(remoteTitle).mp4"
        let url: URL
        let method: String
        var metadataDict: [String: Any] = [
            "name": safeFileName,
            "mimeType": "video/mp4",
            "appProperties": [
                "veloRecordingID": recordingID.uuidString
            ]
        ]

        if let existingFileID, !existingFileID.isEmpty {
            let escaped = existingFileID.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? existingFileID
            url = URL(string: "https://www.googleapis.com/upload/drive/v3/files/\(escaped)?uploadType=resumable&fields=id,name,mimeType,size,trashed,shared,resourceKey,webViewLink,videoMediaMetadata")!
            method = "PATCH"
        } else {
            metadataDict["parents"] = [destinationFolderID]
            url = URL(string: "https://www.googleapis.com/upload/drive/v3/files?uploadType=resumable&fields=id,name,mimeType,size,trashed,shared,resourceKey,webViewLink,videoMediaMetadata")!
            method = "POST"
        }

        let token = try await authService.validAccessToken()
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json; charset=UTF-8", forHTTPHeaderField: "Content-Type")
        req.setValue("video/mp4", forHTTPHeaderField: "X-Upload-Content-Type")
        req.setValue(String(totalBytes), forHTTPHeaderField: "X-Upload-Content-Length")
        req.httpBody = try JSONSerialization.data(withJSONObject: metadataDict)

        let (_, response) = try await urlSession.data(for: req)
        guard let http = response as? HTTPURLResponse else {
            throw VeloError.offline
        }
        if http.statusCode == 401 {
            let refreshed = try await authService.forceRefreshAccessToken()
            req.setValue("Bearer \(refreshed)", forHTTPHeaderField: "Authorization")
            let (_, retryResp) = try await urlSession.data(for: req)
            guard let retryHttp = retryResp as? HTTPURLResponse,
                  (200..<300).contains(retryHttp.statusCode),
                  let loc = retryHttp.value(forHTTPHeaderField: "Location"),
                  let locURL = URL(string: loc) else {
                throw VeloError.uploadInterrupted(bytesUploaded: 0)
            }
            return locURL
        }
        if http.statusCode == 403 {
            throw VeloError.providerRateLimited(retryAfterSeconds: nil)
        }
        guard (200..<300).contains(http.statusCode),
              let location = http.value(forHTTPHeaderField: "Location"),
              let sessionURL = URL(string: location) else {
            throw VeloError.remoteFolderUnavailable(reason: "Drive did not return a resumable session URI (HTTP \(http.statusCode)).")
        }
        return sessionURL
    }

    private func queryResumableOffset(sessionURL: URL, totalBytes: Int64) async throws -> SessionProbeResult {
        let token = try await authService.validAccessToken()
        var req = URLRequest(url: sessionURL)
        req.httpMethod = "PUT"
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        req.setValue("0", forHTTPHeaderField: "Content-Length")
        req.setValue("bytes */\(totalBytes)", forHTTPHeaderField: "Content-Range")

        let (data, response) = try await urlSession.data(for: req)
        guard let http = response as? HTTPURLResponse else {
            throw VeloError.offline
        }

        switch http.statusCode {
        case 200, 201:
            return .completed(try Self.decodeDriveFileMetadata(from: data))
        case 308:
            if let rangeHeader = http.value(forHTTPHeaderField: "Range"),
               let upper = Self.parseUpperByteFromRangeHeader(rangeHeader) {
                return .incomplete(nextByteOffset: upper + 1)
            }
            return .incomplete(nextByteOffset: 0)
        case 404, 410:
            return .expired
        default:
            throw VeloError.uploadInterrupted(bytesUploaded: 0)
        }
    }

    private func sendChunk(
        sessionURL: URL,
        chunkData: Data,
        contentRange: String
    ) async throws -> ChunkSendOutcome {
        let token = try await authService.validAccessToken()
        var req = URLRequest(url: sessionURL)
        req.httpMethod = "PUT"
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        req.setValue("video/mp4", forHTTPHeaderField: "Content-Type")
        req.setValue(String(chunkData.count), forHTTPHeaderField: "Content-Length")
        req.setValue(contentRange, forHTTPHeaderField: "Content-Range")

        let (data, response) = try await urlSession.upload(for: req, from: chunkData)
        guard let http = response as? HTTPURLResponse else {
            throw VeloError.offline
        }

        switch http.statusCode {
        case 200, 201:
            return .uploadCompleted(try Self.decodeDriveFileMetadata(from: data))
        case 308:
            let upper = http.value(forHTTPHeaderField: "Range").flatMap(Self.parseUpperByteFromRangeHeader) ?? 0
            return .chunkAccepted(upperCommittedByte: upper)
        case 401:
            _ = try await authService.forceRefreshAccessToken()
            throw VeloError.providerRateLimited(retryAfterSeconds: 1)
        case 404, 410:
            throw VeloError.uploadSessionExpired
        case 429, 500, 502, 503, 504:
            let retryAfter = http.value(forHTTPHeaderField: "Retry-After").flatMap(Int.init)
            throw VeloError.providerRateLimited(retryAfterSeconds: retryAfter)
        case 403:
            let bodyStr = String(data: data, encoding: .utf8) ?? ""
            if bodyStr.contains("storageQuotaExceeded") {
                throw VeloError.storageQuotaExceeded
            }
            throw VeloError.providerRateLimited(retryAfterSeconds: 5)
        default:
            throw VeloError.uploadInterrupted(bytesUploaded: 0)
        }
    }

    private func findExistingFileByRecordingID(recordingID: UUID) async throws -> RemoteFileMetadata? {
        let query = "trashed = false and appProperties has { key='veloRecordingID' and value='\(recordingID.uuidString)' }"
        var comps = URLComponents(string: "https://www.googleapis.com/drive/v3/files")!
        comps.queryItems = [
            URLQueryItem(name: "q", value: query),
            URLQueryItem(name: "fields", value: "files(id,name,mimeType,size,trashed,shared,resourceKey,webViewLink,videoMediaMetadata)"),
            URLQueryItem(name: "pageSize", value: "1")
        ]
        let data = try await authorizedRequest(url: comps.url!, method: "GET")
        struct FileList: Decodable { let files: [RawDriveFile] }
        let list = try JSONDecoder().decode(FileList.self, from: data)
        return list.files.first?.toDomain()
    }

    private func authorizedRequest(url: URL, method: String, jsonBody: Data? = nil) async throws -> Data {
        var token = try await authService.validAccessToken()
        var attempt = 0

        while true {
            attempt += 1
            var req = URLRequest(url: url)
            req.httpMethod = method
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            if let jsonBody {
                req.setValue("application/json; charset=UTF-8", forHTTPHeaderField: "Content-Type")
                req.httpBody = jsonBody
            }

            let (data, response): (Data, URLResponse)
            do {
                (data, response) = try await urlSession.data(for: req)
            } catch {
                throw VeloError.offline
            }

            guard let http = response as? HTTPURLResponse else {
                throw VeloError.offline
            }

            if (200..<300).contains(http.statusCode) {
                return data
            }
            if http.statusCode == 401 && attempt == 1 {
                token = try await authService.forceRefreshAccessToken()
                continue
            }
            if http.statusCode == 404 {
                throw VeloError.remoteFileDeleted(providerFileID: url.lastPathComponent)
            }
            if (http.statusCode == 429 || (500...599).contains(http.statusCode)) && attempt < retryPolicy.maxAttempts {
                let wait = retryPolicy.delaySeconds(forAttempt: attempt)
                try await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
                continue
            }
            if http.statusCode == 403 {
                let text = String(data: data, encoding: .utf8) ?? ""
                if text.contains("storageQuotaExceeded") {
                    throw VeloError.storageQuotaExceeded
                }
                throw VeloError.providerRateLimited(retryAfterSeconds: nil)
            }
            throw VeloError.backendUnavailable(reason: "Google Drive API returned HTTP \(http.statusCode).")
        }
    }

    private struct RawDriveFile: Decodable {
        struct VideoMeta: Decodable {
            let width: Int?
            let height: Int?
            let durationMillis: String?
        }
        let id: String
        let name: String?
        let mimeType: String?
        let size: String?
        let trashed: Bool?
        let shared: Bool?
        let resourceKey: String?
        let webViewLink: String?
        let videoMediaMetadata: VideoMeta?

        func toDomain() -> RemoteFileMetadata {
            RemoteFileMetadata(
                fileID: id,
                name: name ?? "Recording.mp4",
                mimeType: mimeType ?? "video/mp4",
                sizeBytes: size.flatMap(Int64.init) ?? 0,
                resourceKey: resourceKey,
                webViewLink: webViewLink.flatMap(URL.init(string:)),
                isTrashed: trashed ?? false,
                isVideoProcessed: videoMediaMetadata?.width != nil,
                shared: shared ?? false
            )
        }
    }

    private static func decodeDriveFileMetadata(from data: Data) throws -> RemoteFileMetadata {
        try JSONDecoder().decode(RawDriveFile.self, from: data).toDomain()
    }

    public static func parseUpperByteFromRangeHeader(_ header: String) -> Int64? {
        // Example: "bytes=0-8388607"
        let cleaned = header.replacingOccurrences(of: "bytes=", with: "").trimmingCharacters(in: .whitespaces)
        guard let upperPart = cleaned.split(separator: "-").last else { return nil }
        return Int64(upperPart)
    }

    private static func isTransientUploadError(_ error: VeloError) -> Bool {
        switch error {
        case .offline, .providerRateLimited, .uploadInterrupted:
            return true
        default:
            return false
        }
    }
}
