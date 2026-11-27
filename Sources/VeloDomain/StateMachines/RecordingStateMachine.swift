import Foundation

/// Explicit, deterministic recording lifecycle state machine (Section 8.5).
/// Replaces disconnected booleans with a single verified state & transition table.
public enum RecordingLifecycleState: Sendable, Equatable {
    case idle
    case requestingPermissions
    case selectingSource
    case preparing
    case countingDown(secondsRemaining: Int)
    case recording(startedAt: Date, accumulatedBeforeLatestSegment: TimeInterval)
    case paused(accumulatedDuration: TimeInterval)
    case finalizing
    case completed(recordingID: UUID)
    case cancelled
    case failed(VeloError)

    public var name: String {
        switch self {
        case .idle: return "Idle"
        case .requestingPermissions: return "RequestingPermissions"
        case .selectingSource: return "SelectingSource"
        case .preparing: return "Preparing"
        case .countingDown: return "CountingDown"
        case .recording: return "Recording"
        case .paused: return "Paused"
        case .finalizing: return "Finalizing"
        case .completed: return "Completed"
        case .cancelled: return "Cancelled"
        case .failed: return "Failed"
        }
    }

    public var isActiveSession: Bool {
        switch self {
        case .preparing, .countingDown, .recording, .paused, .finalizing:
            return true
        default:
            return false
        }
    }

    public func elapsedDuration(at now: Date = Date()) -> TimeInterval {
        switch self {
        case .recording(let startedAt, let accumulated):
            return max(0, accumulated + now.timeIntervalSince(startedAt))
        case .paused(let accumulated):
            return max(0, accumulated)
        default:
            return 0
        }
    }
}

public enum RecordingEvent: Sendable, Equatable {
    case requestPermissions
    case permissionsGranted
    case permissionsDenied(VeloError)
    case beginSelectingSource
    case sourceConfirmed
    case startCountdown(seconds: Int)
    case countdownTick(secondsRemaining: Int)
    case beginRecording(at: Date)
    case pause(at: Date)
    case resume(at: Date)
    case stop
    case finalizationSucceeded(recordingID: UUID)
    case cancel
    case fail(VeloError)
    case resetToIdle

    public var name: String {
        switch self {
        case .requestPermissions: return "requestPermissions"
        case .permissionsGranted: return "permissionsGranted"
        case .permissionsDenied: return "permissionsDenied"
        case .beginSelectingSource: return "beginSelectingSource"
        case .sourceConfirmed: return "sourceConfirmed"
        case .startCountdown: return "startCountdown"
        case .countdownTick: return "countdownTick"
        case .beginRecording: return "beginRecording"
        case .pause: return "pause"
        case .resume: return "resume"
        case .stop: return "stop"
        case .finalizationSucceeded: return "finalizationSucceeded"
        case .cancel: return "cancel"
        case .fail: return "fail"
        case .resetToIdle: return "resetToIdle"
        }
    }
}

public struct RecordingStateMachine: Sendable, Equatable {
    public private(set) var state: RecordingLifecycleState

    public init(initialState: RecordingLifecycleState = .idle) {
        self.state = initialState
    }

    @discardableResult
    public mutating func apply(_ event: RecordingEvent) throws -> RecordingLifecycleState {
        let next = try Self.nextState(from: state, on: event)
        self.state = next
        return next
    }

    public static func nextState(
        from current: RecordingLifecycleState,
        on event: RecordingEvent
    ) throws -> RecordingLifecycleState {
        // Universal failure & reset transitions
        if case .fail(let error) = event {
            switch current {
            case .idle:
                throw VeloError.invalidStateTransition(from: current.name, event: event.name)
            default:
                return .failed(error)
            }
        }

        if case .resetToIdle = event {
            switch current {
            case .idle, .completed, .cancelled, .failed, .selectingSource:
                return .idle
            default:
                throw VeloError.invalidStateTransition(from: current.name, event: event.name)
            }
        }

        switch (current, event) {
        case (.idle, .requestPermissions),
             (.completed, .requestPermissions),
             (.cancelled, .requestPermissions),
             (.failed, .requestPermissions):
            return .requestingPermissions

        case (.idle, .beginSelectingSource),
             (.completed, .beginSelectingSource),
             (.cancelled, .beginSelectingSource),
             (.failed, .beginSelectingSource),
             (.requestingPermissions, .permissionsGranted):
            return .selectingSource

        case (.requestingPermissions, .permissionsDenied(let error)):
            return .failed(error)

        case (.idle, .sourceConfirmed),
             (.completed, .sourceConfirmed),
             (.cancelled, .sourceConfirmed),
             (.failed, .sourceConfirmed),
             (.selectingSource, .sourceConfirmed):
            return .preparing

        case (.selectingSource, .cancel),
             (.preparing, .cancel),
             (.countingDown, .cancel),
             (.recording, .cancel),
             (.paused, .cancel):
            return .cancelled

        case (.preparing, .startCountdown(let seconds)):
            if seconds <= 0 {
                return .recording(startedAt: Date(), accumulatedBeforeLatestSegment: 0)
            }
            return .countingDown(secondsRemaining: seconds)

        case (.preparing, .beginRecording(let startedAt)):
            return .recording(startedAt: startedAt, accumulatedBeforeLatestSegment: 0)

        case (.countingDown, .countdownTick(let remaining)):
            if remaining <= 0 {
                return .recording(startedAt: Date(), accumulatedBeforeLatestSegment: 0)
            }
            return .countingDown(secondsRemaining: remaining)

        case (.countingDown, .beginRecording(let startedAt)):
            return .recording(startedAt: startedAt, accumulatedBeforeLatestSegment: 0)

        case (.recording(let startedAt, let accumulated), .pause(let pausedAt)):
            let segment = max(0, pausedAt.timeIntervalSince(startedAt))
            return .paused(accumulatedDuration: accumulated + segment)

        case (.paused(let accumulated), .resume(let resumedAt)):
            return .recording(startedAt: resumedAt, accumulatedBeforeLatestSegment: accumulated)

        case (.recording, .stop),
             (.paused, .stop):
            return .finalizing

        case (.finalizing, .finalizationSucceeded(let recordingID)):
            return .completed(recordingID: recordingID)

        default:
            throw VeloError.invalidStateTransition(from: current.name, event: event.name)
        }
    }
}
