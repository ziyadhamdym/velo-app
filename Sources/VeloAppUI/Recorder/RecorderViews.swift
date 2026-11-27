import AppKit
import SwiftUI
#if canImport(VeloDomain)
import VeloDomain
#endif
#if canImport(VeloPlatform)
import VeloPlatform
#endif

/// Recording Configuration Panel (Section 7.4) with display/window/app/region selection,
/// live camera preview, live microphone meter, quality/FPS, cursor/privacy options, and destination.
public struct RecordingConfigPanelView: View {
    @Bindable public var coordinator: AppCoordinator
    @Environment(\.dismiss) private var dismiss
    @State private var sourceModeTab: Int = 0
    @State private var customRegionX: Double = 0.1
    @State private var customRegionY: Double = 0.1
    @State private var customRegionW: Double = 0.8
    @State private var customRegionH: Double = 0.8

    public init(coordinator: AppCoordinator) {
        self.coordinator = coordinator
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: VeloTokens.spaceLG) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("New Screen Recording")
                        .font(.title2.weight(.bold))
                    Text(coordinator.preferences.lastRecordingConfig.source.summaryLabel)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("Refresh Sources") {
                    Task { try? await coordinator.refreshSources() }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }

            Picker("Capture Mode", selection: $sourceModeTab) {
                Text("Display").tag(0)
                Text("Window").tag(1)
                Text("Application").tag(2)
                Text("Custom Region").tag(3)
            }
            .pickerStyle(.segmented)

            sourceSelectorSection

            Divider()

