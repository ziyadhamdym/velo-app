import AppKit
import AVKit
import SwiftUI
#if canImport(VeloDomain)
import VeloDomain
#endif

public struct MainWorkspaceView: View {
    @Bindable public var coordinator: AppCoordinator

    public init(coordinator: AppCoordinator) {
        self.coordinator = coordinator
    }

    public var body: some View {
        NavigationSplitView {
            sidebarView
                .navigationSplitViewColumnWidth(min: 220, ideal: 250, max: 300)
        } content: {
            recordingListColumn
                .navigationSplitViewColumnWidth(min: 290, ideal: 340)
        } detail: {
            if let selected = coordinator.selectedRecording {
                RecordingDetailView(coordinator: coordinator, recording: selected)
                    .id(selected.id)
            } else {
                ContentUnavailableView(
                    "No Recording Selected",
                    systemImage: "video.badge.plus",
                    description: Text("Start a recording or pick a video from your library.")
                )
            }
        }
        .sheet(isPresented: $coordinator.isShowingConfigSheet) {
            RecordingConfigPanelView(coordinator: coordinator)
        }
        .overlay(alignment: .bottom) {
            VStack(spacing: VeloTokens.spaceSM) {
                if let error = coordinator.activeError {
                    ErrorRecoveryBannerView(
                        error: error,
                        onRecover: { coordinator.performRecovery($0) },
                        onDismiss: { coordinator.activeError = nil }
                    )
                    .frame(maxWidth: 680)
                    .padding(.horizontal, VeloTokens.spaceLG)
                }
                if let toast = coordinator.statusToastMessage {
                    Text(toast)
                        .font(.callout.weight(.medium))
                        .padding(.horizontal, VeloTokens.spaceLG)
                        .padding(.vertical, VeloTokens.spaceSM)
                        .veloFloatingSurface(cornerRadius: VeloTokens.radiusPill)
                }
            }
            .padding(.bottom, VeloTokens.spaceLG)
        }
    }

