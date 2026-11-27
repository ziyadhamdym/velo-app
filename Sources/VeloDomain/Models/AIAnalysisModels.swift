import Foundation

public struct TranscriptSegment: Sendable, Codable, Equatable, Identifiable {
    public var id: UUID
    public var startTimeMs: Int64
    public var endTimeMs: Int64
    public var text: String
    public var confidence: Float
    public var localeIdentifier: String

    public init(
        id: UUID = UUID(),
        startTimeMs: Int64,
        endTimeMs: Int64,
        text: String,
        confidence: Float = 1.0,
        localeIdentifier: String = "en-US"
    ) {
        self.id = id
        self.startTimeMs = startTimeMs
        self.endTimeMs = endTimeMs
        self.text = text
        self.confidence = confidence
        self.localeIdentifier = localeIdentifier
    }
}

public struct RecordingChapter: Sendable, Codable, Equatable, Identifiable {
    public var id: UUID
    public var timestampMs: Int64
    public var title: String
    public var summary: String

    public init(id: UUID = UUID(), timestampMs: Int64, title: String, summary: String = "") {
        self.id = id
        self.timestampMs = timestampMs
        self.title = title
        self.summary = summary
    }
}

public struct RecordingAIInsights: Sendable, Codable, Equatable {
    public var suggestedTitle: String?
    public var summary: String
    public var transcriptFullText: String
    public var segments: [TranscriptSegment]
    public var chapters: [RecordingChapter]
    public var suggestedActionItems: [String]
    public var suggestedQuestions: [String]
    public var detectedLocale: String
    public var engineUsed: String
    public var generatedAt: Date

    public init(
        suggestedTitle: String? = nil,
        summary: String = "",
        transcriptFullText: String = "",
        segments: [TranscriptSegment] = [],
        chapters: [RecordingChapter] = [],
        suggestedActionItems: [String] = [],
        suggestedQuestions: [String] = [],
        detectedLocale: String = "en-US",
        engineUsed: String = "Apple Speech (On-Device)",
        generatedAt: Date = Date()
    ) {
        self.suggestedTitle = suggestedTitle
        self.summary = summary
        self.transcriptFullText = transcriptFullText
        self.segments = segments
        self.chapters = chapters
        self.suggestedActionItems = suggestedActionItems
        self.suggestedQuestions = suggestedQuestions
        self.detectedLocale = detectedLocale
        self.engineUsed = engineUsed
        self.generatedAt = generatedAt
    }
}
