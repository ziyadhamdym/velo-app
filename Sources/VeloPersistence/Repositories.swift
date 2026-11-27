import Foundation
#if canImport(VeloDomain)
import VeloDomain
#endif

public struct PersistedUploadJob: Sendable, Codable, Equatable {
    public var recordingID: UUID
    public var provider: StorageProviderKind
    public var destinationFolderID: String?
    /// Keychain lookup key holding any active Google Drive resumable upload session URI (never stored in SQLite).
    public var sessionKeychainKey: String
    public var bytesUploaded: Int64
    public var totalBytes: Int64
    public var attemptCount: Int
    public var state: UploadLifecycleState
    public var updatedAt: Date

    public init(
        recordingID: UUID,
        provider: StorageProviderKind,
        destinationFolderID: String? = nil,
        sessionKeychainKey: String,
        bytesUploaded: Int64 = 0,
        totalBytes: Int64,
        attemptCount: Int = 0,
        state: UploadLifecycleState = .queued,
        updatedAt: Date = Date()
    ) {
        self.recordingID = recordingID
        self.provider = provider
        self.destinationFolderID = destinationFolderID
        self.sessionKeychainKey = sessionKeychainKey
        self.bytesUploaded = bytesUploaded
        self.totalBytes = totalBytes
        self.attemptCount = attemptCount
        self.state = state
        self.updatedAt = updatedAt
    }
}

public actor RecordingRepository {
    private let database: SQLiteDatabase
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder

    public init(database: SQLiteDatabase) {
        self.database = database
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .millisecondsSince1970
        self.encoder = enc
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .millisecondsSince1970
        self.decoder = dec
    }

    public func upsert(_ recording: Recording) async throws {
        var updated = recording
        updated.updatedAt = Date()
        let payload = try encoder.encode(updated)
        try await database.execute(
            """
            INSERT INTO recordings (id, title, created_at, updated_at, payload_json)
            VALUES (?, ?, ?, ?, ?)
            ON CONFLICT(id) DO UPDATE SET
                title = excluded.title,
                updated_at = excluded.updated_at,
                payload_json = excluded.payload_json;
            """,
            bindings: [
                .text(updated.id.uuidString),
                .text(updated.title),
                .real(updated.createdAt.timeIntervalSince1970),
                .real(updated.updatedAt.timeIntervalSince1970),
                .blob(payload)
            ]
        )
    }

    public func fetchAll() async throws -> [Recording] {
        let rows = try await database.query("SELECT payload_json FROM recordings ORDER BY created_at DESC;")
        return try rows.compactMap { row in
            guard case .blob(let data) = row["payload_json"] else { return nil }
            return try decoder.decode(Recording.self, from: data)
        }
    }

    public func fetch(id: UUID) async throws -> Recording? {
        let rows = try await database.query(
            "SELECT payload_json FROM recordings WHERE id = ? LIMIT 1;",
            bindings: [.text(id.uuidString)]
        )
        guard let first = rows.first, case .blob(let data) = first["payload_json"] else {
            return nil
        }
        return try decoder.decode(Recording.self, from: data)
    }

    public func deleteRecord(id: UUID) async throws {
        try await database.execute(
            "DELETE FROM recordings WHERE id = ?;",
            bindings: [.text(id.uuidString)]
        )
    }

    /// Normalizes any transient upload states left over from an abrupt process crash or restart.
    public func recoverInterruptedStatesOnLaunch() async throws -> [Recording] {
        let all = try await fetchAll()
        var recovered: [Recording] = []
        recovered.reserveCapacity(all.count)
        for var rec in all {
            let normalized = rec.uploadState.normalizedForAppRestart()
            if normalized != rec.uploadState {
                rec.uploadState = normalized
                try await upsert(rec)
            }
            recovered.append(rec)
        }
        return recovered
    }

    public func searchAndFilter(
        query: String,
        filter: RecordingFilterScope,
        sort: RecordingSortOrder
    ) async throws -> [Recording] {
        let all = try await fetchAll()
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        let filtered = all.filter { rec in
            let matchesQuery: Bool
            if trimmed.isEmpty {
                matchesQuery = true
            } else {
                let inTitle = rec.title.lowercased().contains(trimmed)
                let inTranscript = rec.aiInsights?.transcriptFullText.lowercased().contains(trimmed) ?? false
                let inSummary = rec.aiInsights?.summary.lowercased().contains(trimmed) ?? false
                matchesQuery = inTitle || inTranscript || inSummary
            }
            guard matchesQuery else { return false }

            switch filter {
            case .all:
                return true
            case .sharedOnly:
                return rec.sharingStatus == .active && rec.brandedShareURL != nil
            case .cloudUploaded:
                return rec.hasCloudCopy
            case .localOnly:
                return !rec.hasCloudCopy
            case .pendingUploads:
                return rec.uploadState.isPendingOrActive
            case .attentionNeeded:
                if case .failed = rec.uploadState { return true }
                return rec.sharingStatus == .remoteDeleted
            }
        }

        return filtered.sorted { lhs, rhs in
            switch sort {
            case .newestFirst:
                return lhs.createdAt > rhs.createdAt
            case .oldestFirst:
                return lhs.createdAt < rhs.createdAt
            case .longestDuration:
                return lhs.durationSeconds > rhs.durationSeconds
            case .largestSize:
                return lhs.fileSizeBytes > rhs.fileSizeBytes
            case .alphabetical:
                return lhs.title.localizedCaseInsensitiveCompare(rhs.title) == .orderedAscending
            }
        }
    }
}