            HStack(alignment: .top, spacing: VeloTokens.spaceXL) {
                // Audio & Quality Column
                VStack(alignment: .leading, spacing: VeloTokens.spaceMD) {
                    Text("Audio & Quality").font(.headline)

                    Toggle("Capture Microphone", isOn: $coordinator.preferences.lastRecordingConfig.audio.captureMicrophone)
                    if coordinator.preferences.lastRecordingConfig.audio.captureMicrophone {
                        Picker("Microphone", selection: Binding(
                            get: { coordinator.preferences.lastRecordingConfig.audio.microphoneDeviceUniqueID ?? "" },
                            set: { coordinator.preferences.lastRecordingConfig.audio.microphoneDeviceUniqueID = $0.isEmpty ? nil : $0 }
                        )) {
                            Text("System Default").tag("")
                            ForEach(coordinator.availableMicrophones) { mic in
                                Text(mic.localizedName).tag(mic.id)
                            }
                        }
                    }

                    Toggle("Capture System Audio", isOn: $coordinator.preferences.lastRecordingConfig.audio.captureSystemAudio)

                    Picker("Resolution", selection: $coordinator.preferences.lastRecordingConfig.quality) {
                        ForEach(VideoQualityPreset.allCases) { preset in
                            Text(preset.displayName).tag(preset)
                        }
                    }

                    Picker("Frame Rate", selection: $coordinator.preferences.lastRecordingConfig.frameRate) {
                        ForEach(FrameRatePreset.allCases) { fps in
                            Text(fps.displayName).tag(fps)
                        }
                    }

                    Picker("Countdown", selection: $coordinator.preferences.lastRecordingConfig.countdown) {
                        ForEach(CountdownDuration.allCases) { cd in
                            Text(cd.displayName).tag(cd)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                // Camera & Enhancements Column
                VStack(alignment: .leading, spacing: VeloTokens.spaceMD) {
                    Text("Camera & Enhancements").font(.headline)

                    Toggle("Include Camera Overlay", isOn: $coordinator.preferences.lastRecordingConfig.camera.isEnabled)

                    if coordinator.preferences.lastRecordingConfig.camera.isEnabled {
                        Picker("Camera", selection: Binding(
                            get: { coordinator.preferences.lastRecordingConfig.camera.deviceUniqueID ?? "" },
                            set: { coordinator.preferences.lastRecordingConfig.camera.deviceUniqueID = $0.isEmpty ? nil : $0 }
                        )) {
                            Text("System Default").tag("")
                            ForEach(coordinator.availableCameras) { camera in
                                Text(camera.localizedName).tag(camera.id)
                            }
                        }
                        Picker("Shape", selection: $coordinator.preferences.lastRecordingConfig.camera.shape) {
                            ForEach(CameraOverlayShape.allCases) { s in Text(s.displayName).tag(s) }
                        }
                        Picker("Corner", selection: $coordinator.preferences.lastRecordingConfig.camera.position) {
                            ForEach(CameraOverlayPosition.allCases) { p in Text(p.displayName).tag(p) }
                        }
                        Toggle("Mirror Camera", isOn: $coordinator.preferences.lastRecordingConfig.camera.isMirrored)
                    }

                    Toggle("Highlight Cursor", isOn: $coordinator.preferences.lastRecordingConfig.cursorEffects.highlightCursor)
                    Toggle("Click Indicators", isOn: $coordinator.preferences.lastRecordingConfig.cursorEffects.showClickIndicators)
                    Toggle("Auto-Zoom on Clicks", isOn: $coordinator.preferences.lastRecordingConfig.cursorEffects.enableAutoZoomOnClicks)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            Divider()

            // Destination & Start Footer
            HStack {
                Picker("Destination", selection: $coordinator.preferences.lastRecordingConfig.destinationProvider) {
                    Text("Local Mac Only").tag(StorageProviderKind.localOnly)
                    if coordinator.connectedGoogleAccount != nil {
                        Text("Google Drive (\(coordinator.preferences.dedicatedGoogleFolderName))").tag(StorageProviderKind.googleDrive)
                    }
                }
                .frame(maxWidth: 320)

                Spacer()

                Button("Cancel") {
                    dismiss()
                }
                .buttonStyle(.bordered)

                Button {
                    Task { await coordinator.startRecordingFlow() }
                } label: {
                    Label("Start Recording", systemImage: "record.circle.fill")
                }
                .buttonStyle(.borderedProminent)
                .tint(VeloTokens.recordingRed)
                .controlSize(.large)
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(VeloTokens.spaceXL)
        .frame(width: 680)
        .task {
            await coordinator.loadQuickCaptureSources(requestPermission: true)
        }
        .overlay(alignment: .top) {
            if let error = coordinator.activeError {
                ErrorRecoveryBannerView(
                    error: error,
                    onRecover: { coordinator.performRecovery($0) },
                    onDismiss: { coordinator.activeError = nil }
                )
                .padding()
            }
        }
    }

    @ViewBuilder
    private var sourceSelectorSection: some View {
        switch sourceModeTab {
        case 0:
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: VeloTokens.spaceMD) {
                    ForEach(coordinator.shareableCatalog.displays) { disp in
                        let isSelected = isDisplaySelected(disp.id)
                        Button {
                            coordinator.preferences.lastRecordingConfig.source = .entireDisplay(
                                displayID: disp.id,
                                displayName: disp.name,
                                width: disp.width,
                                height: disp.height
                            )
                        } label: {
                            VStack(alignment: .leading, spacing: 4) {
                                Label(disp.name, systemImage: "display")
                                    .font(.subheadline.weight(.semibold))
                                Text("\(disp.width) × \(disp.height)")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            .padding(VeloTokens.spaceMD)
                            .frame(width: 180, alignment: .leading)
                            .background(
                                RoundedRectangle(cornerRadius: VeloTokens.radiusSM)
                                    .fill(isSelected ? VeloTokens.accent.opacity(0.16) : Color.primary.opacity(0.05))
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: VeloTokens.radiusSM)
                                    .strokeBorder(isSelected ? VeloTokens.accent : Color.clear, lineWidth: 2)
                            )
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        case 1:
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 6) {
                    ForEach(coordinator.shareableCatalog.windows) { win in
                        Button {
                            coordinator.preferences.lastRecordingConfig.source = .window(
                                windowID: win.id,
                                windowTitle: win.title,
                                bundleIdentifier: win.bundleIdentifier,
                                appName: win.appName
                            )
                        } label: {
                            HStack {
                                Image(systemName: "macwindow")
                                Text(win.title.isEmpty ? win.appName : "\(win.appName) — \(win.title)")
                                    .lineLimit(1)
                                Spacer()
                                Text("\(Int(win.frame.width))×\(Int(win.frame.height))")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            .padding(8)
                            .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 6))
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .frame(height: 120)
        case 2:
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 6) {
                    ForEach(coordinator.shareableCatalog.applications) { app in
                        Button {
                            let dispID = coordinator.shareableCatalog.displays.first?.id ?? 0
                            coordinator.preferences.lastRecordingConfig.source = .application(
                                bundleIdentifier: app.bundleIdentifier,
                                appName: app.appName,
                                displayID: dispID
                            )
                        } label: {
                            HStack {
                                Image(systemName: "app.dashed")
                                Text(app.appName)
                                Spacer()
                                Text(app.bundleIdentifier)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            .padding(8)
                            .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 6))
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .frame(height: 120)
        default:
            VStack(alignment: .leading, spacing: VeloTokens.spaceSM) {
                HStack(spacing: VeloTokens.spaceMD) {
                    LabeledContent("X") { Slider(value: $customRegionX, in: 0...0.8) }
                    LabeledContent("Y") { Slider(value: $customRegionY, in: 0...0.8) }
                    LabeledContent("Width") { Slider(value: $customRegionW, in: 0.2...1.0) }
                    LabeledContent("Height") { Slider(value: $customRegionH, in: 0.2...1.0) }
                }
                Button("Apply Custom Region on Main Display") {
                    if let disp = coordinator.shareableCatalog.displays.first {
                        let norm = NormalizedRect(x: customRegionX, y: customRegionY, width: customRegionW, height: customRegionH)
                        let pw = Int(Double(disp.width) * norm.width)
                        let ph = Int(Double(disp.height) * norm.height)
                        coordinator.preferences.lastRecordingConfig.source = .customRegion(
                            displayID: disp.id,
                            displayName: disp.name,
                            normalizedRect: norm,
                            pixelWidth: pw,
                            pixelHeight: ph
                        )
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
        }
    }

    private func isDisplaySelected(_ id: UInt32) -> Bool {
        if case .entireDisplay(let selID, _, _, _) = coordinator.preferences.lastRecordingConfig.source {
            return selID == id
        }
        return false
    }
}

/// Floating Liquid Glass Recording Controls HUD (Section 8.4).
/// Excluded from captured video (`sharingType = .none` + ScreenCaptureKit window filter).
/// Interactive transparent screen overlay capturing live annotations (Pen, Arrow, Rectangle, Circle, Highlighter, Laser)
/// and forwarding normalized strokes directly into `FrameCompositor` so they appear in the finalized MP4!
public struct LiveAnnotationCanvasView: View {
    @Bindable public var coordinator: AppCoordinator
    @State private var activePoints: [NormalizedPoint] = []

    public init(coordinator: AppCoordinator) {
        self.coordinator = coordinator
    }

    public var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .top) {
                Canvas { context, size in
                    for stroke in coordinator.liveAnnotationStrokes {
                        drawStroke(stroke.points, tool: stroke.tool, size: size, in: &context)
                    }
                    if !activePoints.isEmpty {
                        drawStroke(activePoints, tool: coordinator.activeAnnotationTool, size: size, in: &context)
                    }
                }
                .gesture(
                    DragGesture(minimumDistance: 1)
                        .onChanged { value in
                            guard geo.size.width > 0, geo.size.height > 0 else { return }
                            let pt = NormalizedPoint(
                                x: value.location.x / geo.size.width,
                                y: value.location.y / geo.size.height
                            )
                            activePoints.append(pt)
                        }
                        .onEnded { _ in
                            guard !activePoints.isEmpty else { return }
                            let stroke = AnnotationStroke(
                                tool: coordinator.activeAnnotationTool,
                                points: activePoints,
                                colorHex: coordinator.activeAnnotationColorHex
                            )
                            coordinator.appendLiveAnnotationStroke(stroke)
                            activePoints.removeAll()
                        }
                )

                // Floating Annotation Tool Picker Pill
                HStack(spacing: VeloTokens.spaceSM) {
                    ForEach(AnnotationToolKind.allCases) { tool in
                        Button(tool.displayName) {
                            coordinator.activeAnnotationTool = tool
                        }
                        .buttonStyle(.bordered)
                        .tint(coordinator.activeAnnotationTool == tool ? VeloTokens.accent : .primary)
                        .controlSize(.small)
                    }
                    Button("Clear") { coordinator.clearLiveAnnotations() }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    Button("Done Drawing") { coordinator.isAnnotationModeEnabled = false }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                }
                .padding(8)
                .veloFloatingSurface(cornerRadius: VeloTokens.radiusPill)
                .padding(.top, 36)
            }
        }
    }

    private func drawStroke(
        _ points: [NormalizedPoint],
        tool: AnnotationToolKind,
        size: CGSize,
        in context: inout GraphicsContext
    ) {
        guard let first = points.first else { return }
        var path = Path()
        let mapped = points.map { CGPoint(x: $0.x * size.width, y: $0.y * size.height) }

        switch tool {
        case .pen, .highlight, .laserPointer:
            path.move(to: mapped[0])
            for pt in mapped.dropFirst() { path.addLine(to: pt) }
        case .rectangle:
            if let last = mapped.last {
                path.addRect(CGRect(
                    x: min(mapped[0].x, last.x),
                    y: min(mapped[0].y, last.y),
                    width: abs(last.x - mapped[0].x),
                    height: abs(last.y - mapped[0].y)
                ))
            }
        case .circle:
            if let last = mapped.last {
                path.addEllipse(in: CGRect(
                    x: min(mapped[0].x, last.x),
                    y: min(mapped[0].y, last.y),
                    width: abs(last.x - mapped[0].x),
                    height: abs(last.y - mapped[0].y)
                ))
            }
        case .arrow:
            if let last = mapped.last {
                path.move(to: mapped[0])
                path.addLine(to: last)
            }
        }
        _ = first
        context.stroke(
            path,
            with: .color(tool == .highlight ? .yellow.opacity(0.45) : .red),
            lineWidth: tool == .highlight ? 14 : 4
        )
    }
}

private enum RecorderPalette {
    static let background = Color(red: 0.031, green: 0.031, blue: 0.039) // Pure obsidian black (#08080A)
    static let panel = Color(red: 0.13, green: 0.13, blue: 0.15)       // Dark circular button surface (#212126)
    static let panelActive = Color(red: 0.20, green: 0.20, blue: 0.23) // Active pill/circle surface
    static let cardSurface = Color(red: 0.08, green: 0.085, blue: 0.105)
    static let text = Color.white
    static let muted = Color.white.opacity(0.62)
    static let red = Color(red: 1.0, green: 0.23, blue: 0.19)          // Crisp iOS/macOS recording red (#FF3B30)
    static let redWell = Color(red: 0.26, green: 0.065, blue: 0.075)   // Deep crimson circle (#421013)
    static let mint = Color(red: 0.32, green: 0.87, blue: 0.66)
    static let border = Color.white.opacity(0.10)
}

struct QuickRecorderPanelView: View {
    @Bindable var coordinator: AppCoordinator
    var close: (() -> Void)?
    var openLibrary: (() -> Void)?

    private var config: RecordingConfiguration { coordinator.preferences.lastRecordingConfig }

    private var displaySources: [CaptureSourceSelection] {
        coordinator.shareableCatalog.displays.map {
            .entireDisplay(displayID: $0.id, displayName: $0.name, width: $0.width, height: $0.height)
        }
    }

    private var windowSources: [CaptureSourceSelection] {
        coordinator.shareableCatalog.windows.map {
            .window(windowID: $0.id, windowTitle: $0.title, bundleIdentifier: $0.bundleIdentifier, appName: $0.appName)
        }
    }

    private var allSources: [CaptureSourceSelection] {
        displaySources + windowSources
    }

    private var selectedSource: CaptureSourceSelection? {
        allSources.first {
            switch ($0, config.source) {
            case let (.entireDisplay(id, _, _, _), .entireDisplay(selectedID, _, _, _)):
                return id == selectedID
            case let (.window(id, _, bundleID, _), .window(selectedID, _, selectedBundleID, _)):
                return id == selectedID && bundleID == selectedBundleID
            default:
                return false
            }
        } ?? displaySources.first
    }

    private var compactSourceLabel: String {
        guard let source = selectedSource else {
            return coordinator.permissions.screenRecording == .granted ? "Select Screen" : "Grant Screen Access"
        }
        switch source {
        case .entireDisplay(_, let name, _, _):
            return name
        case .window(_, let title, _, let appName):
            return title.isEmpty ? appName : "\(appName) — \(title)"
        case .application(_, let appName, _):
            return appName
        case .customRegion(_, let name, _, _, _):
            return "Region • \(name)"
        }
    }

    private var selectedCameraDescriptor: MediaInputDeviceDescriptor? {
        if let id = config.camera.deviceUniqueID, !id.isEmpty {
            return coordinator.availableCameras.first(where: { $0.id == id })
        }
        return coordinator.availableCameras.first
    }

    var body: some View {
        Group {
            switch coordinator.popupMode {
            case .recorder:
                recorderCapsuleBody
            case .videos:
                PopupVideosShelfView(
                    coordinator: coordinator,
                    backToRecorder: { coordinator.popupMode = .recorder },
                    openFullStudio: { recordingID in
                        if let recordingID {
                            coordinator.openFullLibraryWindow(selecting: recordingID)
                        } else if let openLibrary {
                            openLibrary()
                        } else {
                            coordinator.openFullLibraryWindow()
                        }
                    },
                    close: close
                )
            }
        }
        .environment(\.colorScheme, .dark)
        .task {
            await coordinator.loadQuickCaptureSources(requestPermission: coordinator.permissions.screenRecording == .notDetermined)
            await coordinator.syncIdlePreviewSessions()
        }
        .onChange(of: coordinator.isReadyToRecord) { _, ready in
            if ready {
                Task {
                    await coordinator.loadQuickCaptureSources()
                    await coordinator.syncIdlePreviewSessions()
                }
            }
        }
    }

    private var recorderCapsuleBody: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 16) {
                // Left Column: Status + Title + Screen Selector + 4 Circular Controls
                VStack(alignment: .leading, spacing: 9) {
                    topMetaRow

                    Text(coordinator.plannedRecordingTitle)
                        .font(.system(size: 25, weight: .bold))
                        .tracking(-0.4)
                        .foregroundStyle(RecorderPalette.text)
                        .lineLimit(1)

                    screenAndCloudRow

                    circularControlsRow
                        .padding(.top, 2)
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                // Right Column: Live Rounded Camera Card (matches reference design)
                liveCameraPreviewCard
            }

            if let error = coordinator.activeError {
                ErrorRecoveryBannerView(
                    error: error,
                    onRecover: { coordinator.performRecovery($0) },
                    onDismiss: { coordinator.activeError = nil }
                )
            }
        }
        .padding(14)
        .frame(width: 392)
        .foregroundStyle(RecorderPalette.text)
        .background(RecorderPalette.background, in: RoundedRectangle(cornerRadius: 28, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 28, style: .continuous)
                .strokeBorder(RecorderPalette.border, lineWidth: 1)
                .allowsHitTesting(false)
        }
    }

    private var topMetaRow: some View {
        HStack(spacing: 7) {
            Circle()
                .fill(RecorderPalette.red)
                .frame(width: 9, height: 9)
                .accessibilityHidden(true)

            Text("00:00")
                .font(.system(size: 13, weight: .semibold, design: .monospaced))
                .foregroundStyle(RecorderPalette.text.opacity(0.88))

            Spacer(minLength: 4)

            // Separate entry point to view saved recordings & links without cluttering the recorder
            Button {
                coordinator.popupMode = .videos
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "film.stack")
                        .font(.system(size: 11, weight: .semibold))
                    if !coordinator.recordings.isEmpty {
                        Text("\(coordinator.recordings.count)")
                            .font(.system(size: 10, weight: .bold, design: .rounded))
                    }
                }
                .foregroundStyle(RecorderPalette.muted)
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(RecorderPalette.panel, in: Capsule())
            }
            .buttonStyle(.plain)
            .help("Open My Videos")

            if let close {
                Button(action: close) {
                    Image(systemName: "xmark")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(RecorderPalette.muted)
                        .frame(width: 22, height: 22)
                        .background(RecorderPalette.panel, in: Circle())
                }
                .buttonStyle(.plain)
                .keyboardShortcut(.cancelAction)
                .help("Hide popup")
            }
        }
    }

    private var screenAndCloudRow: some View {
        HStack(spacing: 6) {
            if coordinator.isRefreshingSources {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.mini)
                    Text("Loading screens…")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(RecorderPalette.muted)
                }
                .padding(.horizontal, 9)
                .padding(.vertical, 5)
                .background(RecorderPalette.panel, in: Capsule())
            } else if allSources.isEmpty {
                Button {
                    Task { await coordinator.loadQuickCaptureSources(requestPermission: true) }
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "display")
                            .font(.system(size: 11, weight: .semibold))
                        Text("Choose Screen…")
                            .font(.system(size: 11, weight: .semibold))
                    }
                    .foregroundStyle(RecorderPalette.text)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(RecorderPalette.panelActive, in: Capsule())
                }
                .buttonStyle(.plain)
            } else {
                Menu {
                    Section("Screens") {
                        ForEach(displaySources, id: \.self) { src in
                            Button {
                                coordinator.preferences.lastRecordingConfig.source = src
                                Task { await coordinator.savePreferences() }
                            } label: {
                                if src == selectedSource {
                                    Label(src.summaryLabel, systemImage: "checkmark")
                                } else {
                                    Text(src.summaryLabel)
                                }
                            }
                        }
                    }
                    if !windowSources.isEmpty {
                        Section("Specific Window") {
                            ForEach(windowSources, id: \.self) { src in
                                Button {
                                    coordinator.preferences.lastRecordingConfig.source = src
                                    Task { await coordinator.savePreferences() }
                                } label: {
                                    if src == selectedSource {
                                        Label(src.summaryLabel, systemImage: "checkmark")
                                    } else {
                                        Text(src.summaryLabel)
                                    }
                                }
                            }
                        }
                    }
                    Divider()
                    Button("Refresh Screens & Windows") {
                        Task { await coordinator.loadQuickCaptureSources(requestPermission: true) }
                    }
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: isWindowSourceSelected ? "macwindow" : "display")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(RecorderPalette.mint)
                        Text(compactSourceLabel)
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(RecorderPalette.text)
                            .lineLimit(1)
                        Image(systemName: "chevron.down")
                            .font(.system(size: 8.5, weight: .bold))
                            .foregroundStyle(RecorderPalette.muted)
                    }
                    .padding(.horizontal, 9)
                    .padding(.vertical, 5)
                    .background(RecorderPalette.panel, in: Capsule())
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize(horizontal: false, vertical: true)
            }

            cloudStatusPill
        }
    }

