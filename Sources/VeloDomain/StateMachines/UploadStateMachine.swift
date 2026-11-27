import Foundation

/// Explicit offline-first Upload & Sharing State Machine (Section 17).
public enum UploadLifecycleState: Sendable, Codable, Equatable {
    case localOnly
    case queued
    case preparingUpload
    case uploading(bytesSent: Int64, totalBytes: Int64)
    case waitingForNetwork(resumeOffset: Int64)
    case waitingForAuthentication(resumeOffset: Int64)
    case uploadPaused(resumeOffset: Int64)
    case uploaded(providerFileID: String)
    case applyingPermissions(providerFileID: String)
    case publishingLink(providerFileID: String)
    case shared(publicShareID: String, shareURL: String)
    case failed(message: String, isResumable: Bool)

    public var kindTag: String {
        switch self {
        case .localOnly: return "LocalOnly"
        case .queued: return "Queued"
        case .preparingUpload: return "PreparingUpload"
        case .uploading: return "Uploading"
        case .waitingForNetwork: return "WaitingForNetwork"
        case .waitingForAuthentication: return "WaitingForAuthentication"
        case .uploadPaused: return "UploadPaused"
        case .uploaded: return "Uploaded"
        case .applyingPermissions: return "ApplyingPermissions"
        case .publishingLink: return "PublishingLink"
        case .shared: return "Shared"
        case .failed: return "Failed"
        }
    }

    public var isPendingOrActive: Bool {
        switch self {
        case .queued, .preparingUpload, .uploading, .waitingForNetwork, .waitingForAuthentication, .applyingPermissions, .publishingLink:
            return true
        case .localOnly, .uploadPaused, .uploaded, .shared, .failed:
            return false
        }
    }

    /// Normalizes transient in-flight states after an unexpected application termination or restart
    /// so queued uploads safely resume without losing local recordings or duplicating files.
    public func normalizedForAppRestart() -> UploadLifecycleState {
        switch self {
        case .preparingUpload, .uploading:
            return .queued
        case .applyingPermissions(let fileID), .publishingLink(let fileID):
            return .uploaded(providerFileID: fileID)
        default:
            return self
        }
    }
}

public enum UploadEvent: Sendable, Equatable {
    case enqueue
    case beginPreparing
    case progress(bytesSent: Int64, totalBytes: Int64)
    case lostNetwork(resumeOffset: Int64)
    case requireAuthentication(resumeOffset: Int64)
    case pause(resumeOffset: Int64)
    case resume
    case finishUpload(providerFileID: String)
    case beginApplyingPermissions(providerFileID: String)
    case beginPublishingLink(providerFileID: String)
    case finishSharing(publicShareID: String, shareURL: String)
    case revokeToUploaded(providerFileID: String)
    case cancelToLocalOnly
    case fail(message: String, isResumable: Bool)

    public var name: String {
        switch self {
        case .enqueue: return "enqueue"
        case .beginPreparing: return "beginPreparing"
        case .progress: return "progress"
        case .lostNetwork: return "lostNetwork"
        case .requireAuthentication: return "requireAuthentication"
        case .pause: return "pause"
        case .resume: return "resume"
        case .finishUpload: return "finishUpload"
        case .beginApplyingPermissions: return "beginApplyingPermissions"
        case .beginPublishingLink: return "beginPublishingLink"
        case .finishSharing: return "finishSharing"
        case .revokeToUploaded: return "revokeToUploaded"
        case .cancelToLocalOnly: return "cancelToLocalOnly"
        case .fail: return "fail"
        }
    }
}

public struct UploadStateMachine: Sendable, Equatable {
    public private(set) var state: UploadLifecycleState

    public init(initialState: UploadLifecycleState = .localOnly) {
        self.state = initialState
    }

    @discardableResult
    public mutating func apply(_ event: UploadEvent) throws -> UploadLifecycleState {
        let next = try Self.nextState(from: state, on: event)
        self.state = next
        return next
    }

    public static func nextState(
        from current: UploadLifecycleState,
        on event: UploadEvent
    ) throws -> UploadLifecycleState {
        if case .fail(let message, let isResumable) = event {
            return .failed(message: message, isResumable: isResumable)
        }
        if case .cancelToLocalOnly = event {
            switch current {
            case .queued, .preparingUpload, .uploading, .waitingForNetwork, .waitingForAuthentication, .uploadPaused, .failed, .localOnly:
                return .localOnly
            default:
                throw VeloError.invalidStateTransition(from: current.kindTag, event: event.name)
            }
        }

        switch (current, event) {
        case (.localOnly, .enqueue),
             (.failed, .enqueue),
             (.uploadPaused, .enqueue),
             (.shared, .enqueue),     // Supports replacing an existing recording version
             (.uploaded, .enqueue):
            return .queued

        case (.waitingForNetwork, .resume),
             (.waitingForAuthentication, .resume),
             (.uploadPaused, .resume),
             (.failed, .resume):
            return .queued

        case (.queued, .beginPreparing):
            return .preparingUpload

        case (.preparingUpload, .progress(let sent, let total)),
             (.uploading, .progress(let sent, let total)):
            return .uploading(bytesSent: sent, totalBytes: total)

        case (.queued, .lostNetwork(let offset)),
             (.preparingUpload, .lostNetwork(let offset)),
             (.uploading, .lostNetwork(let offset)):
            return .waitingForNetwork(resumeOffset: offset)

        case (.queued, .requireAuthentication(let offset)),
             (.preparingUpload, .requireAuthentication(let offset)),
             (.uploading, .requireAuthentication(let offset)),
             (.applyingPermissions, .requireAuthentication(let offset)):
            return .waitingForAuthentication(resumeOffset: offset)

        case (.queued, .pause(let offset)),
             (.preparingUpload, .pause(let offset)),
             (.uploading, .pause(let offset)):
            return .uploadPaused(resumeOffset: offset)

        case (.preparingUpload, .finishUpload(let fileID)),
             (.uploading, .finishUpload(let fileID)):
            return .uploaded(providerFileID: fileID)

        case (.uploaded, .beginApplyingPermissions(let fileID)),
             (.shared, .beginApplyingPermissions(let fileID)),
             (.failed, .beginApplyingPermissions(let fileID)):
            return .applyingPermissions(providerFileID: fileID)

        case (.uploaded, .beginPublishingLink(let fileID)),
             (.applyingPermissions, .beginPublishingLink(let fileID)):
            return .publishingLink(providerFileID: fileID)

        case (.publishingLink, .finishSharing(let publicID, let shareURL)),
             (.applyingPermissions, .finishSharing(let publicID, let shareURL)):
            return .shared(publicShareID: publicID, shareURL: shareURL)

        case (.shared, .revokeToUploaded(let fileID)),
             (.applyingPermissions, .revokeToUploaded(let fileID)):
            return .uploaded(providerFileID: fileID)

        default:
            throw VeloError.invalidStateTransition(from: current.kindTag, event: event.name)
        }
    }
}
