import Foundation
import Network
#if canImport(VeloDomain)
import VeloDomain
#endif
#if canImport(VeloPersistence)
import VeloPersistence
#endif

/// Durable offline-first Upload & Sharing Queue Coordinator (Sections 12.3, 12.5, 17, 23).
/// - Monitors network reachability via `NWPathMonitor` and auto-resumes waiting uploads when online
/// - Enforces the per-day upload soft limit (`700 GiB`) before uploading
/// - Never reports "Link ready" until remote upload, sharing permissions, and branded URL publication all succeed
public actor UploadQueueCoordinator {
    private let recordingRepo: RecordingRepository
    private let queueRepo: UploadQueueRepository
    private let preferencesStore: PreferencesStore
    private let googleDriveProvider: StorageProvider
    private let sharingClient: SharingAPIClient
    private let credentialStore: CredentialStoreProtocol
    private let pathMonitor = NWPathMonitor()
    private let monitorQueue = DispatchQueue(label: "com.velo.network.monitor")

    private var isNetworkReachable: Bool = true
    private var activeTasks: [UUID: Task<Void, Never>] = [:]
    private var onRecordingUpdated: (@Sendable (Recording, UploadProgressSnapshot?) -> Void)?
    private var onShareCompleted: (@Sendable (Recording) -> Void)?

    public init(
        recordingRepo: RecordingRepository,
        queueRepo: UploadQueueRepository,
        preferencesStore: PreferencesStore,
        googleDriveProvider: StorageProvider,
        sharingClient: SharingAPIClient,
        credentialStore: CredentialStoreProtocol
    ) {
        self.recordingRepo = recordingRepo
        self.queueRepo = queueRepo
        self.preferencesStore = preferencesStore
        self.googleDriveProvider = googleDriveProvider
        self.sharingClient = sharingClient
        self.credentialStore = credentialStore
    }

    public func configureCallbacks(
        onRecordingUpdated: @escaping @Sendable (Recording, UploadProgressSnapshot?) -> Void,
        onShareCompleted: @escaping @Sendable (Recording) -> Void
    ) {
        self.onRecordingUpdated = onRecordingUpdated
        self.onShareCompleted = onShareCompleted
    }

    public func startMonitoringAndRecoverQueue() async {
        pathMonitor.pathUpdateHandler = { [weak self] path in
            let online = (path.status == .satisfied)
            Task {
                await self?.handleNetworkChange(isOnline: online)
            }
        }
        pathMonitor.start(queue: monitorQueue)

        _ = try? await recordingRepo.recoverInterruptedStatesOnLaunch()
        await resumeEligibleJobs()
    }

    public func currentNetworkStatus() -> Bool {
        isNetworkReachable
    }

    private func handleNetworkChange(isOnline: Bool) async {
        let wasOffline = !isNetworkReachable
        isNetworkReachable = isOnline
        if isOnline && wasOffline {
            await resumeEligibleJobs()
        }
    }

    public func enqueueUpload(recordingID: UUID) async throws {
        guard var recording = try await recordingRepo.fetch(id: recordingID) else { return }
        guard let localPath = recording.localFilePath, FileManager.default.fileExists(atPath: localPath) else {
            throw VeloError.recordingFinalizationFailed(reason: "Local video file no longer exists on disk.")
        }

        recording.storageProvider = .googleDrive
        recording.uploadState = isNetworkReachable ? .queued : .waitingForNetwork(resumeOffset: 0)
        recording.lastErrorMessage = nil
        try await recordingRepo.upsert(recording)

        let job = PersistedUploadJob(
            recordingID: recording.id,
            provider: .googleDrive,
            destinationFolderID: recording.providerFolderID,
            sessionKeychainKey: "velo.upload.session.\(recording.id.uuidString)",
            bytesUploaded: 0,
            totalBytes: recording.fileSizeBytes,
            attemptCount: 0,
            state: recording.uploadState
        )
        try await queueRepo.upsertJob(job)
        onRecordingUpdated?(recording, nil)

        if isNetworkReachable {
            spawnWorkerIfNeeded(for: recordingID)
        }
    }

    public func cancelUpload(recordingID: UUID) async {
        activeTasks[recordingID]?.cancel()
        activeTasks[recordingID] = nil
        await googleDriveProvider.cancelUpload(recordingID: recordingID)
        let sessionKey = "velo.upload.session.\(recordingID.uuidString)"
        try? credentialStore.deleteSecret(forKey: sessionKey)
        try? await queueRepo.removeJob(recordingID: recordingID)

        if var rec = try? await recordingRepo.fetch(id: recordingID) {
            rec.uploadState = .localOnly
            try? await recordingRepo.upsert(rec)
            onRecordingUpdated?(rec, nil)
        }
    }

    public func resumeEligibleJobs() async {
        guard let jobs = try? await queueRepo.fetchAllJobs() else { return }
        for job in jobs {
            switch job.state {
            case .queued, .preparingUpload, .uploading, .waitingForNetwork:
                if isNetworkReachable {
                    spawnWorkerIfNeeded(for: job.recordingID)
                }
            default:
                break
            }
        }
    }

    /// Resumes jobs that paused in `.waitingForAuthentication` after an OAuth Testing token expired and the user reconnected.
    public func resumeAuthenticationBlockedJobs() async {
        guard let jobs = try? await queueRepo.fetchAllJobs() else { return }
        for var job in jobs {
            if case .waitingForAuthentication = job.state {
                job.state = .queued
                try? await queueRepo.upsertJob(job)
                if var rec = try? await recordingRepo.fetch(id: job.recordingID) {
                    rec.uploadState = .queued
                    rec.lastErrorMessage = nil
                    try? await recordingRepo.upsert(rec)
                    onRecordingUpdated?(rec, nil)
                }
                if isNetworkReachable {
                    spawnWorkerIfNeeded(for: job.recordingID)
                }
            }
        }
        await resumeEligibleJobs()
    }

    private func spawnWorkerIfNeeded(for recordingID: UUID) {
        guard activeTasks[recordingID] == nil else { return }
        activeTasks[recordingID] = Task { [weak self] in
            guard let self else { return }
            await self.executeUploadAndSharePipeline(recordingID: recordingID)
            await self.clearFinishedTask(recordingID: recordingID)
        }
    }

    private func clearFinishedTask(recordingID: UUID) {
        activeTasks[recordingID] = nil
    }

    private func executeUploadAndSharePipeline(recordingID: UUID) async {
        guard var recording = try? await recordingRepo.fetch(id: recordingID),
              let localPath = recording.localFilePath else {
            return
        }
        let localURL = URL(fileURLWithPath: localPath)
        let sessionKey = "velo.upload.session.\(recordingID.uuidString)"
        let prefs = (try? await preferencesStore.load()) ?? AppPreferences()

        do {
            // Cost & quota protection: check daily upload soft ceiling
            let usedToday = try await queueRepo.uploadedBytesToday()
            if usedToday + recording.fileSizeBytes > ProductIdentity.default.dailyUploadSoftLimitBytes {
                throw VeloError.dailyUploadLimitReached(limitBytes: ProductIdentity.default.dailyUploadSoftLimitBytes)
            }

            // Step 1: PreparingUpload & Ensure Dedicated Folder
            recording.uploadState = .preparingUpload
            try await recordingRepo.upsert(recording)
            onRecordingUpdated?(recording, nil)

            try await googleDriveProvider.refreshAuthorizationIfNeeded()
            let (folderID, folderName) = try await googleDriveProvider.ensureDestinationFolder(
                preferredFolderID: prefs.dedicatedGoogleFolderID ?? recording.providerFolderID,
                preferredName: prefs.dedicatedGoogleFolderName
            )
            recording.providerFolderID = folderID
            if prefs.dedicatedGoogleFolderID != folderID {
                var updatedPrefs = prefs
                updatedPrefs.dedicatedGoogleFolderID = folderID
                updatedPrefs.dedicatedGoogleFolderName = folderName
                try? await preferencesStore.save(updatedPrefs)
            }

            // Step 2: Direct Resumable Upload to Google Drive
            let updateCallback = self.onRecordingUpdated
            let snapshotRec = recording
            let remoteMeta = try await googleDriveProvider.uploadRecording(
                recordingID: recordingID,
                localFileURL: localURL,
                remoteTitle: recording.title,
                destinationFolderID: folderID,
                existingProviderFileIDForReplacement: recording.version > 1 ? recording.providerFileID : nil,
                resumableSessionKeychainKey: sessionKey,
                onProgress: { progress in
                    var progRec = snapshotRec
                    progRec.uploadState = .uploading(bytesSent: progress.bytesSent, totalBytes: progress.totalBytes)
                    updateCallback?(progRec, progress)
                }
            )

            _ = try? await queueRepo.recordUploadedBytesToday(recording.fileSizeBytes)

            recording.providerFileID = remoteMeta.fileID
            recording.providerResourceKey = remoteMeta.resourceKey
            recording.providerWebViewURL = remoteMeta.webViewLink?.absoluteString
            recording.uploadState = .uploaded(providerFileID: remoteMeta.fileID)
            try await recordingRepo.upsert(recording)
            onRecordingUpdated?(recording, nil)

            // Step 3: Apply & Verify Sharing Permissions
            recording.uploadState = .applyingPermissions(providerFileID: remoteMeta.fileID)
            try await recordingRepo.upsert(recording)
            onRecordingUpdated?(recording, nil)

            let verifiedMeta = try await googleDriveProvider.applySharingPermissions(
                fileID: remoteMeta.fileID,
                visibility: recording.sharingVisibility,
                allowedEmails: []
            )
            recording.providerResourceKey = verifiedMeta.resourceKey
            recording.providerWebViewURL = verifiedMeta.webViewLink?.absoluteString

            // Step 4: Publish Branded Share Metadata Record (if Backend reachable; degrades cleanly if local backend isn't running)
            recording.uploadState = .publishingLink(providerFileID: remoteMeta.fileID)
            try await recordingRepo.upsert(recording)
            onRecordingUpdated?(recording, nil)

            let playbackDesc = googleDriveProvider.resolvePlaybackDescriptor(fileMetadata: verifiedMeta)
            let published = try await sharingClient.publishOrUpdateShare(
                recording: recording,
                playbackDescriptor: playbackDesc,
                rotatePublicID: false
            )

            recording.backendRecordingID = published.backendRecordingID
            recording.publicShareID = published.publicID
            recording.brandedShareURL = published.brandedURL
            recording.sharingStatus = playbackDesc.isProcessingOnProvider ? .processingOnProvider : .active
            recording.uploadState = .shared(publicShareID: published.publicID, shareURL: published.brandedURL)
            recording.lastErrorMessage = nil
            try await recordingRepo.upsert(recording)
            try await queueRepo.removeJob(recordingID: recordingID)

            onRecordingUpdated?(recording, nil)
            onShareCompleted?(recording)

        } catch is CancellationError {
            return
        } catch let veloErr as VeloError {
            await recordUploadFailure(recording: &recording, error: veloErr, sessionKey: sessionKey)
        } catch {
            await recordUploadFailure(
                recording: &recording,
                error: .uploadInterrupted(bytesUploaded: 0),
                sessionKey: sessionKey
            )
        }
    }

    private func recordUploadFailure(recording: inout Recording, error: VeloError, sessionKey: String) async {
        switch error {
        case .offline:
            recording.uploadState = .waitingForNetwork(resumeOffset: 0)
        case .credentialsExpired, .oauthTestingTokenExpired, .credentialsRevoked, .oauthClientNotConfigured:
            recording.uploadState = .waitingForAuthentication(resumeOffset: 0)
        default:
            recording.uploadState = .failed(message: error.localizedDescription, isResumable: true)
        }
        recording.lastErrorMessage = error.localizedDescription
        try? await recordingRepo.upsert(recording)

        let job = PersistedUploadJob(
            recordingID: recording.id,
            provider: .googleDrive,
            destinationFolderID: recording.providerFolderID,
            sessionKeychainKey: sessionKey,
            bytesUploaded: 0,
            totalBytes: recording.fileSizeBytes,
            attemptCount: 1,
            state: recording.uploadState
        )
        try? await queueRepo.upsertJob(job)
        onRecordingUpdated?(recording, nil)
    }
}