    @ViewBuilder
    private var cloudStatusPill: some View {
        if coordinator.connectedGoogleAccount == nil || coordinator.isGoogleSessionExpired {
            Button {
                Task { await coordinator.connectGoogleDrive() }
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "icloud.and.arrow.up")
                        .font(.system(size: 10, weight: .semibold))
                    Text(coordinator.isConnectingDrive ? "…" : "Drive")
                        .font(.system(size: 10.5, weight: .semibold))
                }
                .foregroundStyle(RecorderPalette.mint)
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(RecorderPalette.mint.opacity(0.14), in: Capsule())
            }
            .buttonStyle(.plain)
            .disabled(coordinator.isConnectingDrive)
            .help("Connect Google Drive for automatic Velo share links")
        } else {
            Button {
                let next = !coordinator.uploadsNewRecordings
                coordinator.preferences.lastRecordingConfig.destinationProvider = next ? .googleDrive : .localOnly
                coordinator.preferences.lastRecordingConfig.autoUploadWhenConnected = next
                if next {
                    coordinator.preferences.lastRecordingConfig.defaultSharingVisibility = .anyoneWithLink
                }
                Task { await coordinator.savePreferences() }
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: coordinator.uploadsNewRecordings ? "link.icloud.fill" : "internaldrive")
                        .font(.system(size: 10, weight: .semibold))
                    Text(coordinator.uploadsNewRecordings ? "Auto Link" : "Local")
                        .font(.system(size: 10.5, weight: .semibold))
                }
                .foregroundStyle(coordinator.uploadsNewRecordings ? RecorderPalette.mint : RecorderPalette.muted)
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(
                    coordinator.uploadsNewRecordings ? RecorderPalette.mint.opacity(0.14) : RecorderPalette.panel,
                    in: Capsule()
                )
            }
            .buttonStyle(.plain)
            .help(coordinator.uploadsNewRecordings
                  ? "Auto-uploads to Google Drive & copies your branded Velo link on stop"
                  : "Saving locally only — click to enable automatic Google Drive + Velo link")
        }
    }

    private var circularControlsRow: some View {
        HStack(spacing: 10) {
            // 1. Start Recording Circle Button
            Button {
                if let selectedSource {
                    coordinator.preferences.lastRecordingConfig.source = selectedSource
                }
                Task {
                    await coordinator.startRecordingFlow(
                        sharingVisibility: coordinator.uploadsNewRecordings ? .anyoneWithLink : .privateAccess
                    )
                }
            } label: {
                ZStack {
                    Circle()
                        .fill(RecorderPalette.redWell)
                        .frame(width: 44, height: 44)
                    if coordinator.isPreparingRecording {
                        ProgressView().controlSize(.small)
                    } else {
                        Circle()
                            .fill(RecorderPalette.red)
                            .frame(width: 18, height: 18)
                    }
                }
            }
            .buttonStyle(.plain)
            .keyboardShortcut(.defaultAction)
            .disabled(!coordinator.isReadyToRecord || coordinator.isPreparingRecording)
            .help("Start Recording")

            // 2. System Audio Toggle Circle Button
            let sysAudioOn = config.audio.captureSystemAudio
            Button {
                coordinator.preferences.lastRecordingConfig.audio.captureSystemAudio.toggle()
                Task { await coordinator.savePreferences() }
            } label: {
                ZStack {
                    Circle()
                        .fill(sysAudioOn ? RecorderPalette.panelActive : RecorderPalette.panel.opacity(0.65))
                        .frame(width: 44, height: 44)
                    Image(systemName: sysAudioOn ? "speaker.wave.2.fill" : "speaker.slash.fill")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(sysAudioOn ? RecorderPalette.text : RecorderPalette.muted)
                }
            }
            .buttonStyle(.plain)
            .help(sysAudioOn ? "System Audio: On (Click to mute)" : "System Audio: Off (Click to capture)")

            // 3. Microphone Picker & Toggle Circle Button (with live voice level ring)
            microphoneCircleMenu

            // 4. Camera Picker & Toggle Circle Button (Mac + iPhone Continuity Camera)
            cameraCircleMenu
        }
    }

    private var microphoneCircleMenu: some View {
        let micOn = config.audio.captureMicrophone
        let selectedMicID = config.audio.microphoneDeviceUniqueID ?? ""
        let levelBoost = micOn ? CGFloat(min(max(coordinator.liveMicrophoneLevel, 0), 1)) : 0

        return Menu {
            Button {
                Task { await coordinator.selectMicrophoneInput(enabled: true, deviceUniqueID: nil) }
            } label: {
                if micOn && selectedMicID.isEmpty {
                    Label("System Default Microphone", systemImage: "checkmark")
                } else {
                    Text("System Default Microphone")
                }
            }

            ForEach(coordinator.availableMicrophones) { mic in
                Button {
                    Task { await coordinator.selectMicrophoneInput(enabled: true, deviceUniqueID: mic.id) }
                } label: {
                    let labelText = mic.isContinuityCamera ? "iPhone • \(mic.localizedName)" : mic.localizedName
                    if micOn && selectedMicID == mic.id {
                        Label(labelText, systemImage: "checkmark")
                    } else {
                        Label(labelText, systemImage: mic.isContinuityCamera ? "iphone" : "mic")
                    }
                }
            }

            Divider()

            Button {
                Task { await coordinator.selectMicrophoneInput(enabled: false, deviceUniqueID: config.audio.microphoneDeviceUniqueID) }
            } label: {
                if !micOn {
                    Label("Microphone Off", systemImage: "checkmark")
                } else {
                    Label("Turn Microphone Off", systemImage: "mic.slash")
                }
            }
        } label: {
            ZStack(alignment: .bottomTrailing) {
                ZStack {
                    Circle()
                        .fill(micOn ? RecorderPalette.panelActive : RecorderPalette.panel.opacity(0.65))
                        .frame(width: 44, height: 44)
                    if micOn && levelBoost > 0.04 {
                        Circle()
                            .strokeBorder(RecorderPalette.mint.opacity(0.85), lineWidth: 2)
                            .frame(width: 44, height: 44)
                    }
                    Image(systemName: micOn ? "mic.fill" : "mic.slash.fill")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(micOn ? RecorderPalette.text : RecorderPalette.muted)
                }
                Circle()
                    .fill(RecorderPalette.background)
                    .frame(width: 14, height: 14)
                    .overlay {
                        Image(systemName: "chevron.down")
                            .font(.system(size: 7.5, weight: .bold))
                            .foregroundStyle(RecorderPalette.muted)
                    }
            }
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("Choose Microphone or Mute")
    }

    private var cameraCircleMenu: some View {
        let camOn = config.camera.isEnabled
        let selectedCamID = config.camera.deviceUniqueID ?? ""
        let usingIPhone = camOn && (selectedCameraDescriptor?.isContinuityCamera == true)

        return Menu {
            Button {
                Task { await coordinator.selectCameraInput(enabled: true, deviceUniqueID: nil) }
            } label: {
                if camOn && selectedCamID.isEmpty {
                    Label("System Default Camera", systemImage: "checkmark")
                } else {
                    Text("System Default Camera")
                }
            }

            ForEach(coordinator.availableCameras) { cam in
                Button {
                    Task { await coordinator.selectCameraInput(enabled: true, deviceUniqueID: cam.id) }
                } label: {
                    let displayTitle = cam.isContinuityCamera ? "\(cam.localizedName) (iPhone)" : cam.localizedName
                    if camOn && selectedCamID == cam.id {
                        Label(displayTitle, systemImage: "checkmark")
                    } else {
                        Label(displayTitle, systemImage: cam.isContinuityCamera ? "iphone" : "video")
                    }
                }
            }

            Divider()

            Toggle("Mirror Camera", isOn: Binding(
                get: { config.camera.isMirrored },
                set: {
                    coordinator.preferences.lastRecordingConfig.camera.isMirrored = $0
                    Task { await coordinator.savePreferences() }
                }
            ))

            Button("Refresh / Find iPhone Camera") {
                coordinator.refreshPermissionsAndDevices()
                Task { await coordinator.syncIdlePreviewSessions() }
            }

            Divider()

            Button {
                Task { await coordinator.selectCameraInput(enabled: false, deviceUniqueID: config.camera.deviceUniqueID) }
            } label: {
                if !camOn {
                    Label("Camera Off", systemImage: "checkmark")
                } else {
                    Label("Turn Camera Off", systemImage: "video.slash")
                }
            }
        } label: {
            ZStack(alignment: .bottomTrailing) {
                ZStack {
                    Circle()
                        .fill(camOn ? RecorderPalette.panelActive : RecorderPalette.panel.opacity(0.65))
                        .frame(width: 44, height: 44)
                    Image(systemName: !camOn ? "video.slash.fill" : (usingIPhone ? "iphone" : "video.fill"))
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(camOn ? RecorderPalette.text : RecorderPalette.muted)
                }
                Circle()
                    .fill(RecorderPalette.background)
                    .frame(width: 14, height: 14)
                    .overlay {
                        Image(systemName: "chevron.down")
                            .font(.system(size: 7.5, weight: .bold))
                            .foregroundStyle(RecorderPalette.muted)
                    }
            }
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("Choose Mac or iPhone Camera")
    }

    private var liveCameraPreviewCard: some View {
        ZStack(alignment: .bottomLeading) {
            RoundedRectangle(cornerRadius: 22, style: .continuous)
                .fill(RecorderPalette.panel)

            if config.camera.isEnabled && coordinator.permissions.camera == .granted {
                CameraPreviewLayerView(
                    session: coordinator.recorder.cameraService.previewSession,
                    isMirrored: config.camera.isMirrored
                )
                if selectedCameraDescriptor?.isContinuityCamera == true {
                    HStack(spacing: 3) {
                        Image(systemName: "iphone")
                            .font(.system(size: 9, weight: .bold))
                        Text("iPhone")
                            .font(.system(size: 9, weight: .bold))
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 3)
                    .background(.black.opacity(0.55), in: Capsule())
                    .padding(7)
                }
            } else {
                Button {
                    Task { await coordinator.selectCameraInput(enabled: true, deviceUniqueID: config.camera.deviceUniqueID) }
                } label: {
                    VStack(spacing: 6) {
                        Image(systemName: "video.slash.fill")
                            .font(.system(size: 20, weight: .medium))
                            .foregroundStyle(RecorderPalette.muted)
                        Text("Camera Off")
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(RecorderPalette.muted)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                .buttonStyle(.plain)
                .help("Click to turn camera on")
            }
        }
        .frame(width: 116, height: 132)
        .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 22, style: .continuous)
                .strokeBorder(Color.white.opacity(0.08), lineWidth: 1)
                .allowsHitTesting(false)
        }
    }

    private var isWindowSourceSelected: Bool {
        if case .window = selectedSource { return true }
        return false
    }
}

/// Dedicated separate Videos shelf accessible from the popup so your recordings, file locations,
/// and branded Velo share links live in their own clean space without cluttering the recorder.
private struct PopupVideosShelfView: View {
    @Bindable var coordinator: AppCoordinator
    var backToRecorder: () -> Void
    var openFullStudio: (UUID?) -> Void
    var close: (() -> Void)?
    @Environment(\.openURL) private var openURL

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Button(action: backToRecorder) {
                    HStack(spacing: 4) {
                        Image(systemName: "chevron.left")
                            .font(.system(size: 11, weight: .bold))
                        Text("Recorder")
                            .font(.system(size: 12, weight: .semibold))
                    }
                    .foregroundStyle(RecorderPalette.text)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(RecorderPalette.panel, in: Capsule())
                }
                .buttonStyle(.plain)

                Spacer()

                Text("My Videos")
                    .font(.system(size: 14, weight: .bold))
                    .foregroundStyle(RecorderPalette.text)

                Spacer()

                Button {
                    openFullStudio(coordinator.selectedRecordingID)
                } label: {
                    HStack(spacing: 4) {
                        Text("Studio")
                            .font(.system(size: 11.5, weight: .semibold))
                        Image(systemName: "arrow.up.right.square")
                            .font(.system(size: 11, weight: .semibold))
                    }
                    .foregroundStyle(RecorderPalette.mint)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 5)
                    .background(RecorderPalette.mint.opacity(0.14), in: Capsule())
                }
                .buttonStyle(.plain)
                .help("Open full Library & Collaboration Studio")

                SettingsLink {
                    Image(systemName: "gearshape.fill")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(RecorderPalette.muted)
                        .frame(width: 26, height: 26)
                        .background(RecorderPalette.panel, in: Circle())
                }
                .buttonStyle(.plain)
                .help("Settings")

                if let close {
                    Button(action: close) {
                        Image(systemName: "xmark")
                            .font(.system(size: 10, weight: .bold))
                            .foregroundStyle(RecorderPalette.muted)
                            .frame(width: 24, height: 24)
                            .background(RecorderPalette.panel, in: Circle())
                    }
                    .buttonStyle(.plain)
                }
            }

            if coordinator.recordings.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "film.stack")
                        .font(.system(size: 26))
                        .foregroundStyle(RecorderPalette.muted)
                    Text("No videos yet")
                        .font(.system(size: 14, weight: .semibold))
                    Text("Start a recording and your Google Drive + Velo share links will appear here.")
                        .font(.system(size: 11.5))
                        .foregroundStyle(RecorderPalette.muted)
                        .multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 28)
            } else {
                ScrollView {
                    LazyVStack(spacing: 8) {
                        ForEach(coordinator.recordings.prefix(15)) { rec in
                            videoCard(for: rec)
                        }
                    }
                }
                .frame(maxHeight: 290)
            }
        }
        .padding(14)
        .frame(width: 416)
        .foregroundStyle(RecorderPalette.text)
        .background(RecorderPalette.background, in: RoundedRectangle(cornerRadius: 26, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 26, style: .continuous)
                .strokeBorder(RecorderPalette.border, lineWidth: 1)
                .allowsHitTesting(false)
        }
    }

    private func videoCard(for rec: Recording) -> some View {
        HStack(spacing: 10) {
            ZStack(alignment: .bottomTrailing) {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(RecorderPalette.panel)
                    .frame(width: 76, height: 48)
                if let thumb = rec.thumbnailPath, let img = NSImage(contentsOfFile: thumb) {
                    Image(nsImage: img)
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                        .frame(width: 76, height: 48)
                        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                } else {
                    Image(systemName: "play.fill")
                        .font(.system(size: 13))
                        .foregroundStyle(RecorderPalette.muted)
                        .frame(width: 76, height: 48)
                }
                Text(TimestampFormatter.formatDurationSeconds(rec.durationSeconds))
                    .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 4)
                    .padding(.vertical, 1.5)
                    .background(.black.opacity(0.72), in: RoundedRectangle(cornerRadius: 4))
                    .padding(4)
            }
            .onTapGesture { openFullStudio(rec.id) }

            VStack(alignment: .leading, spacing: 3) {
                Text(rec.title)
                    .font(.system(size: 13, weight: .semibold))
                    .lineLimit(1)

                HStack(spacing: 5) {
                    Image(systemName: rec.hasCloudCopy ? "icloud.fill" : "laptopcomputer")
                        .font(.system(size: 9.5))
                        .foregroundStyle(rec.brandedShareURL != nil ? RecorderPalette.mint : RecorderPalette.muted)
                    Text(locationSubtitle(for: rec))
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(rec.brandedShareURL != nil ? RecorderPalette.mint : RecorderPalette.muted)
                        .lineLimit(1)
                }

                if let prog = coordinator.uploadProgressByID[rec.id] {
                    ProgressView(value: prog.fractionCompleted)
                        .tint(RecorderPalette.mint)
                        .controlSize(.mini)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            HStack(spacing: 6) {
                if let shareLink = rec.brandedShareURL, let url = URL(string: shareLink) {
                    iconPillButton("link", tint: RecorderPalette.mint, help: "Copy Velo Share Link") {
                        coordinator.copyShareLink(for: rec)
                    }
                    iconPillButton("arrow.up.right", tint: RecorderPalette.text, help: "Open Velo Viewer") {
                        openURL(url)
                    }
                } else if !rec.uploadState.isPendingOrActive {
                    iconPillButton("icloud.and.arrow.up", tint: RecorderPalette.mint, help: "Upload to Google Drive & Get Velo Link") {
                        Task {
                            if coordinator.connectedGoogleAccount == nil || coordinator.isGoogleSessionExpired {
                                await coordinator.connectGoogleDrive()
                            }
                            var publicRec = rec
                            publicRec.sharingVisibility = .anyoneWithLink
                            await coordinator.updateSharingMode(publicRec, visibility: .anyoneWithLink)
                        }
                    }
                }

                if let localPath = rec.localFilePath, FileManager.default.fileExists(atPath: localPath) {
                    iconPillButton("folder", tint: RecorderPalette.muted, help: "Show in Finder") {
                        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: localPath)])
                    }
                } else if let driveURLStr = rec.providerWebViewURL, let driveURL = URL(string: driveURLStr) {
                    iconPillButton("externaldrive.badge.icloud", tint: RecorderPalette.muted, help: "Show in Google Drive") {
                        openURL(driveURL)
                    }
                }
            }
        }
        .padding(9)
        .background(RecorderPalette.cardSurface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(Color.white.opacity(0.06), lineWidth: 1)
        }
    }

    private func iconPillButton(_ systemImage: String, tint: Color, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(tint)
                .frame(width: 28, height: 28)
                .background(RecorderPalette.panel, in: Circle())
        }
        .buttonStyle(.plain)
        .help(help)
    }

    private func locationSubtitle(for rec: Recording) -> String {
        switch rec.uploadState {
        case .shared:
            return "Google Drive • Velo Link Ready"
        case .uploading(let sent, let total):
            let pct = total > 0 ? Int((Double(sent) / Double(total)) * 100) : 0
            return "Uploading to Drive (\(pct)%)"
        case .queued, .preparingUpload:
            return "Preparing Drive upload…"
        case .uploaded, .applyingPermissions, .publishingLink:
            return "Creating Velo link…"
        case .failed:
            return "Upload paused • Saved on Mac"
        default:
            return "Saved on this Mac"
        }
    }
}