    private var sidebarView: some View {
        List(selection: $coordinator.filterScope) {
            Section("Library") {
                ForEach(RecordingFilterScope.allCases) { scope in
                    Label(scope.displayName, systemImage: iconForScope(scope))
                        .tag(scope)
                }
            }

            Section("Storage Status") {
                if let account = coordinator.connectedGoogleAccount {
                    VStack(alignment: .leading, spacing: 4) {
                        Label("Google Drive", systemImage: "externaldrive.fill.badge.checkmark")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(VeloTokens.successGreen)
                        Text(account.email)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        if let folder = account.dedicatedFolderName {
                            Text("Folder: \(folder)")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .padding(.vertical, 4)
                } else {
                    VStack(alignment: .leading, spacing: 6) {
                        Label("Offline / Local Mode", systemImage: "internaldrive")
                            .font(.subheadline.weight(.medium))
                        Text("Recordings stay on this Mac until you connect Google Drive.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 4)
                }
            }
        }
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button {
                    Task { await coordinator.openRecordingSetup() }
                } label: {
                    Label("New Recording", systemImage: "record.circle.fill")
                }
                .tint(VeloTokens.recordingRed)
                .help("Start a new screen recording (\(coordinator.preferences.shortcutStartStop))")
            }
            ToolbarItem {
                Button("Advanced Capture", systemImage: "slider.horizontal.3") {
                    coordinator.isShowingConfigSheet = true
                }
                .disabled(coordinator.recordingStateMachine.state.isActiveSession || coordinator.isPreparingRecording)
            }
        }
    }

    private var recordingListColumn: some View {
        VStack(spacing: 0) {
            HStack {
                Picker("Sort", selection: $coordinator.sortOrder) {
                    ForEach(RecordingSortOrder.allCases) { order in
                        Text(order.displayName).tag(order)
                    }
                }
                .labelsHidden()
                Spacer()
                Text("\(coordinator.recordings.count) items")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, VeloTokens.spaceMD)
            .padding(.vertical, VeloTokens.spaceSM)

            Divider()

            if coordinator.recordings.isEmpty {
                ContentUnavailableView(
                    "Your Library Is Empty",
                    systemImage: "sparkles.tv",
                    description: Text("Click New Recording or press \(coordinator.preferences.shortcutStartStop) to record your screen, camera, and audio.")
                )
            } else {
                List(coordinator.recordings, selection: $coordinator.selectedRecordingID) { rec in
                    RecordingRowView(
                        recording: rec,
                        progress: coordinator.uploadProgressByID[rec.id]
                    )
                    .tag(rec.id)
                }
            }
        }
        .searchable(text: $coordinator.searchQuery, prompt: "Search titles, summaries & transcripts")
    }

    private func iconForScope(_ scope: RecordingFilterScope) -> String {
        switch scope {
        case .all: return "film.stack"
        case .sharedOnly: return "link"
        case .cloudUploaded: return "icloud.and.arrow.up"
        case .localOnly: return "laptopcomputer"
        case .pendingUploads: return "arrow.triangle.2.circlepath"
        case .attentionNeeded: return "exclamationmark.circle"
        }
    }
}

public struct RecordingRowView: View {
    public let recording: Recording
    public let progress: UploadProgressSnapshot?

    public var body: some View {
        HStack(spacing: VeloTokens.spaceMD) {
            ZStack {
                RoundedRectangle(cornerRadius: VeloTokens.radiusSM)
                    .fill(Color.primary.opacity(0.08))
                    .frame(width: 84, height: 50)
                if let thumbPath = recording.thumbnailPath,
                   let nsImage = NSImage(contentsOfFile: thumbPath) {
                    Image(nsImage: nsImage)
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                        .frame(width: 84, height: 50)
                        .clipShape(RoundedRectangle(cornerRadius: VeloTokens.radiusSM))
                } else {
                    Image(systemName: "play.rectangle.fill")
                        .foregroundStyle(.secondary)
                }
            }

            VStack(alignment: .leading, spacing: 4) {
                Text(recording.title)
                    .font(.body.weight(.medium))
                    .lineLimit(1)

                HStack(spacing: 6) {
                    Text(TimestampFormatter.formatDurationSeconds(recording.durationSeconds))
                        .font(.caption.monospacedDigit())
                    Text("•")
                    Text(ByteCountFormatter.string(fromByteCount: recording.fileSizeBytes, countStyle: .file))
                        .font(.caption)
                    if recording.version > 1 {
                        Text("v\(recording.version)")
                            .font(.caption2.weight(.bold))
                            .padding(.horizontal, 5)
                            .background(VeloTokens.accent.opacity(0.15), in: Capsule())
                    }
                }
                .foregroundStyle(.secondary)

                if let progress {
                    ProgressView(value: progress.fractionCompleted)
                        .controlSize(.small)
                } else {
                    Text(recording.uploadState.kindTag)
                        .font(.caption2)
                        .foregroundStyle(recording.sharingStatus == .active ? VeloTokens.successGreen : .secondary)
                }
            }
        }
        .padding(.vertical, 4)
    }
}

public struct RecordingDetailView: View {
    @Bindable public var coordinator: AppCoordinator
    public let recording: Recording

    @State private var player: AVPlayer?
    @State private var editableTitle: String = ""
    @State private var trimStart: Double = 0
    @State private var trimEnd: Double = 1
    @State private var inspectorTab: Int = 0
    @State private var confirmCloudDelete: Bool = false

    @State private var newCommentText: String = ""
    @State private var newCommentTimestampStr: String = ""
    @State private var newQuestionTitle: String = ""
    @State private var newQuestionKind: InteractiveQuestionKind = .approvalRequest
    @State private var newQuestionOptionsCSV: String = "Approve, Request Changes"
    @State private var newTaskTitle: String = ""
    @State private var newTaskPriority: TaskPriority = .medium

    public init(coordinator: AppCoordinator, recording: Recording) {
        self.coordinator = coordinator
        self.recording = recording
    }

    public var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: VeloTokens.spaceXL) {
                // Editable Title & Metadata Header
                HStack(alignment: .firstTextBaseline) {
                    TextField("Recording Title", text: $editableTitle)
                        .font(.title2.weight(.bold))
                        .textFieldStyle(.plain)
                        .onSubmit {
                            Task { await coordinator.renameRecording(recording, newTitle: editableTitle) }
                        }

                    Spacer()

                    StatusBadgeView(
                        label: recording.uploadState.kindTag,
                        systemImage: recording.sharingStatus == .active ? "link.circle.fill" : "internaldrive",
                        tint: recording.sharingStatus == .active ? VeloTokens.successGreen : VeloTokens.accent
                    )
                }

                // Video Preview Player
                if let player {
                    VideoPlayer(player: player)
                        .frame(minHeight: 340, maxHeight: 460)
                        .clipShape(RoundedRectangle(cornerRadius: VeloTokens.radiusMD))
                } else {
                    RoundedRectangle(cornerRadius: VeloTokens.radiusMD)
                        .fill(Color.primary.opacity(0.06))
                        .frame(height: 260)
                        .overlay {
                            VStack(spacing: 8) {
                                Image(systemName: "icloud.and.arrow.down")
                                    .font(.largeTitle)
                                Text("Local copy removed. Video remains safely stored in your Google Drive.")
                                    .foregroundStyle(.secondary)
                            }
                        }
                }

                // Action Bar: Share, Upload, Trim, Replace, Delete
                sharingAndStorageCard

                if recording.hasLocalCopy && recording.durationSeconds > 0.5 {
                    trimAndReplaceCard
                }

                // Collaboration & Local AI Tabs
                Picker("Inspector", selection: $inspectorTab) {
                    Text("Comments (\(coordinator.activeComments.count))").tag(0)
                    Text("Questions & Polls (\(coordinator.activeQuestions.count))").tag(1)
                    Text("Tasks (\(coordinator.activeTasks.count))").tag(2)
                    Text("On-Device AI").tag(3)
                }
                .pickerStyle(.segmented)

                switch inspectorTab {
                case 0: commentsPanel
                case 1: questionsPanel
                case 2: tasksPanel
                default: localAIPanel
                }
            }
            .padding(VeloTokens.spaceXL)
        }
        .confirmationDialog(
            "Permanently delete this video from your Google Drive?",
            isPresented: $confirmCloudDelete,
            titleVisibility: .visible
        ) {
            Button("Delete Cloud File from Google Drive", role: .destructive) {
                Task { await coordinator.deleteCloudFileConfirmed(recording) }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This deletes the MP4 from your Google Drive and disables its branded sharing link. Your local Mac copy (if present) will NOT be deleted.")
        }
        .task {
            editableTitle = recording.title
            trimStart = 0
            trimEnd = max(0.5, recording.durationSeconds)
            if let path = recording.localFilePath, FileManager.default.fileExists(atPath: path) {
                player = AVPlayer(url: URL(fileURLWithPath: path))
            }
            await coordinator.loadCollaborationItems(for: recording)
        }
    }