public actor UploadQueueRepository {
    private let database: SQLiteDatabase
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    public init(database: SQLiteDatabase) {
        self.database = database
    }

    public func upsertJob(_ job: PersistedUploadJob) async throws {
        let stateData = try encoder.encode(job.state)
        try await database.execute(
            """
            INSERT INTO upload_queue_jobs (
                recording_id, provider, destination_folder_id, session_keychain_key,
                bytes_uploaded, total_bytes, attempt_count, state_json, updated_at
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(recording_id) DO UPDATE SET
                provider = excluded.provider,
                destination_folder_id = excluded.destination_folder_id,
                session_keychain_key = excluded.session_keychain_key,
                bytes_uploaded = excluded.bytes_uploaded,
                total_bytes = excluded.total_bytes,
                attempt_count = excluded.attempt_count,
                state_json = excluded.state_json,
                updated_at = excluded.updated_at;
            """,
            bindings: [
                .text(job.recordingID.uuidString),
                .text(job.provider.rawValue),
                job.destinationFolderID.map { .text($0) } ?? .null,
                .text(job.sessionKeychainKey),
                .integer(job.bytesUploaded),
                .integer(job.totalBytes),
                .integer(Int64(job.attemptCount)),
                .blob(stateData),
                .real(job.updatedAt.timeIntervalSince1970)
            ]
        )
    }

    public func fetchAllJobs() async throws -> [PersistedUploadJob] {
        let rows = try await database.query("SELECT * FROM upload_queue_jobs ORDER BY updated_at ASC;")
        return try rows.compactMap { row in
            guard case .text(let recIDStr) = row["recording_id"],
                  let recID = UUID(uuidString: recIDStr),
                  case .text(let provStr) = row["provider"],
                  let provider = StorageProviderKind(rawValue: provStr),
                  case .text(let sessionKey) = row["session_keychain_key"],
                  case .integer(let bytesUploaded) = row["bytes_uploaded"],
                  case .integer(let totalBytes) = row["total_bytes"],
                  case .integer(let attempts) = row["attempt_count"],
                  case .blob(let stateData) = row["state_json"],
                  case .real(let updatedTs) = row["updated_at"] else {
                return nil
            }
            let folderID: String?
            if case .text(let fid) = row["destination_folder_id"] {
                folderID = fid
            } else {
                folderID = nil
            }
            let state = try decoder.decode(UploadLifecycleState.self, from: stateData)
            return PersistedUploadJob(
                recordingID: recID,
                provider: provider,
                destinationFolderID: folderID,
                sessionKeychainKey: sessionKey,
                bytesUploaded: bytesUploaded,
                totalBytes: totalBytes,
                attemptCount: Int(attempts),
                state: state,
                updatedAt: Date(timeIntervalSince1970: updatedTs)
            )
        }
    }

    public func removeJob(recordingID: UUID) async throws {
        try await database.execute(
            "DELETE FROM upload_queue_jobs WHERE recording_id = ?;",
            bindings: [.text(recordingID.uuidString)]
        )
    }

    public func recordUploadedBytesToday(_ deltaBytes: Int64) async throws -> Int64 {
        let bucket = Self.currentDayBucket()
        try await database.execute(
            """
            INSERT INTO daily_upload_ledger (day_bucket, bytes_uploaded)
            VALUES (?, ?)
            ON CONFLICT(day_bucket) DO UPDATE SET
                bytes_uploaded = bytes_uploaded + excluded.bytes_uploaded;
            """,
            bindings: [.text(bucket), .integer(max(0, deltaBytes))]
        )
        return try await uploadedBytesToday()
    }

    public func uploadedBytesToday() async throws -> Int64 {
        let bucket = Self.currentDayBucket()
        let rows = try await database.query(
            "SELECT bytes_uploaded FROM daily_upload_ledger WHERE day_bucket = ? LIMIT 1;",
            bindings: [.text(bucket)]
        )
        if let first = rows.first, case .integer(let total) = first["bytes_uploaded"] {
            return total
        }
        return 0
    }

    private static func currentDayBucket() -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withFullDate]
        return formatter.string(from: Date())
    }
}

