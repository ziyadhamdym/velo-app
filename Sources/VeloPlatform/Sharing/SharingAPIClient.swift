import Foundation
import Security
#if canImport(VeloDomain)
import VeloDomain
#endif

public struct PublishedShareResponse: Sendable, Codable, Equatable {
    public var backendRecordingID: String
    public var publicID: String
    public var brandedURL: String
    public var version: Int
    public var status: String
}

/// Automatically starts and supervises the local zero-video-bandwidth Velo `/v1` companion service
/// whenever `apiBaseURL` points to localhost (`127.0.0.1` / `localhost`) and isn't already running,
/// so branded Velo share links work out-of-the-box without requiring manual terminal setup.
public actor CompanionServerManager {
    public static let shared = CompanionServerManager()
    private var launchedProcess: Process?
    private var isStarting = false

    private init() {}

    public func ensureRunningIfLocal(apiBaseURL: URL) async {
        guard let host = apiBaseURL.host?.lowercased(),
              host == "127.0.0.1" || host == "localhost" else {
            return
        }
        if await isHealthy(apiBaseURL: apiBaseURL) {
            return
        }
        guard !isStarting else { return }
        isStarting = true
        defer { isStarting = false }

        guard let serverScriptURL = Self.locateBackendServerScript(),
              let nodeExecutableURL = Self.locateNodeExecutable() else {
            return
        }

        let port = apiBaseURL.port ?? 8787
        let proc = Process()
        proc.executableURL = nodeExecutableURL
        proc.arguments = [serverScriptURL.path]
        var env = ProcessInfo.processInfo.environment
        env["VELO_PORT"] = String(port)
        env["VELO_HOST"] = "127.0.0.1"
        proc.environment = env
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice

        do {
            try proc.run()
            self.launchedProcess = proc
            for _ in 0..<16 {
                try? await Task.sleep(nanoseconds: 125_000_000)
                if await isHealthy(apiBaseURL: apiBaseURL) {
                    break
                }
            }
        } catch {
            // Non-fatal: SharingAPIClient will surface backendUnavailable if unreachable
        }
    }

    public func stopIfManaged() {
        if let proc = launchedProcess, proc.isRunning {
            proc.terminate()
        }
        launchedProcess = nil
    }

    private func isHealthy(apiBaseURL: URL) async -> Bool {
        guard let healthURL = URL(string: "/v1/health", relativeTo: apiBaseURL)?.absoluteURL else {
            return false
        }
        var req = URLRequest(url: healthURL)
        req.timeoutInterval = 0.7
        do {
            let (_, resp) = try await URLSession.shared.data(for: req)
            return (resp as? HTTPURLResponse)?.statusCode == 200
        } catch {
            return false
        }
    }

    private static func locateBackendServerScript() -> URL? {
        let fm = FileManager.default
        // 1. Compile-time project root resolution (`Sources/VeloPlatform/Sharing/SharingAPIClient.swift` -> `../../../..`)
        let compileSourceURL = URL(fileURLWithPath: #filePath)
        let repoRootURL = compileSourceURL
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let candidates: [URL] = [
            repoRootURL.appendingPathComponent("Backend/src/server.mjs"),
            URL(fileURLWithPath: fm.currentDirectoryPath).appendingPathComponent("Backend/src/server.mjs"),
            Bundle.main.resourceURL?.appendingPathComponent("Backend/src/server.mjs")
        ].compactMap { $0 }

        return candidates.first { fm.fileExists(atPath: $0.path) }
    }

    private static func locateNodeExecutable() -> URL? {
        let fm = FileManager.default
        let directPaths = [
            "/opt/homebrew/bin/node",
            "/usr/local/bin/node",
            "/usr/bin/node"
        ]
        if let found = directPaths.first(where: { fm.isExecutableFile(atPath: $0) }) {
            return URL(fileURLWithPath: found)
        }
        if let pathEnv = ProcessInfo.processInfo.environment["PATH"] {
            for dir in pathEnv.split(separator: ":") {
                let candidate = String(dir) + "/node"
                if fm.isExecutableFile(atPath: candidate) {
                    return URL(fileURLWithPath: candidate)
                }
            }
        }
        return nil
    }
}

/// Versioned `/v1` metadata & collaboration client (Sections 13, 21, 22, 23).
/// Hard-enforces:
/// - Maximum 64 KiB JSON request payload (rejects any accidental large/binary payload locally before network I/O)
/// - Never transmits OAuth access tokens, refresh tokens, upload session URIs, or video bytes
/// - Authenticates owner mutations using a locally generated Keychain-persisted owner bearer secret
public actor SharingAPIClient {
    private var apiBaseURL: URL
    private var shareBaseURL: URL
    private let credentialStore: CredentialStoreProtocol
    private let urlSession: URLSession
    private let autoStartLocalCompanion: Bool
    private let ownerTokenKeychainKey = "velo.backend.ownerToken.v1"
    private let maxPayloadBytes: Int

    public init(
        apiBaseURL: URL = ProductIdentity.default.defaultAPIBaseURL,
        shareBaseURL: URL = ProductIdentity.default.defaultShareBaseURL,
        credentialStore: CredentialStoreProtocol,
        urlSession: URLSession = .shared,
        maxPayloadBytes: Int = ProductIdentity.default.maxMetadataPayloadBytes
    ) {
        self.apiBaseURL = apiBaseURL
        self.shareBaseURL = shareBaseURL
        self.credentialStore = credentialStore
        self.urlSession = urlSession
        self.autoStartLocalCompanion = (urlSession === URLSession.shared)
        self.maxPayloadBytes = maxPayloadBytes
    }

    public func updateEndpoints(apiBaseURL: URL, shareBaseURL: URL) {
        self.apiBaseURL = apiBaseURL
        self.shareBaseURL = shareBaseURL
    }

    public func ensureOwnerToken() throws -> String {
        if let data = try credentialStore.loadSecret(forKey: ownerTokenKeychainKey),
           let existing = String(data: data, encoding: .utf8), !existing.isEmpty {
            return existing
        }
        let generated = "velo_own_\(PublicIDGenerator.generate(length: 28))"
        try credentialStore.saveSecret(Data(generated.utf8), forKey: ownerTokenKeychainKey)
        return generated
    }

    public func publishOrUpdateShare(
        recording: Recording,
        playbackDescriptor: PlaybackDescriptor,
        rotatePublicID: Bool = false
    ) async throws -> PublishedShareResponse {
        guard let providerFileID = recording.providerFileID, !providerFileID.isEmpty else {
            throw VeloError.validationFailed(field: "providerFileID", reason: "Recording has not been uploaded to cloud storage yet.")
        }

        // 1. Upsert recording metadata record (`POST /v1/recordings` or `PATCH /v1/recordings/:id`)
        let recordingPayload: [String: Any] = [
            "clientRecordingId": recording.id.uuidString,
            "title": recording.title,
            "providerType": recording.storageProvider.rawValue,
            "providerFileId": providerFileID,
            "providerResourceKey": recording.providerResourceKey as Any,
            "playbackMode": playbackDescriptor.mode.rawValue,
            "playbackUrl": playbackDescriptor.playbackURL.absoluteString,
            "fallbackWebViewUrl": playbackDescriptor.fallbackWebViewURL?.absoluteString as Any,
            "durationSeconds": recording.durationSeconds,
            "width": recording.width,
            "height": recording.height,
            "version": recording.version,
            "availabilityStatus": playbackDescriptor.isProcessingOnProvider ? "processing" : "ready"
        ]

        let recData = try await sendJSON(
            path: "/v1/recordings",
            method: "POST",
            idempotencyKey: "rec-\(recording.id.uuidString)-v\(recording.version)",
            dictionary: recordingPayload
        )
        struct UpsertedRec: Decodable { let id: String; let version: Int }
        let upserted = try JSONDecoder().decode(UpsertedRec.self, from: recData)

        // 2. Create or update branded share link (`POST /v1/recordings/:id/share`)
        let sharePayload: [String: Any] = [
            "visibility": recording.sharingVisibility.rawValue,
            "rotatePublicId": rotatePublicID,
            "preferredPublicId": rotatePublicID ? NSNull() : (recording.publicShareID as Any)
        ]
        let shareData = try await sendJSON(
            path: "/v1/recordings/\(upserted.id)/share",
            method: "POST",
            idempotencyKey: nil,
            dictionary: sharePayload
        )
        struct ShareResp: Decodable {
            let publicId: String
            let status: String
        }
        let shareDecoded = try JSONDecoder().decode(ShareResp.self, from: shareData)
        let hostHasBrand = (shareBaseURL.host ?? "").localizedCaseInsensitiveContains(ProductIdentity.default.urlScheme)
        let routePrefix = hostHasBrand ? "v" : ProductIdentity.default.urlScheme
        let brandedURL = shareBaseURL
            .appendingPathComponent(routePrefix)
            .appendingPathComponent(shareDecoded.publicId)
            .absoluteString

        return PublishedShareResponse(
            backendRecordingID: upserted.id,
            publicID: shareDecoded.publicId,
            brandedURL: brandedURL,
            version: upserted.version,
            status: shareDecoded.status
        )
    }

    public func disableShareLink(publicID: String) async throws {
        _ = try await sendRaw(path: "/v1/shares/\(publicID)", method: "DELETE", body: nil, contentType: nil)
    }

    public func updateRecordingTitle(backendRecordingID: String, title: String) async throws {
        _ = try await sendJSON(
            path: "/v1/recordings/\(backendRecordingID)",
            method: "PATCH",
            idempotencyKey: nil,
            dictionary: ["title": title]
        )
    }

    public func markRemoteRecordingDeleted(backendRecordingID: String) async throws {
        _ = try await sendRaw(path: "/v1/recordings/\(backendRecordingID)", method: "DELETE", body: nil, contentType: nil)
    }

    // MARK: - Collaboration Endpoints (Comments, Questions, Polls, Tasks)

    public func fetchComments(publicID: String) async throws -> [VideoComment] {
        let data = try await sendRaw(path: "/v1/shares/\(publicID)/comments", method: "GET", body: nil, contentType: nil)
        struct Wrapper: Decodable { let comments: [VideoComment] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(Wrapper.self, from: data).comments
    }

    public func postComment(
        publicID: String,
        body: String,
        authorName: String,
        timestampMs: Int64?,
        isManualTimestamp: Bool,
        spatialAnchor: SpatialAnnotationAnchor?,
        parentCommentID: String?,
        recordingVersion: Int
    ) async throws -> VideoComment {
        var payload: [String: Any] = [
            "body": body,
            "authorName": authorName,
            "recordingVersion": recordingVersion,
            "isManualTimestamp": isManualTimestamp
        ]
        if let timestampMs { payload["timestampMs"] = timestampMs }
        if let parentCommentID { payload["parentCommentId"] = parentCommentID }
        if let spatialAnchor {
            var anchorObj: [String: Any] = ["x": spatialAnchor.x, "y": spatialAnchor.y]
            if let w = spatialAnchor.width { anchorObj["width"] = w }
            if let h = spatialAnchor.height { anchorObj["height"] = h }
            payload["spatialCoordinates"] = anchorObj
        }
        let data = try await sendJSON(
            path: "/v1/shares/\(publicID)/comments",
            method: "POST",
            idempotencyKey: nil,
            dictionary: payload
        )
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(VideoComment.self, from: data)
    }

    public func fetchQuestions(publicID: String) async throws -> [InteractiveQuestion] {
        let data = try await sendRaw(path: "/v1/shares/\(publicID)/questions", method: "GET", body: nil, contentType: nil)
        struct Wrapper: Decodable { let questions: [InteractiveQuestion] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(Wrapper.self, from: data).questions
    }

    public func createQuestion(
        publicID: String,
        kind: InteractiveQuestionKind,
        title: String,
        details: String,
        timestampMs: Int64?,
        options: [String],
        isRequired: Bool
    ) async throws -> InteractiveQuestion {
        var payload: [String: Any] = [
            "questionType": kind.rawValue,
            "title": title,
            "description": details,
            "options": options,
            "isRequired": isRequired
        ]
        if let timestampMs { payload["timestampMs"] = timestampMs }
        let data = try await sendJSON(
            path: "/v1/shares/\(publicID)/questions",
            method: "POST",
            idempotencyKey: nil,
            dictionary: payload
        )
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(InteractiveQuestion.self, from: data)
    }

    public func fetchTasks(publicID: String) async throws -> [ActionTaskItem] {
        let data = try await sendRaw(path: "/v1/shares/\(publicID)/tasks", method: "GET", body: nil, contentType: nil)
        struct Wrapper: Decodable { let tasks: [ActionTaskItem] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(Wrapper.self, from: data).tasks
    }

    public func createTask(
        publicID: String,
        title: String,
        details: String,
        priority: TaskPriority,
        assignee: String?,
        timestampMs: Int64?,
        relatedCommentID: String?
    ) async throws -> ActionTaskItem {
        var payload: [String: Any] = [
            "title": title,
            "description": details,
            "priority": priority.rawValue
        ]
        if let assignee, !assignee.isEmpty { payload["assignee"] = assignee }
        if let timestampMs { payload["timestampMs"] = timestampMs }
        if let relatedCommentID { payload["relatedCommentId"] = relatedCommentID }

        let data = try await sendJSON(
            path: "/v1/shares/\(publicID)/tasks",
            method: "POST",
            idempotencyKey: nil,
            dictionary: payload
        )
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(ActionTaskItem.self, from: data)
    }

    public func updateTaskStatus(taskID: String, status: TaskStatus) async throws {
        _ = try await sendJSON(
            path: "/v1/tasks/\(taskID)",
            method: "PATCH",
            idempotencyKey: nil,
            dictionary: ["status": status.rawValue]
        )
    }

    // MARK: - Transport & Cost/Security Guards

    private func sendJSON(
        path: String,
        method: String,
        idempotencyKey: String?,
        dictionary: [String: Any]
    ) async throws -> Data {
        let sanitized = dictionary.compactMapValues { val -> Any? in
            if val is NSNull { return nil }
            return val
        }
        let body = try JSONSerialization.data(withJSONObject: sanitized)
        return try await sendRaw(
            path: path,
            method: method,
            body: body,
            contentType: "application/json; charset=UTF-8",
            idempotencyKey: idempotencyKey
        )
    }

    private func sendRaw(
        path: String,
        method: String,
        body: Data?,
        contentType: String?,
        idempotencyKey: String? = nil
    ) async throws -> Data {
        if let contentType,
           contentType.lowercased().hasPrefix("video/") || contentType.lowercased().hasPrefix("audio/") {
            throw VeloError.mediaPayloadForbidden
        }
        if let body, body.count > maxPayloadBytes {
            throw VeloError.payloadTooLarge(bytes: body.count, limit: maxPayloadBytes)
        }

        let ownerToken = try ensureOwnerToken()
        guard let targetURL = URL(string: path, relativeTo: apiBaseURL)?.absoluteURL else {
            throw VeloError.validationFailed(field: "apiBaseURL", reason: "Malformed endpoint path \(path)")
        }

        var req = URLRequest(url: targetURL)
        req.httpMethod = method
        req.timeoutInterval = 10
        req.setValue("Bearer \(ownerToken)", forHTTPHeaderField: "Authorization")
        if let contentType {
            req.setValue(contentType, forHTTPHeaderField: "Content-Type")
        }
        if let idempotencyKey {
            req.setValue(idempotencyKey, forHTTPHeaderField: "Idempotency-Key")
        }
        req.httpBody = body

        if autoStartLocalCompanion {
            await CompanionServerManager.shared.ensureRunningIfLocal(apiBaseURL: apiBaseURL)
        }

        let (data, response): (Data, URLResponse)
        do {
            (data, response) = try await urlSession.data(for: req)
        } catch {
            throw VeloError.backendUnavailable(reason: error.localizedDescription)
        }

        guard let http = response as? HTTPURLResponse else {
            throw VeloError.backendUnavailable(reason: "Non-HTTP response.")
        }

        switch http.statusCode {
        case 200..<300:
            return data
        case 401, 403:
            throw VeloError.unauthorizedAction(reason: "Owner authorization rejected by sharing API.")
        case 413:
            throw VeloError.payloadTooLarge(bytes: body?.count ?? 0, limit: maxPayloadBytes)
        case 415:
            throw VeloError.mediaPayloadForbidden
        default:
            let msg = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["error"] as? String
            throw VeloError.linkPublicationFailed(reason: msg ?? "HTTP \(http.statusCode)")
        }
    }
}
