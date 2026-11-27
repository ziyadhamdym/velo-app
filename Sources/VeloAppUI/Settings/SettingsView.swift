import SwiftUI
#if canImport(VeloDomain)
import VeloDomain
#endif

/// Complete 7-section native macOS Settings window (Section 25):
/// General, Recording, Storage, Sharing, Shortcuts, Privacy, and About.
public struct SettingsView: View {
    @Bindable public var coordinator: AppCoordinator

    public init(coordinator: AppCoordinator) {
        self.coordinator = coordinator
    }

    public var body: some View {
        TabView(selection: $coordinator.selectedSettingsTab) {
            generalTab
                .tabItem { Label("General", systemImage: "gearshape") }
                .tag("general")

            recordingTab
                .tabItem { Label("Recording", systemImage: "record.circle") }
                .tag("recording")

            storageTab
                .tabItem { Label("Storage", systemImage: "externaldrive.badge.icloud") }
                .tag("storage")

            sharingTab
                .tabItem { Label("Sharing", systemImage: "link") }
                .tag("sharing")

            shortcutsTab
                .tabItem { Label("Shortcuts", systemImage: "command") }
                .tag("shortcuts")

            privacyTab
                .tabItem { Label("Privacy & AI", systemImage: "hand.raised") }
                .tag("privacy")

            aboutTab
                .tabItem { Label("About", systemImage: "info.circle") }
                .tag("about")
        }
        .padding(VeloTokens.spaceLG)
        .frame(width: 620, height: 440)
        .onChange(of: coordinator.preferences) { _, _ in
            Task { await coordinator.savePreferences() }
        }
    }

    private var generalTab: some View {
        Form {
            Toggle("Launch Velo at Login", isOn: $coordinator.preferences.launchAtLogin)
            Toggle("Show Menu Bar Item", isOn: $coordinator.preferences.showMenuBarIcon)
            Toggle("Show Upload & Share Notifications", isOn: $coordinator.preferences.showUploadNotifications)
            TextField("Default Recording Title Format", text: $coordinator.preferences.defaultTitleFormat)
            Picker("Appearance", selection: $coordinator.preferences.appearanceMode) {
                Text("Match System").tag("system")
                Text("Light").tag("light")
                Text("Dark").tag("dark")
            }
        }
        .formStyle(.grouped)
    }

    private var recordingTab: some View {
        Form {
            Picker("Default Resolution", selection: $coordinator.preferences.lastRecordingConfig.quality) {
                ForEach(VideoQualityPreset.allCases) { q in Text(q.displayName).tag(q) }
            }
            Picker("Default Frame Rate", selection: $coordinator.preferences.lastRecordingConfig.frameRate) {
                ForEach(FrameRatePreset.allCases) { f in Text(f.displayName).tag(f) }
            }
            Picker("Countdown", selection: $coordinator.preferences.lastRecordingConfig.countdown) {
                ForEach(CountdownDuration.allCases) { c in Text(c.displayName).tag(c) }
            }
            Toggle("Capture Microphone by Default", isOn: $coordinator.preferences.lastRecordingConfig.audio.captureMicrophone)
            Toggle("Capture System Audio by Default", isOn: $coordinator.preferences.lastRecordingConfig.audio.captureSystemAudio)
            Toggle("Highlight Pointer", isOn: $coordinator.preferences.lastRecordingConfig.cursorEffects.highlightCursor)
            Toggle("Click Ripple Indicators", isOn: $coordinator.preferences.lastRecordingConfig.cursorEffects.showClickIndicators)

            Picker("Record the Past (Opt-In Rolling Buffer)", selection: Binding(
                get: { coordinator.preferences.rollingBufferDuration },
                set: { dur in Task { await coordinator.setRollingBufferDuration(dur) } }
            )) {
                ForEach(RollingBufferDuration.allCases) { d in Text(d.displayName).tag(d) }
            }
        }
        .formStyle(.grouped)
    }