    private var sharingAndStorageCard: some View {
        VStack(alignment: .leading, spacing: VeloTokens.spaceMD) {
            HStack {
                Label("Storage & Branded Sharing", systemImage: "person.badge.key.fill")
                    .font(.headline)
                Spacer()
                Text("\(recording.resolutionLabel) • \(recording.frameRate) FPS • v\(recording.version)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if let shareURL = recording.brandedShareURL {
                HStack {
                    Text(shareURL)
                        .font(.system(.callout, design: .monospaced))
                        .textSelection(.enabled)
                        .lineLimit(1)
                    Spacer()
                    Button("Copy Link") { coordinator.copyShareLink(for: recording) }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                    if let url = URL(string: shareURL) {
                        Button("Open Page") { NSWorkspace.shared.open(url) }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                    }
                    Button("Rotate URL") {
                        Task { await coordinator.updateSharingMode(recording, visibility: recording.sharingVisibility, rotateLink: true) }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }

            HStack(spacing: VeloTokens.spaceMD) {
                Picker("Visibility", selection: Binding(
                    get: { recording.sharingVisibility },
                    set: { newVis in
                        Task { await coordinator.updateSharingMode(recording, visibility: newVis) }
                    }
                )) {
                    ForEach(SharingVisibility.allCases) { vis in
                        Text(vis.displayName).tag(vis)
                    }
                }
                .frame(maxWidth: 280)

                if !recording.hasCloudCopy {
                    Button("Upload to Google Drive") {
                        Task { await coordinator.uploadOrRetryRecording(recording) }
                    }
                    .buttonStyle(.borderedProminent)
                } else {
                    if let driveWeb = recording.providerWebViewURL, let url = URL(string: driveWeb) {
                        Button("Open in Google Drive") { NSWorkspace.shared.open(url) }
                            .buttonStyle(.bordered)
                    }
                    if recording.sharingStatus == .active {
                        Button("Revoke Sharing") {
                            Task { await coordinator.revokeSharing(recording) }
                        }
                        .buttonStyle(.bordered)
                    }
                }

                Spacer()

                Menu("Manage Copies") {
                    if recording.hasLocalCopy {
                        Button("Export MP4 Copy…") { coordinator.exportRecordingLocally(recording) }
                        Button("Delete Local Mac Copy Only", role: .destructive) {
                            Task { await coordinator.deleteLocalCopyOnly(recording) }
                        }
                    }
                    if recording.hasCloudCopy {
                        Button("Delete Google Drive Cloud File…", role: .destructive) {
                            confirmCloudDelete = true
                        }
                    }
                }
                .frame(width: 150)
            }

            Text(recording.sharingVisibility.privacyDisclosure)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .veloCard()
    }

    private var trimAndReplaceCard: some View {
        VStack(alignment: .leading, spacing: VeloTokens.spaceSM) {
            Text("Trim & Versioned Link Replacement")
                .font(.headline)
            HStack(spacing: VeloTokens.spaceLG) {
                LabeledContent("Start (\(TimestampFormatter.formatDurationSeconds(trimStart)))") {
                    Slider(value: $trimStart, in: 0...max(0.1, recording.durationSeconds - 0.2))
                }
                LabeledContent("End (\(TimestampFormatter.formatDurationSeconds(trimEnd)))") {
                    Slider(value: $trimEnd, in: min(recording.durationSeconds, trimStart + 0.2)...max(0.5, recording.durationSeconds))
                }
            }
            HStack {
                Button("Save as Trimmed Copy") {
                    Task { await coordinator.trimRecording(recording, startSeconds: trimStart, endSeconds: trimEnd, replaceInPlace: false) }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                Button("Trim & Replace (Keep Same Share Link)") {
                    Task { await coordinator.trimRecording(recording, startSeconds: trimStart, endSeconds: trimEnd, replaceInPlace: true) }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                Spacer()

                Button("Re-Record & Keep Same Share Link") {
                    Task { await coordinator.startRecordingFlow(replacingRecording: recording) }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
        }
        .veloCard()
    }

    private var commentsPanel: some View {
        VStack(alignment: .leading, spacing: VeloTokens.spaceMD) {
            if recording.publicShareID == nil {
                Text("Publish a branded share link to synchronize comments with collaborators.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            } else {
                HStack {
                    TextField("MM:SS (Optional)", text: $newCommentTimestampStr)
                        .frame(width: 110)
                        .textFieldStyle(.roundedBorder)
                    TextField("Add a comment…", text: $newCommentText)
                        .textFieldStyle(.roundedBorder)
                    Button("Post") {
                        let ts = TimestampFormatter.parseToMilliseconds(newCommentTimestampStr)
                        let body = newCommentText
                        newCommentText = ""
                        Task { await coordinator.postOwnerComment(for: recording, body: body, timestampMs: ts) }
                    }
                    .buttonStyle(.borderedProminent)
                }

                ForEach(coordinator.activeComments) { comment in
                    HStack(alignment: .top) {
                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                Text(comment.authorName).font(.subheadline.weight(.semibold))
                                if let ts = comment.timestampMs {
                                    Button(TimestampFormatter.formatMilliseconds(ts)) {
                                        player?.seek(to: CMTime(seconds: Double(ts) / 1000.0, preferredTimescale: 600))
                                    }
                                    .buttonStyle(.bordered)
                                    .controlSize(.mini)
                                }
                                if comment.recordingVersion != recording.version {
                                    Text("v\(comment.recordingVersion)")
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                            }
                            Text(comment.body).font(.callout)
                        }
                        Spacer()
                        Button("Create Task") {
                            Task {
                                await coordinator.createOwnerTask(
                                    for: recording,
                                    title: comment.body,
                                    priority: .medium,
                                    timestampMs: comment.timestampMs,
                                    relatedCommentID: comment.id
                                )
                            }
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                    }
                    .padding(8)
                    .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 8))
                }
            }
        }
        .veloCard()
    }

    private var questionsPanel: some View {
        VStack(alignment: .leading, spacing: VeloTokens.spaceMD) {
            if recording.publicShareID == nil {
                Text("Publish a share link first to attach interactive questions, polls, or approval prompts.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            } else {
                HStack {
                    Picker("Type", selection: $newQuestionKind) {
                        ForEach(InteractiveQuestionKind.allCases) { k in Text(k.displayName).tag(k) }
                    }
                    .frame(width: 200)
                    TextField("Prompt or decision question…", text: $newQuestionTitle)
                        .textFieldStyle(.roundedBorder)
                    TextField("Options (comma-separated)", text: $newQuestionOptionsCSV)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 190)
                    Button("Add") {
                        let opts = newQuestionOptionsCSV.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
                        let title = newQuestionTitle
                        newQuestionTitle = ""
                        Task { await coordinator.createOwnerQuestion(for: recording, kind: newQuestionKind, title: title, options: opts, timestampMs: nil) }
                    }
                    .buttonStyle(.borderedProminent)
                }

                ForEach(coordinator.activeQuestions) { q in
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text(q.title).font(.subheadline.weight(.semibold))
                            Spacer()
                            Text("\(q.totalResponses) responses").font(.caption).foregroundStyle(.secondary)
                        }
                        ForEach(q.options) { opt in
                            HStack {
                                Text("• \(opt.label)").font(.callout)
                                Spacer()
                                Text("\(opt.voteCount) votes").font(.caption.monospacedDigit())
                            }
                        }
                    }
                    .padding(8)
                    .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 8))
                }
            }
        }
        .veloCard()
    }

    private var tasksPanel: some View {
        VStack(alignment: .leading, spacing: VeloTokens.spaceMD) {
            if recording.publicShareID == nil {
                Text("Publish a share link first to track collaborative action items.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            } else {
                HStack {
                    TextField("New action item…", text: $newTaskTitle)
                        .textFieldStyle(.roundedBorder)
                    Picker("Priority", selection: $newTaskPriority) {
                        ForEach(TaskPriority.allCases) { p in Text(p.rawValue.capitalized).tag(p) }
                    }
                    .frame(width: 130)
                    Button("Add Task") {
                        let t = newTaskTitle
                        newTaskTitle = ""
                        Task { await coordinator.createOwnerTask(for: recording, title: t, priority: newTaskPriority, timestampMs: nil) }
                    }
                    .buttonStyle(.borderedProminent)
                }

                ForEach(coordinator.activeTasks) { task in
                    HStack {
                        Button {
                            Task { await coordinator.toggleTaskCompletion(task, for: recording) }
                        } label: {
                            Image(systemName: task.status == .completed ? "checkmark.circle.fill" : "circle")
                                .foregroundStyle(task.status == .completed ? VeloTokens.successGreen : .secondary)
                        }
                        .buttonStyle(.plain)

                        Text(task.title)
                            .strikethrough(task.status == .completed)
                        Spacer()
                        StatusBadgeView(label: task.priority.rawValue.uppercased(), systemImage: "flag.fill", tint: VeloTokens.accent)
                    }
                    .padding(6)
                }
            }
        }
        .veloCard()
    }

    private var localAIPanel: some View {
        VStack(alignment: .leading, spacing: VeloTokens.spaceMD) {
            HStack {
                Label("100% On-Device Speech & Summaries (Zero Cloud AI Cost)", systemImage: "cpu")
                    .font(.headline)
                Spacer()
                Picker("Language", selection: $coordinator.preferences.preferredTranscriptionLocale) {
                    Text("English (en-US)").tag("en-US")
                    Text("العربية (ar-SA)").tag("ar-SA")
                }
                .frame(width: 180)
                Button(coordinator.isAnalyzingAI ? "Analyzing…" : "Run Local Analysis") {
                    Task { await coordinator.runLocalAIAnalysis(for: recording.id) }
                }
                .buttonStyle(.borderedProminent)
                .disabled(!recording.hasLocalCopy || coordinator.isAnalyzingAI)
            }

            if let ai = recording.aiInsights {
                if let suggested = ai.suggestedTitle, !suggested.isEmpty {
                    HStack {
                        Text("Suggested Title: \(suggested)").font(.subheadline)
                        Button("Apply Title") {
                            editableTitle = suggested
                            Task { await coordinator.renameRecording(recording, newTitle: suggested) }
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                    }
                }
                Text(ai.summary)
                    .font(.callout)
                    .foregroundStyle(.secondary)

                if !ai.chapters.isEmpty {
                    Text("Chapters").font(.subheadline.weight(.semibold))
                    ForEach(ai.chapters) { ch in
                        HStack {
                            Button(TimestampFormatter.formatMilliseconds(ch.timestampMs)) {
                                player?.seek(to: CMTime(seconds: Double(ch.timestampMs) / 1000.0, preferredTimescale: 600))
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.mini)
                            Text(ch.summary).font(.callout).lineLimit(1)
                        }
                    }
                }

                if !ai.transcriptFullText.isEmpty {
                    Text("Transcript (\(ai.engineUsed))").font(.subheadline.weight(.semibold))
                    Text(ai.transcriptFullText)
                        .font(.callout)
                        .textSelection(.enabled)
                        .environment(\.layoutDirection, ai.detectedLocale.hasPrefix("ar") ? .rightToLeft : .leftToRight)
                }
            } else {
                Text("Transcripts and summaries are computed locally on your Mac using Apple Speech and FoundationModels when available. Audio and transcripts are never sent to external AI servers.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
        }
        .veloCard()
    }
}
