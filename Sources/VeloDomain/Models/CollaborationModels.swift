import Foundation

public struct SpatialAnnotationAnchor: Sendable, Codable, Equatable {
    /// Normalized `[0, 1]` X relative to the contained video content rectangle (excluding letterbox bars).
    public var x: Double
    /// Normalized `[0, 1]` Y relative to the contained video content rectangle (excluding letterbox bars).
    public var y: Double
    public var width: Double?
    public var height: Double?

    public init(x: Double, y: Double, width: Double? = nil, height: Double? = nil) {
        self.x = min(max(x, 0.0), 1.0)
        self.y = min(max(y, 0.0), 1.0)
        self.width = width.map { min(max($0, 0.0), 1.0 - min(max(x, 0.0), 1.0)) }
        self.height = height.map { min(max($0, 0.0), 1.0 - min(max(y, 0.0), 1.0)) }
    }
}

public enum CommentResolutionStatus: String, Sendable, Codable, Equatable {
    case open
    case resolved
}

public struct VideoComment: Sendable, Codable, Equatable, Identifiable {
    public var id: String
    public var recordingID: String
    /// Version of the recording when this comment/annotation was authored.
    /// Prevents silently attaching stale spatial pins when a recording is replaced.
    public var recordingVersion: Int
    public var authorID: String?
    public var authorName: String
    public var isAnonymous: Bool
    public var parentCommentID: String?
    public var body: String
    public var timestampMs: Int64?
    public var isManualTimestamp: Bool
    public var spatialAnchor: SpatialAnnotationAnchor?
    public var status: CommentResolutionStatus
    public var createdAt: Date
    public var updatedAt: Date

    public init(
        id: String = UUID().uuidString,
        recordingID: String,
        recordingVersion: Int = 1,
        authorID: String? = nil,
        authorName: String,
        isAnonymous: Bool = false,
        parentCommentID: String? = nil,
        body: String,
        timestampMs: Int64? = nil,
        isManualTimestamp: Bool = false,
        spatialAnchor: SpatialAnnotationAnchor? = nil,
        status: CommentResolutionStatus = .open,
        createdAt: Date = Date(),
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.recordingID = recordingID
        self.recordingVersion = recordingVersion
        self.authorID = authorID
        self.authorName = authorName
        self.isAnonymous = isAnonymous
        self.parentCommentID = parentCommentID
        self.body = body
        self.timestampMs = timestampMs
        self.isManualTimestamp = isManualTimestamp
        self.spatialAnchor = spatialAnchor
        self.status = status
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }
}

public enum InteractiveQuestionKind: String, Sendable, Codable, CaseIterable, Identifiable {
    case openEnded = "open_ended"
    case singleChoice = "single_choice"
    case multipleChoice = "multiple_choice"
    case yesNo = "yes_no"
    case approvalRequest = "approval_request"
    case decisionRequest = "decision_request"

    public var id: String { rawValue }
    public var displayName: String {
        switch self {
        case .openEnded: return "Open-Ended Question"
        case .singleChoice: return "Single-Choice Poll"
        case .multipleChoice: return "Multiple-Choice Poll"
        case .yesNo: return "Yes / No"
        case .approvalRequest: return "Approval Request"
        case .decisionRequest: return "Decision Request"
        }
    }
}

public struct QuestionOptionItem: Sendable, Codable, Equatable, Identifiable {
    public var id: String
    public var label: String
    public var position: Int
    public var voteCount: Int

    public init(id: String = UUID().uuidString, label: String, position: Int, voteCount: Int = 0) {
        self.id = id
        self.label = label
        self.position = position
        self.voteCount = voteCount
    }
}

public struct InteractiveQuestion: Sendable, Codable, Equatable, Identifiable {
    public var id: String
    public var recordingID: String
    public var timestampMs: Int64?
    public var kind: InteractiveQuestionKind
    public var title: String
    public var details: String
    public var isRequired: Bool
    public var status: String
    public var options: [QuestionOptionItem]
    public var totalResponses: Int
    public var createdAt: Date

    public init(
        id: String = UUID().uuidString,
        recordingID: String,
        timestampMs: Int64? = nil,
        kind: InteractiveQuestionKind,
        title: String,
        details: String = "",
        isRequired: Bool = false,
        status: String = "open",
        options: [QuestionOptionItem] = [],
        totalResponses: Int = 0,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.recordingID = recordingID
        self.timestampMs = timestampMs
        self.kind = kind
        self.title = title
        self.details = details
        self.isRequired = isRequired
        self.status = status
        self.options = options
        self.totalResponses = totalResponses
        self.createdAt = createdAt
    }
}

public enum TaskStatus: String, Sendable, Codable, CaseIterable, Identifiable {
    case open
    case completed

    public var id: String { rawValue }
}

public enum TaskPriority: String, Sendable, Codable, CaseIterable, Identifiable {
    case low
    case medium
    case high
    case urgent

    public var id: String { rawValue }
}

public enum ExternalTrackerKind: String, Sendable, Codable, CaseIterable, Identifiable {
    case none
    case linear
    case githubIssues = "github_issues"
    case notion
    case jira
    case slack

    public var id: String { rawValue }
}

public struct ActionTaskItem: Sendable, Codable, Equatable, Identifiable {
    public var id: String
    public var recordingID: String
    public var relatedCommentID: String?
    public var title: String
    public var details: String
    public var status: TaskStatus
    public var priority: TaskPriority
    public var assignee: String?
    public var dueDateISO8601: String?
    public var timestampMs: Int64?
    public var spatialAnchor: SpatialAnnotationAnchor?
    public var externalTracker: ExternalTrackerKind
    public var createdAt: Date

    public init(
        id: String = UUID().uuidString,
        recordingID: String,
        relatedCommentID: String? = nil,
        title: String,
        details: String = "",
        status: TaskStatus = .open,
        priority: TaskPriority = .medium,
        assignee: String? = nil,
        dueDateISO8601: String? = nil,
        timestampMs: Int64? = nil,
        spatialAnchor: SpatialAnnotationAnchor? = nil,
        externalTracker: ExternalTrackerKind = .none,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.recordingID = recordingID
        self.relatedCommentID = relatedCommentID
        self.title = title
        self.details = details
        self.status = status
        self.priority = priority
        self.assignee = assignee
        self.dueDateISO8601 = dueDateISO8601
        self.timestampMs = timestampMs
        self.spatialAnchor = spatialAnchor
        self.externalTracker = externalTracker
        self.createdAt = createdAt
    }
}
