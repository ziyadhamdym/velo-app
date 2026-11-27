import Foundation

public enum RecoveryAction: String, Sendable, Codable, Equatable {
    case none
    case openScreenRecordingSettings
    case openMicrophoneSettings
    case openCameraSettings
    case openSpeechRecognitionSettings
    case selectAnotherSource
    case freeUpDiskSpace
    case reconnectStorageAccount
    case retryUpload
    case checkNetworkConnection
    case configureOAuthClientID
    case openStorageSettings
}

public enum VeloError: Error, LocalizedError, Sendable, Equatable {
    // State Machine
    case invalidStateTransition(from: String, event: String)

    // Permissions
    case screenRecordingPermissionDenied
    case microphonePermissionDenied
    case cameraPermissionDenied
    case speechRecognitionPermissionDenied
    case permissionRevokedDuringCapture(permission: String)

    // Capture & Hardware
    case noAvailableRecordingSource
    case sourceUnavailable(reason: String)
    case displayDisconnected
    case cameraDisconnected(deviceName: String)
    case microphoneDisconnected(deviceName: String)
    case insufficientDiskSpace(availableBytes: Int64, requiredBytes: Int64)
    case encoderFailure(reason: String)
    case recordingFinalizationFailed(reason: String)
    case trimFailed(reason: String)

    // Authentication & Credentials
    case oauthClientNotConfigured
    case authenticationCancelled
    case invalidOAuthState
    case authenticationFailed(reason: String)
    case credentialsExpired
    case oauthTestingTokenExpired
    case credentialsRevoked
    case keychainFailure(status: Int32)

    // Storage & Upload
    case offline
    case uploadInterrupted(bytesUploaded: Int64)
    case uploadSessionExpired
    case storageQuotaExceeded
    case dailyUploadLimitReached(limitBytes: Int64)
    case providerRateLimited(retryAfterSeconds: Int?)
    case remoteFolderUnavailable(reason: String)
    case remoteFileDeleted(providerFileID: String)
    case remotePermissionChangeFailed(reason: String)
    case unsupportedProviderCapability(capability: String, provider: String)

    // Sharing & Backend
    case backendUnavailable(reason: String)
    case mediaPayloadForbidden
    case payloadTooLarge(bytes: Int, limit: Int)
    case linkPublicationFailed(reason: String)
    case unauthorizedAction(reason: String)
    case validationFailed(field: String, reason: String)

    // Persistence & AI
    case persistenceFailure(reason: String)
    case localAIUnavailable(reason: String)

