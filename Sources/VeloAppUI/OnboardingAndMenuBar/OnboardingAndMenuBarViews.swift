import SwiftUI
#if canImport(VeloDomain)
import VeloDomain
#endif
#if canImport(VeloPlatform)
import VeloPlatform
#endif

public struct OnboardingView: View {
    @Bindable public var coordinator: AppCoordinator
    @State private var step: Int = 0

    public init(coordinator: AppCoordinator) {
        self.coordinator = coordinator
    }

    public var body: some View {
        VStack(spacing: VeloTokens.spaceXL) {
            VStack(spacing: VeloTokens.spaceSM) {
                Image(systemName: "record.circle.fill")
                    .font(.system(size: 46))
                    .foregroundStyle(VeloTokens.accent)
                Text(coordinator.identity.productName)
                    .font(.largeTitle.weight(.bold))
                Text(coordinator.identity.tagline)
                    .font(.title3)
                    .foregroundStyle(.secondary)
            }
            .padding(.top, VeloTokens.spaceLG)

            Group {
                switch step {
                case 0:
                    ownershipCard
                case 1:
                    permissionsCard
                default:
                    storageCard
                }
            }
            .frame(maxWidth: 540)

            HStack {
                if step > 0 {
                    Button("Back") { step -= 1 }
                        .buttonStyle(.bordered)
                }

                Spacer()

                Button("Start Recording Locally Now") {
                    Task { await coordinator.completeOnboarding() }
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .padding(.trailing, VeloTokens.spaceMD)

                if step < 2 {
                    Button("Continue") { step += 1 }
                        .buttonStyle(.borderedProminent)
                } else {
                    Button("Finish Setup") {
                        Task { await coordinator.completeOnboarding() }
                    }
                    .buttonStyle(.borderedProminent)
                }
            }
            .frame(maxWidth: 540)
        }
        .padding(VeloTokens.spaceXXL)
        .frame(minWidth: 640, minHeight: 470)
    }

    private var ownershipCard: some View {
        VStack(alignment: .leading, spacing: VeloTokens.spaceMD) {
            Label("Zero Lock-In. Zero Video Hosting Fees.", systemImage: "externaldrive.badge.checkmark")
                .font(.headline)
            Text("Velo records natively on your Mac using hardware-accelerated ScreenCaptureKit and saves standard H.264 MP4 files locally first.")
                .foregroundStyle(.secondary)
            Divider()
            Label("Bring Your Own Cloud Storage", systemImage: "icloud.and.arrow.up")
                .font(.subheadline.weight(.semibold))
            Text("When you choose to share, recordings upload directly from your Mac to your own Google Drive folder. Video bytes never pass through Velo servers.")
                .font(.callout)
                .foregroundStyle(.secondary)
        }
        .veloCard()
    }

    private var permissionsCard: some View {
        VStack(alignment: .leading, spacing: VeloTokens.spaceMD) {
            Text("macOS Recording Permissions")
                .font(.headline)
            Text("Permissions are requested only when needed so Velo can capture your display, optional microphone narration, and optional camera overlay.")
                .font(.callout)
                .foregroundStyle(.secondary)

            permissionRow(
                title: "Screen & System Audio Recording",
                subtitle: "Required to capture displays, windows, and system audio.",
                state: coordinator.permissions.screenRecording
            )
            permissionRow(
                title: "Microphone",
                subtitle: "Optional — needed for voiceover narration.",
                state: coordinator.permissions.microphone
            )
            permissionRow(
                title: "Camera",
                subtitle: "Optional — needed for circular or card picture-in-picture overlay.",
                state: coordinator.permissions.camera
            )

            Button("Grant Recording Permissions") {
                Task { _ = await coordinator.requestAllConfiguredPermissions() }
            }
            .buttonStyle(.bordered)
        }
        .veloCard()
    }

    private var storageCard: some View {
        VStack(alignment: .leading, spacing: VeloTokens.spaceMD) {
            Text("Optional: Connect Google Drive")
                .font(.headline)
            Text("You can record offline indefinitely without connecting any account. Connect Google Drive anytime to upload directly to your own Velo Recordings folder and create branded sharing links.")
                .font(.callout)
                .foregroundStyle(.secondary)

            HStack {
                if let account = coordinator.connectedGoogleAccount, !coordinator.isGoogleSessionExpired {
                    StatusBadgeView(label: account.email, systemImage: "checkmark.seal.fill", tint: VeloTokens.successGreen)
                } else {
                    Button(coordinator.isGoogleSessionExpired ? "Reconnect Google Drive" : "Connect Google Drive") {
                        Task { await coordinator.connectGoogleDrive() }
                    }
                    .buttonStyle(.borderedProminent)
                }
                Spacer()
                Text("Scope: drive.file only")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .veloCard()
    }

    private func permissionRow(title: String, subtitle: String, state: PermissionGrantState) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.subheadline.weight(.medium))
                Text(subtitle).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            switch state {
            case .granted:
                StatusBadgeView(label: "Granted", systemImage: "checkmark.circle.fill", tint: VeloTokens.successGreen)
            case .denied:
                StatusBadgeView(label: "Denied", systemImage: "xmark.circle.fill", tint: VeloTokens.recordingRed)
            case .notDetermined:
                StatusBadgeView(label: "Not Requested", systemImage: "circle.dashed", tint: .secondary)
            }
        }
    }
}

public struct MenuBarPopoverView: View {
    @Bindable public var coordinator: AppCoordinator
    @Environment(\.openWindow) private var openWindow
    @Environment(\.dismiss) private var dismiss

    public init(coordinator: AppCoordinator) {
        self.coordinator = coordinator
    }

    public var body: some View {
        Group {
            if coordinator.recordingStateMachine.state.isActiveSession {
                FloatingRecordingHUDView(coordinator: coordinator)
            } else {
                QuickRecorderPanelView(
                    coordinator: coordinator,
                    openLibrary: {
                        dismiss()
                        openWindow(id: "main-workspace")
                        NSApp.activate(ignoringOtherApps: true)
                    }
                )
            }
        }
        .background(MenuControlWindowReader(coordinator: coordinator))
        .onAppear {
            coordinator.isMenuBarPopoverVisible = true
        }
        .onDisappear {
            coordinator.isMenuBarPopoverVisible = false
        }
        .onChange(of: coordinator.recordingStateMachine.state.isActiveSession) { _, active in
            if active { dismiss() }
        }
    }
}


private struct MenuControlWindowReader: NSViewRepresentable {
    let coordinator: AppCoordinator

    func makeNSView(context: Context) -> WindowReader {
        let view = WindowReader()
        view.coordinator = coordinator
        return view
    }

    func updateNSView(_ nsView: WindowReader, context: Context) {}

    final class WindowReader: NSView {
        weak var coordinator: AppCoordinator?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let window { coordinator?.menuControlWindowNumber = window.windowNumber }
        }
    }
}