/// Active Recording Floating Black Capsule HUD — directly modeled on the sleek rounded pill design:
/// Red dot + elapsed timer, bold `Record N` title, 4 circular buttons (Stop, Pause, Mic, Camera),
/// and the live rounded camera preview card on the right.
public struct FloatingRecordingHUDView: View {
    @Bindable public var coordinator: AppCoordinator

    public init(coordinator: AppCoordinator) {
        self.coordinator = coordinator
    }

    private var state: RecordingLifecycleState { coordinator.recordingStateMachine.state }
    private var isPaused: Bool { if case .paused = state { true } else { false } }
    private var isCapturing: Bool {
        switch state {
        case .recording, .paused: true
        default: false
        }
    }

    public var body: some View {
        HStack(spacing: 16) {
            VStack(alignment: .leading, spacing: 9) {
                HStack(spacing: 7) {
                    Circle()
                        .fill(isPaused ? VeloTokens.warningAmber : RecorderPalette.red)
                        .frame(width: 10, height: 10)
                        .accessibilityHidden(true)
                    Text(statusTimerText)
                        .font(.system(size: 14, weight: .semibold, design: .monospaced))
                        .foregroundStyle(RecorderPalette.text.opacity(0.92))
                }

                Text(hudHeading)
                    .font(.system(size: 26, weight: .bold))
                    .tracking(-0.4)
                    .foregroundStyle(RecorderPalette.text)
                    .lineLimit(1)

                HStack(spacing: 10) {
                    // 1. Stop & Save (Crimson circle with bright red rounded square)
                    Button {
                        Task { await coordinator.stopRecording() }
                    } label: {
                        ZStack {
                            Circle()
                                .fill(RecorderPalette.redWell)
                                .frame(width: 44, height: 44)
                            RoundedRectangle(cornerRadius: 4, style: .continuous)
                                .fill(RecorderPalette.red)
                                .frame(width: 15, height: 15)
                        }
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Stop and save")
                    .help("Stop & Upload to Google Drive")

                    // 2. Pause / Resume
                    circleControl(
                        title: isPaused ? "Resume" : "Pause",
                        icon: isPaused ? "play.fill" : "pause.fill",
                        isActive: !isPaused
                    ) {
                        coordinator.togglePauseResume()
                    }

                    // 3. Microphone Mute / Unmute (+ right-click to switch mic)
                    let micMuted = coordinator.liveRecordingConfiguration?.audio.isMicrophoneMuted == true
                    let hasMic = coordinator.liveRecordingConfiguration?.audio.captureMicrophone == true
                    circleControl(
                        title: micMuted ? "Unmute microphone" : "Mute microphone",
                        icon: (micMuted || !hasMic) ? "mic.slash.fill" : "mic.fill",
                        isActive: hasMic && !micMuted
                    ) {
                        coordinator.toggleMicrophoneDuringRecording()
                    }
                    .disabled(!hasMic)
                    .contextMenu {
                        ForEach(coordinator.availableMicrophones) { mic in
                            Button(mic.isContinuityCamera ? "iPhone • \(mic.localizedName)" : mic.localizedName) {
                                Task { await coordinator.selectMicrophoneInput(enabled: true, deviceUniqueID: mic.id) }
                            }
                        }
                    }

                    // 4. Camera On / Off (+ right-click to switch between Mac & iPhone camera live!)
                    circleControl(
                        title: coordinator.isLiveCameraOn ? "Turn camera off" : "Turn camera on",
                        icon: coordinator.isLiveCameraOn ? "video.fill" : "video.slash.fill",
                        isActive: coordinator.isLiveCameraOn
                    ) {
                        Task { await coordinator.toggleCameraDuringRecording() }
                    }
                    .disabled(coordinator.isSwitchingLiveCamera)
                    .contextMenu {
                        Button("System Default Camera") {
                            Task { await coordinator.selectCameraInput(enabled: true, deviceUniqueID: nil) }
                        }
                        ForEach(coordinator.availableCameras) { cam in
                            Button(cam.isContinuityCamera ? "\(cam.localizedName) (iPhone)" : cam.localizedName) {
                                Task { await coordinator.selectCameraInput(enabled: true, deviceUniqueID: cam.id) }
                            }
                        }
                        Divider()
                        Button("Turn Camera Off") {
                            Task { await coordinator.selectCameraInput(enabled: false, deviceUniqueID: coordinator.liveRecordingConfiguration?.camera.deviceUniqueID) }
                        }
                    }
                }
                .padding(.top, 2)
                .disabled(!isCapturing)
            }

            if coordinator.isLiveCameraOn, let config = coordinator.liveRecordingConfiguration {
                ZStack {
                    RoundedRectangle(cornerRadius: 22, style: .continuous)
                        .fill(RecorderPalette.panel)
                    CameraPreviewLayerView(
                        session: coordinator.recorder.cameraService.previewSession,
                        isMirrored: config.camera.isMirrored
                    )
                }
                .frame(width: 116, height: 132)
                .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 22, style: .continuous)
                        .strokeBorder(Color.white.opacity(0.08), lineWidth: 1)
                        .allowsHitTesting(false)
                }
                .accessibilityHidden(true)
            }
        }
        .padding(14)
        .frame(width: coordinator.isLiveCameraOn ? 378 : 246)
        .foregroundStyle(RecorderPalette.text)
        .background(RecorderPalette.background, in: RoundedRectangle(cornerRadius: 28, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 28, style: .continuous)
                .strokeBorder(RecorderPalette.border, lineWidth: 1)
                .allowsHitTesting(false)
        }
        .environment(\.colorScheme, .dark)
    }

    private var statusTimerText: String {
        switch state {
        case .countingDown(let seconds):
            return "In \(seconds)s"
        case .finalizing:
            return "Saving…"
        default:
            return TimestampFormatter.formatDurationSeconds(coordinator.elapsedDuration)
        }
    }

    private var hudHeading: String {
        switch state {
        case .paused:
            return "Paused"
        case .finalizing:
            return "Finishing…"
        default:
            return coordinator.activeSessionTitle ?? coordinator.plannedRecordingTitle
        }
    }

    private func circleControl(
        title: String,
        icon: String,
        isActive: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(isActive ? RecorderPalette.text : RecorderPalette.muted)
                .frame(width: 44, height: 44)
                .background(isActive ? RecorderPalette.panelActive : RecorderPalette.panel, in: Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .help(title)
    }
}

