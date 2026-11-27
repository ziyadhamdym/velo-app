import AVFoundation
import Foundation
import FoundationModels
import Speech
#if canImport(VeloDomain)
import VeloDomain
#endif

/// Optional 100% On-Device Intelligence Engine (Section 16).
/// - Uses Apple's `SFSpeechRecognizer` with `requiresOnDeviceRecognition = true` (supports `en-US` and `ar-SA`).
/// - Uses `FoundationModels.SystemLanguageModel.default` (strictly on-device, never Private Cloud Compute or external APIs)
///   when available on supported Apple Silicon Macs, with deterministic local NLP fallback so chapters, titles,
///   action items, and summaries always work offline at zero recurring cost.
public actor LocalIntelligenceService {
    public init() {}

    public struct HardwareSupportReport: Sendable, Equatable {
        public var onDeviceSpeechEnglish: Bool
        public var onDeviceSpeechArabic: Bool
        public var onDeviceFoundationModelAvailable: Bool

        public init(
            onDeviceSpeechEnglish: Bool,
            onDeviceSpeechArabic: Bool,
            onDeviceFoundationModelAvailable: Bool
        ) {
            self.onDeviceSpeechEnglish = onDeviceSpeechEnglish
            self.onDeviceSpeechArabic = onDeviceSpeechArabic
            self.onDeviceFoundationModelAvailable = onDeviceFoundationModelAvailable
        }
    }

    public func checkHardwareCapabilities() -> HardwareSupportReport {
        let enRec = SFSpeechRecognizer(locale: Locale(identifier: "en-US"))
        let arRec = SFSpeechRecognizer(locale: Locale(identifier: "ar-SA"))
        let fmAvailable = SystemLanguageModel.default.isAvailable
        return HardwareSupportReport(
            onDeviceSpeechEnglish: enRec?.supportsOnDeviceRecognition ?? false,
            onDeviceSpeechArabic: arRec?.supportsOnDeviceRecognition ?? false,
            onDeviceFoundationModelAvailable: fmAvailable
        )
    }

    public func analyzeRecording(
        videoURL: URL,
        preferredLocaleIdentifier: String = "en-US"
    ) async throws -> RecordingAIInsights {
        let locale = Locale(identifier: preferredLocaleIdentifier)
        guard let recognizer = SFSpeechRecognizer(locale: locale), recognizer.isAvailable else {
            throw VeloError.localAIUnavailable(
                reason: "Speech recognizer for locale '\(preferredLocaleIdentifier)' is unavailable on this Mac."
            )
        }
        guard recognizer.supportsOnDeviceRecognition else {
            throw VeloError.localAIUnavailable(
                reason: "On-device speech model for '\(preferredLocaleIdentifier)' is not downloaded yet in macOS Settings."
            )
        }

        let segments = try await transcribeOnDevice(videoURL: videoURL, recognizer: recognizer, localeID: preferredLocaleIdentifier)
        let fullText = segments.map(\.text).joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)

        if fullText.isEmpty {
            return RecordingAIInsights(
                suggestedTitle: nil,
                summary: "No spoken dialogue detected in this recording.",
                transcriptFullText: "",
                segments: [],
                chapters: [RecordingChapter(timestampMs: 0, title: "Screen Walkthrough", summary: "Visual demonstration")],
                suggestedActionItems: [],
                suggestedQuestions: [],
                detectedLocale: preferredLocaleIdentifier,
                engineUsed: "Apple Speech (On-Device)"
            )
        }

        // Try strictly on-device SystemLanguageModel first; degrade cleanly to deterministic local analyzer
        if SystemLanguageModel.default.isAvailable {
            if let fmInsights = try? await summarizeWithOnDeviceFoundationModel(
                transcript: fullText,
                segments: segments,
                localeID: preferredLocaleIdentifier
            ) {
                return fmInsights
            }
        }

        return Self.buildDeterministicInsights(
            transcript: fullText,
            segments: segments,
            localeID: preferredLocaleIdentifier
        )
    }

    private func transcribeOnDevice(
        videoURL: URL,
        recognizer: SFSpeechRecognizer,
        localeID: String
    ) async throws -> [TranscriptSegment] {
        let request = SFSpeechURLRecognitionRequest(url: videoURL)
        request.requiresOnDeviceRecognition = true
        request.shouldReportPartialResults = false
        request.addsPunctuation = true

        return try await withCheckedThrowingContinuation { continuation in
            final class CompletionGate: @unchecked Sendable {
                var completed = false
            }
            let gate = CompletionGate()

            _ = recognizer.recognitionTask(with: request) { result, error in
                guard !gate.completed else { return }
                if let error {
                    gate.completed = true
                    // No speech audio track or silence should return empty segments rather than crashing
                    let nsErr = error as NSError
                    if nsErr.code == 1110 || nsErr.localizedDescription.lowercased().contains("no speech") {
                        continuation.resume(returning: [])
                    } else {
                        continuation.resume(throwing: VeloError.localAIUnavailable(reason: error.localizedDescription))
                    }
                    return
                }
                guard let result, result.isFinal else { return }
                gate.completed = true

                let mapped: [TranscriptSegment] = result.bestTranscription.segments.map { seg in
                    let startMs = Int64((seg.timestamp * 1000.0).rounded())
                    let endMs = Int64(((seg.timestamp + seg.duration) * 1000.0).rounded())
                    return TranscriptSegment(
                        startTimeMs: startMs,
                        endTimeMs: max(startMs, endMs),
                        text: seg.substring,
                        confidence: seg.confidence,
                        localeIdentifier: localeID
                    )
                }
                continuation.resume(returning: mapped)
            }
        }
    }

    private func summarizeWithOnDeviceFoundationModel(
        transcript: String,
        segments: [TranscriptSegment],
        localeID: String
    ) async throws -> RecordingAIInsights {
        let session = LanguageModelSession(
            model: SystemLanguageModel.default,
            instructions: Instructions(
                "You analyze a screen recording transcript strictly on-device. Respond in the same language as the transcript with 3 lines prefixed TITLE:, SUMMARY:, ACTION:."
            )
        )
        let clipped = String(transcript.prefix(4000))
        let response = try await session.respond(to: clipped)
        let lines = response.content.split(separator: "\n").map(String.init)

        var parsedTitle: String?
        var parsedSummary: String?
        var parsedActions: [String] = []

        for line in lines {
            if line.hasPrefix("TITLE:") {
                parsedTitle = line.replacingOccurrences(of: "TITLE:", with: "").trimmingCharacters(in: .whitespaces)
            } else if line.hasPrefix("SUMMARY:") {
                parsedSummary = line.replacingOccurrences(of: "SUMMARY:", with: "").trimmingCharacters(in: .whitespaces)
            } else if line.hasPrefix("ACTION:") {
                let item = line.replacingOccurrences(of: "ACTION:", with: "").trimmingCharacters(in: .whitespaces)
                if !item.isEmpty { parsedActions.append(item) }
            }
        }

        var fallback = Self.buildDeterministicInsights(transcript: transcript, segments: segments, localeID: localeID)
        if let parsedTitle, !parsedTitle.isEmpty { fallback.suggestedTitle = parsedTitle }
        if let parsedSummary, !parsedSummary.isEmpty { fallback.summary = parsedSummary }
        if !parsedActions.isEmpty { fallback.suggestedActionItems = parsedActions }
        fallback.engineUsed = "Apple Speech + FoundationModels (100% On-Device)"
        return fallback
    }

    public static func buildDeterministicInsights(
        transcript: String,
        segments: [TranscriptSegment],
        localeID: String
    ) -> RecordingAIInsights {
        let sentences = transcript
            .components(separatedBy: CharacterSet(charactersIn: ".!?؟\n"))
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        let firstSentence = sentences.first ?? transcript
        let titleWords = firstSentence.split(separator: " ").prefix(7).joined(separator: " ")
        let suggestedTitle = titleWords.isEmpty ? nil : titleWords

        let summary = sentences.prefix(2).joined(separator: ". ")

        // Extract action-oriented sentences (English + Arabic cue words)
        let actionKeywords = ["need to", "should", "todo", "action", "follow up", "fix", "update", "يجب", "سنقوم", "تحديث", "مهمة"]
        let actionItems = sentences.filter { sentence in
            let lower = sentence.lowercased()
            return actionKeywords.contains(where: { lower.contains($0) })
        }.prefix(4).map { $0 }

        let questions = sentences.filter { $0.count > 12 }.prefix(2).map { "Does this align: \"\($0)\"?" }

        // Group segments into ~30-second chapters
        var chapters: [RecordingChapter] = []
        var nextBucketMs: Int64 = 0
        for seg in segments where seg.startTimeMs >= nextBucketMs {
            chapters.append(RecordingChapter(
                timestampMs: seg.startTimeMs,
                title: "Section at \(TimestampFormatter.formatMilliseconds(seg.startTimeMs))",
                summary: seg.text
            ))
            nextBucketMs = seg.startTimeMs + 30_000
        }
        if chapters.isEmpty {
            chapters.append(RecordingChapter(timestampMs: 0, title: "Overview", summary: summary))
        }

        return RecordingAIInsights(
            suggestedTitle: suggestedTitle,
            summary: summary.isEmpty ? transcript : summary,
            transcriptFullText: transcript,
            segments: segments,
            chapters: chapters,
            suggestedActionItems: Array(actionItems),
            suggestedQuestions: Array(questions),
            detectedLocale: localeID,
            engineUsed: "Apple Speech + Local NLP (On-Device)"
        )
    }
}