    private var storageTab: some View {
        Form {
            Section("Google Drive Bring-Your-Own-Storage") {
                TextField("Dedicated Drive Folder Name", text: $coordinator.preferences.dedicatedGoogleFolderName)

                if let acc = coordinator.connectedGoogleAccount {
                    LabeledContent("Connected Account") {
                        Text("\(acc.displayName) (\(acc.email))")
                            .foregroundStyle(coordinator.isGoogleSessionExpired ? VeloTokens.warningAmber : VeloTokens.successGreen)
                    }
                    LabeledContent("Permission Scope") {
                        Text("drive.file only (Velo Recordings)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    if coordinator.isGoogleSessionExpired {
                        Button("Reconnect Google Drive Session…") {
                            Task { await coordinator.connectGoogleDrive() }
                        }
                        .buttonStyle(.borderedProminent)
                    }
                    if let quota = coordinator.storageQuota, let limit = quota.limitBytes {
                        LabeledContent("Google Drive Storage") {
                            Text("\(ByteCountFormatter.string(fromByteCount: quota.usageBytes, countStyle: .file)) of \(ByteCountFormatter.string(fromByteCount: limit, countStyle: .file)) used")
                        }
                    }
                    Button("Disconnect Google Account") {
                        Task { await coordinator.disconnectGoogleDrive() }
                    }
                } else {
                    Button("Connect Google Drive") {
                        Task { await coordinator.connectGoogleDrive() }
                    }
                    .buttonStyle(.borderedProminent)
                }
            }

            Section("Upload & Local Retention") {
                Toggle("Automatically Upload New Recordings When Connected", isOn: $coordinator.preferences.lastRecordingConfig.autoUploadWhenConnected)
                Toggle("Keep Local MP4 Copy After Cloud Upload", isOn: $coordinator.preferences.keepLocalCopyAfterUpload)
            }
        }
        .formStyle(.grouped)
    }

    private var sharingTab: some View {
        Form {
            Picker("Default Sharing Visibility", selection: $coordinator.preferences.lastRecordingConfig.defaultSharingVisibility) {
                ForEach(SharingVisibility.allCases) { v in Text(v.displayName).tag(v) }
            }
            Toggle("Apply Default Sharing Automatically After Upload (Explicit Consent)", isOn: $coordinator.preferences.automaticSharingAfterConsent)
            Toggle("Automatically Copy Branded Link After Publishing", isOn: $coordinator.preferences.automaticallyCopyShareLink)
            TextField("Metadata API Base URL", text: $coordinator.preferences.apiBaseURLString)
            TextField("Branded Share Base URL", text: $coordinator.preferences.shareBaseURLString)
        }
        .formStyle(.grouped)
    }

    private var shortcutsTab: some View {
        Form {
            LabeledContent("Start / Stop Recording") { Text(coordinator.preferences.shortcutStartStop).monospaced() }
            LabeledContent("Pause / Resume Recording") { Text(coordinator.preferences.shortcutPauseResume).monospaced() }
            LabeledContent("Open Recording Setup") { Text(coordinator.preferences.shortcutToggleHUD).monospaced() }
            LabeledContent("Copy Latest Share Link") { Text(coordinator.preferences.shortcutCopyLatestLink).monospaced() }
        }
        .formStyle(.grouped)
    }

    private var privacySectionPermissions: some View {
        Section("macOS Permissions") {
            LabeledContent("Screen Recording") { Text(coordinator.permissions.screenRecording.rawValue.capitalized) }
            LabeledContent("Microphone") { Text(coordinator.permissions.microphone.rawValue.capitalized) }
            LabeledContent("Camera") { Text(coordinator.permissions.camera.rawValue.capitalized) }
            Toggle("Exclude Velo Floating Controls from Screen Capture", isOn: $coordinator.preferences.lastRecordingConfig.privacy.excludeOwnFloatingControls)
        }
    }

    private var privacyTab: some View {
        Form {
            privacySectionPermissions
            Section("On-Device Intelligence") {
                Toggle("Automatically Generate Local Transcript After Recording", isOn: $coordinator.preferences.enableLocalAI)
                LabeledContent("On-Device English Speech") {
                    Text(coordinator.aiHardwareSupport.onDeviceSpeechEnglish ? "Supported" : "Unavailable")
                }
                LabeledContent("On-Device Arabic Speech") {
                    Text(coordinator.aiHardwareSupport.onDeviceSpeechArabic ? "Supported" : "Unavailable")
                }
                LabeledContent("Apple FoundationModels (On-Device)") {
                    Text(coordinator.aiHardwareSupport.onDeviceFoundationModelAvailable ? "Available" : "Fallback Local NLP")
                }
            }
        }
        .formStyle(.grouped)
    }

    private var aboutTab: some View {
        Form {
            LabeledContent("Product") { Text(coordinator.identity.productName) }
            LabeledContent("Philosophy") { Text(coordinator.identity.tagline) }
            LabeledContent("Version") { Text("1.0.0 (Build 1) — Native macOS 26 / 27") }
            LabeledContent("Architecture") { Text("Zero-Video-Hosting BYOS (ScreenCaptureKit + VideoToolbox + SQLite WAL)") }
            LabeledContent("Local Library Path") {
                Text(coordinator.recordingsDirectoryURL.path)
                    .font(.caption)
                    .textSelection(.enabled)
            }
        }
        .formStyle(.grouped)
    }
}