private struct CaptureDeliveryView: View {
    let coordinator: AppCoordinator
    let recording: Recording
    @Environment(\.openURL) private var openURL

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 10) {
                ZStack {
                    Circle()
                        .fill(isLinkReady ? RecorderPalette.mint.opacity(0.18) : RecorderPalette.panel)
                        .frame(width: 36, height: 36)
                    if recording.uploadState.isPendingOrActive {
                        ProgressView().controlSize(.small)
                    } else {
                        Image(systemName: isLinkReady ? "checkmark.circle.fill" : "film")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(isLinkReady ? RecorderPalette.mint : RecorderPalette.text)
                    }
                }

                VStack(alignment: .leading, spacing: 2) {
                    Text(recording.title)
                        .font(.system(size: 14, weight: .bold))
                        .lineLimit(1)
                    Text(status)
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(isLinkReady ? RecorderPalette.mint : RecorderPalette.muted)
                        .lineLimit(2)
                }

                Spacer(minLength: 4)

                if case .shared = recording.uploadState,
                   let link = recording.brandedShareURL, let url = URL(string: link) {
                    Button {
                        coordinator.copyShareLink(for: recording)
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "doc.on.doc.fill")
                                .font(.system(size: 11, weight: .semibold))
                            Text("Copy")
                                .font(.system(size: 11.5, weight: .bold))
                        }
                        .foregroundStyle(RecorderPalette.background)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(RecorderPalette.mint, in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .help("Copy branded Velo link")

                    Button {
                        openURL(url)
                    } label: {
                        Image(systemName: "arrow.up.right")
                            .font(.system(size: 12, weight: .bold))
                            .foregroundStyle(RecorderPalette.text)
                            .frame(width: 30, height: 30)
                            .background(RecorderPalette.panel, in: Circle())
                    }
                    .buttonStyle(.plain)
                    .help("Open branded Velo viewer")
                } else if case .failed = recording.uploadState {
                    Button("Retry") {
                        Task { await coordinator.uploadOrRetryRecording(recording) }
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(RecorderPalette.mint)
                    .controlSize(.small)
                } else if case .localOnly = recording.uploadState {
                    Button(coordinator.connectedGoogleAccount == nil ? "Connect Drive & Link" : "Get Velo Link") {
                        Task {
                            if coordinator.connectedGoogleAccount == nil || coordinator.isGoogleSessionExpired {
                                await coordinator.connectGoogleDrive()
                            }
                            var updated = recording
                            updated.sharingVisibility = .anyoneWithLink
                            await coordinator.updateSharingMode(updated, visibility: .anyoneWithLink)
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(RecorderPalette.mint)
                    .controlSize(.small)
                }
            }

            if let link = recording.brandedShareURL, isLinkReady {
                Text(link)
                    .font(.system(size: 11, weight: .medium, design: .monospaced))
                    .foregroundStyle(RecorderPalette.muted)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
            }

            if let snapshot = coordinator.uploadProgressByID[recording.id] {
                ProgressView(value: snapshot.fractionCompleted)
                    .tint(RecorderPalette.mint)
                    .controlSize(.small)
                    .accessibilityLabel("Google Drive upload progress")
            }
        }
    }

    private var isLinkReady: Bool {
        if case .shared = recording.uploadState { return true }
        return false
    }

    private var status: String {
        switch recording.uploadState {
        case .shared:
            return "Uploaded to Google Drive • Velo link copied!"
        case .queued, .preparingUpload:
            return "Preparing Google Drive upload…"
        case .uploading(let sent, let total):
            let pct = total > 0 ? Int((Double(sent) / Double(total)) * 100) : 0
            return "Uploading to Google Drive (\(pct)%)…"
        case .uploaded, .applyingPermissions, .publishingLink:
            return "Generating your branded Velo link…"
        case .waitingForAuthentication:
            return "Reconnect Google Drive to publish link"
        case .waitingForNetwork:
            return "Waiting for network to upload…"
        case .uploadPaused:
            return "Upload paused"
        case .failed:
            return recording.hasCloudCopy ? "Uploaded • Velo link retry needed" : "Saved on Mac • Upload retry needed"
        case .localOnly:
            return "Saved on Mac • Connect Drive for instant link"
        }
    }
}

struct CaptureDeliveryHUDView: View {
    let coordinator: AppCoordinator
    let recordingID: UUID

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            if let recording = coordinator.recordings.first(where: { $0.id == recordingID }) ?? coordinator.latestCapture {
                CaptureDeliveryView(coordinator: coordinator, recording: recording)
            }
            Button {
                coordinator.panelController.hideFloatingHUD()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(RecorderPalette.muted)
                    .frame(width: 22, height: 22)
                    .background(RecorderPalette.panel, in: Circle())
            }
            .buttonStyle(.plain)
            .help("Dismiss")
        }
        .padding(14)
        .frame(width: 392)
        .foregroundStyle(RecorderPalette.text)
        .background(RecorderPalette.background, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 24, style: .continuous)
                .strokeBorder(RecorderPalette.border, lineWidth: 1)
                .allowsHitTesting(false)
        }
        .environment(\.colorScheme, .dark)
    }
}