public struct AppPreferences: Sendable, Codable, Equatable {
    public var hasCompletedOnboarding: Bool
    public var launchAtLogin: Bool
    public var showMenuBarIcon: Bool
    public var defaultTitleFormat: String
    public var showUploadNotifications: Bool
    public var appearanceMode: String // "system", "light", "dark"
    public var lastRecordingConfig: RecordingConfiguration
    public var dedicatedGoogleFolderID: String?
    public var dedicatedGoogleFolderName: String
    public var keepLocalCopyAfterUpload: Bool
    public var automaticallyCopyShareLink: Bool
    public var automaticSharingAfterConsent: Bool
    public var apiBaseURLString: String
    public var shareBaseURLString: String
    public var enableLocalAI: Bool
    public var preferredTranscriptionLocale: String // "en-US", "ar-SA"
    public var rollingBufferDuration: RollingBufferDuration
    public var shortcutStartStop: String
    public var shortcutPauseResume: String
    public var shortcutToggleHUD: String
    public var shortcutCopyLatestLink: String

    public init(
        hasCompletedOnboarding: Bool = false,
        launchAtLogin: Bool = false,
        showMenuBarIcon: Bool = true,
        defaultTitleFormat: String = "Record {n}",
        showUploadNotifications: Bool = true,
        appearanceMode: String = "system",
        lastRecordingConfig: RecordingConfiguration = RecordingConfiguration(),
        dedicatedGoogleFolderID: String? = nil,
        dedicatedGoogleFolderName: String = ProductIdentity.default.dedicatedCloudFolderName,
        keepLocalCopyAfterUpload: Bool = true,
        automaticallyCopyShareLink: Bool = true,
        automaticSharingAfterConsent: Bool = true,
        apiBaseURLString: String = ProductIdentity.default.defaultAPIBaseURL.absoluteString,
        shareBaseURLString: String = ProductIdentity.default.defaultShareBaseURL.absoluteString,
        enableLocalAI: Bool = false,
        preferredTranscriptionLocale: String = "en-US",
        rollingBufferDuration: RollingBufferDuration = .disabled,
        shortcutStartStop: String = "⌘⇧R",
        shortcutPauseResume: String = "⌘⇧P",
        shortcutToggleHUD: String = "⌘⇧K",
        shortcutCopyLatestLink: String = "⌘⇧L"
    ) {
        self.hasCompletedOnboarding = hasCompletedOnboarding
        self.launchAtLogin = launchAtLogin
        self.showMenuBarIcon = showMenuBarIcon
        self.defaultTitleFormat = defaultTitleFormat
        self.showUploadNotifications = showUploadNotifications
        self.appearanceMode = appearanceMode
        self.lastRecordingConfig = lastRecordingConfig
        self.dedicatedGoogleFolderID = dedicatedGoogleFolderID
        self.dedicatedGoogleFolderName = dedicatedGoogleFolderName
        self.keepLocalCopyAfterUpload = keepLocalCopyAfterUpload
        self.automaticallyCopyShareLink = automaticallyCopyShareLink
        self.automaticSharingAfterConsent = automaticSharingAfterConsent
        self.apiBaseURLString = apiBaseURLString
        self.shareBaseURLString = shareBaseURLString
        self.enableLocalAI = enableLocalAI
        self.preferredTranscriptionLocale = preferredTranscriptionLocale
        self.rollingBufferDuration = rollingBufferDuration
        self.shortcutStartStop = shortcutStartStop
        self.shortcutPauseResume = shortcutPauseResume
        self.shortcutToggleHUD = shortcutToggleHUD
        self.shortcutCopyLatestLink = shortcutCopyLatestLink
    }
}

public actor PreferencesStore {
    private let database: SQLiteDatabase
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()
    private let primaryKey = "velo.preferences.v1"

    public init(database: SQLiteDatabase) {
        self.database = database
    }

    public func load() async throws -> AppPreferences {
        let rows = try await database.query(
            "SELECT value_json FROM app_preferences WHERE pref_key = ? LIMIT 1;",
            bindings: [.text(primaryKey)]
        )
        guard let first = rows.first, case .blob(let data) = first["value_json"] else {
            return AppPreferences()
        }
        return (try? decoder.decode(AppPreferences.self, from: data)) ?? AppPreferences()
    }

    public func save(_ preferences: AppPreferences) async throws {
        let data = try encoder.encode(preferences)
        try await database.execute(
            """
            INSERT INTO app_preferences (pref_key, value_json, updated_at)
            VALUES (?, ?, ?)
            ON CONFLICT(pref_key) DO UPDATE SET
                value_json = excluded.value_json,
                updated_at = excluded.updated_at;
            """,
            bindings: [.text(primaryKey), .blob(data), .real(Date().timeIntervalSince1970)]
        )
    }
}