    public var errorDescription: String? {
        switch self {
        case .invalidStateTransition(let from, let event):
            return "Cannot perform '\(event)' while in '\(from)' state."
        case .screenRecordingPermissionDenied:
            return "Screen Recording permission is required. Grant access in System Settings > Privacy & Security > Screen & System Audio Recording."
        case .microphonePermissionDenied:
            return "Microphone permission is denied. Enable Microphone access in System Settings or disable microphone capture."
        case .cameraPermissionDenied:
            return "Camera permission is denied. Enable Camera access in System Settings or turn off the camera overlay."
        case .speechRecognitionPermissionDenied:
            return "Speech Recognition permission is denied. Enable it in System Settings to generate on-device transcripts."
        case .permissionRevokedDuringCapture(let permission):
            return "\(permission) permission was changed during recording. Your captured footage up to this point is being saved locally."
        case .noAvailableRecordingSource:
            return "No shareable display or window is currently available to record."
        case .sourceUnavailable(let reason):
            return "Selected recording source is unavailable: \(reason)"
        case .displayDisconnected:
            return "The recorded display was disconnected. Your recording was safely finalized locally."
        case .cameraDisconnected(let name):
            return "Camera '\(name)' disconnected. Recording continues without the camera overlay."
        case .microphoneDisconnected(let name):
            return "Microphone '\(name)' disconnected. Switched to safe fallback so your recording is preserved."
        case .insufficientDiskSpace(let available, let required):
            let availMB = available / (1024 * 1024)
            let reqMB = required / (1024 * 1024)
            return "Insufficient local disk space (\(availMB) MB free, at least \(reqMB) MB required). Free up disk space and try again."
        case .encoderFailure(let reason):
            return "Hardware video encoder reported an error: \(reason)"
        case .recordingFinalizationFailed(let reason):
            return "Could not finalize the MP4 container: \(reason)"
        case .trimFailed(let reason):
            return "Could not export trimmed recording: \(reason)"
        case .oauthClientNotConfigured:
            return "Google OAuth Client ID is not configured for this platform build."
        case .authenticationCancelled:
            return "Google account sign-in was cancelled. Your recordings remain safely stored locally."
        case .invalidOAuthState:
            return "Security validation failed (OAuth state mismatch). Please restart sign-in."
        case .authenticationFailed(let reason):
            return "Could not complete Google authentication: \(reason)"
        case .credentialsExpired:
            return "Your Google Drive session expired. Reconnect your account to resume queued uploads."
        case .oauthTestingTokenExpired:
            return "Your Google OAuth session expired (Google Testing-mode tokens expire periodically or were invalidated). Click Reconnect Google Drive to continue queued uploads."
        case .credentialsRevoked:
            return "Google Drive access was revoked. Reconnect your Google account in Settings > Storage."
        case .keychainFailure(let status):
            return "macOS Keychain returned security status \(status)."
        case .offline:
            return "No internet connection. Your recording is saved locally and queued to upload automatically when online."
        case .uploadInterrupted(let bytes):
            let mb = Double(bytes) / (1024.0 * 1024.0)
            return String(format: "Upload paused after %.1f MB. Velo will resume from the last confirmed chunk.", mb)
        case .uploadSessionExpired:
            return "The Google Drive resumable upload session expired. Restarting a fresh upload session automatically."
        case .storageQuotaExceeded:
            return "Your Google Drive storage is full. Free space in Google Drive or export the local recording."
        case .dailyUploadLimitReached(let limitBytes):
            let gb = limitBytes / (1024 * 1024 * 1024)
            return "Daily cloud upload safety limit (\(gb) GB) reached to protect your account quota. Local recording remains fully available."
        case .providerRateLimited(let retryAfter):
            if let retryAfter {
                return "Google Drive rate limit reached. Backing off automatically for \(retryAfter)s."
            }
            return "Storage provider rate limit reached. Backing off automatically with jitter."
        case .remoteFolderUnavailable(let reason):
            return "Could not access or recreate the dedicated cloud recordings folder: \(reason)"
        case .remoteFileDeleted(let fileID):
            return "Remote file (\(fileID)) was deleted in Google Drive. Your local copy is untouched."
        case .remotePermissionChangeFailed(let reason):
            return "Could not update sharing permissions on Google Drive: \(reason). Workspace domain policies may restrict public sharing."
        case .unsupportedProviderCapability(let capability, let provider):
            return "\(provider) does not support \(capability)."
        case .backendUnavailable(let reason):
            return "Sharing metadata service is unreachable (\(reason)). Your video is safe locally and in Drive; retry link publishing anytime."
        case .mediaPayloadForbidden:
            return "Security & cost policy violation: video or audio bytes may never be sent to the metadata API."
        case .payloadTooLarge(let bytes, let limit):
            return "Metadata request (\(bytes) bytes) exceeds the \(limit)-byte limit."
        case .linkPublicationFailed(let reason):
            return "Uploaded to Google Drive, but branded link creation failed: \(reason)"
        case .unauthorizedAction(let reason):
            return "Not authorized: \(reason)"
        case .validationFailed(let field, let reason):
            return "Invalid \(field): \(reason)"
        case .persistenceFailure(let reason):
            return "Local library database error: \(reason)"
        case .localAIUnavailable(let reason):
            return "On-device intelligence is unavailable on this Mac: \(reason)"
        }
    }

    public var recoveryAction: RecoveryAction {
        switch self {
        case .screenRecordingPermissionDenied, .permissionRevokedDuringCapture:
            return .openScreenRecordingSettings
        case .microphonePermissionDenied:
            return .openMicrophoneSettings
        case .cameraPermissionDenied:
            return .openCameraSettings
        case .speechRecognitionPermissionDenied:
            return .openSpeechRecognitionSettings
        case .noAvailableRecordingSource, .sourceUnavailable, .displayDisconnected:
            return .selectAnotherSource
        case .insufficientDiskSpace:
            return .freeUpDiskSpace
        case .oauthClientNotConfigured:
            return .configureOAuthClientID
        case .credentialsExpired, .oauthTestingTokenExpired, .credentialsRevoked, .authenticationFailed, .invalidOAuthState:
            return .reconnectStorageAccount
        case .offline:
            return .checkNetworkConnection
        case .uploadInterrupted, .uploadSessionExpired, .providerRateLimited, .linkPublicationFailed, .backendUnavailable:
            return .retryUpload
        case .storageQuotaExceeded, .dailyUploadLimitReached, .remoteFolderUnavailable:
            return .openStorageSettings
        default:
            return .none
        }
    }
}
