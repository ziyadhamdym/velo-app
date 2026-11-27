import AppKit
import AVFoundation
import SwiftUI
#if canImport(VeloDomain)
import VeloDomain
#endif

public enum VeloTokens {
    public static let spaceXS: CGFloat = 4
    public static let spaceSM: CGFloat = 8
    public static let spaceMD: CGFloat = 12
    public static let spaceLG: CGFloat = 16
    public static let spaceXL: CGFloat = 24
    public static let spaceXXL: CGFloat = 32

    public static let radiusSM: CGFloat = 8
    public static let radiusMD: CGFloat = 12
    public static let radiusLG: CGFloat = 16
    public static let radiusPill: CGFloat = 999

    public static let accent = Color(red: 0.16, green: 0.48, blue: 0.98)
    public static let recordingRed = Color(red: 0.94, green: 0.24, blue: 0.22)
    public static let successGreen = Color(red: 0.16, green: 0.72, blue: 0.42)
    public static let warningAmber = Color(red: 0.95, green: 0.64, blue: 0.15)
}

extension View {
    /// Applies macOS 26/27 Liquid Glass cleanly on floating controls and pills while respecting Reduced Transparency.
    @ViewBuilder
    public func veloFloatingSurface(cornerRadius: CGFloat = VeloTokens.radiusLG) -> some View {
        self
            .glassEffect(.regular, in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
    }

    public func veloCard() -> some View {
        self
            .padding(VeloTokens.spaceLG)
            .background(
                RoundedRectangle(cornerRadius: VeloTokens.radiusMD, style: .continuous)
                    .fill(Color(nsColor: .controlBackgroundColor))
            )
            .overlay(
                RoundedRectangle(cornerRadius: VeloTokens.radiusMD, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
            )
    }
}

public struct StatusBadgeView: View {
    public let label: String
    public let systemImage: String
    public let tint: Color

    public init(label: String, systemImage: String, tint: Color) {
        self.label = label
        self.systemImage = systemImage
        self.tint = tint
    }

    public var body: some View {
        Label(label, systemImage: systemImage)
            .font(.caption.weight(.medium))
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(tint.opacity(0.14), in: Capsule())
            .foregroundStyle(tint)
            .accessibilityLabel(label)
    }
}

public struct LiveAudioMeterView: View {
    public let level: Float
    public let isMuted: Bool

    public init(level: Float, isMuted: Bool) {
        self.level = level
        self.isMuted = isMuted
    }

    public var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(Color.primary.opacity(0.12))
                if !isMuted {
                    Capsule()
                        .fill(level > 0.85 ? VeloTokens.recordingRed : VeloTokens.successGreen)
                        .frame(width: max(4, geo.size.width * CGFloat(min(max(level, 0), 1))))
                        .animation(.linear(duration: 0.08), value: level)
                }
            }
        }
        .frame(height: 6)
        .accessibilityLabel(isMuted ? "Microphone muted" : "Microphone input level \(Int(level * 100)) percent")
    }
}

public struct ErrorRecoveryBannerView: View {
    public let error: VeloError
    public let onRecover: (RecoveryAction) -> Void
    public let onDismiss: () -> Void

    public init(
        error: VeloError,
        onRecover: @escaping (RecoveryAction) -> Void,
        onDismiss: @escaping () -> Void
    ) {
        self.error = error
        self.onRecover = onRecover
        self.onDismiss = onDismiss
    }

    public var body: some View {
        HStack(spacing: VeloTokens.spaceMD) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(VeloTokens.warningAmber)
                .font(.title3)

            Text(error.localizedDescription)
                .font(.callout)
                .frame(maxWidth: .infinity, alignment: .leading)

            if error.recoveryAction != .none {
                Button(recoveryButtonTitle(for: error.recoveryAction)) {
                    onRecover(error.recoveryAction)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
            }

            Button {
                onDismiss()
            } label: {
                Image(systemName: "xmark")
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Dismiss alert")
        }
        .padding(VeloTokens.spaceMD)
        .background(
            RoundedRectangle(cornerRadius: VeloTokens.radiusMD, style: .continuous)
                .fill(VeloTokens.warningAmber.opacity(0.12))
        )
        .overlay(
            RoundedRectangle(cornerRadius: VeloTokens.radiusMD, style: .continuous)
                .strokeBorder(VeloTokens.warningAmber.opacity(0.35), lineWidth: 1)
        )
    }

    private func recoveryButtonTitle(for action: RecoveryAction) -> String {
        switch action {
        case .openScreenRecordingSettings: return "Screen Settings"
        case .openMicrophoneSettings: return "Mic Settings"
        case .openCameraSettings: return "Camera Settings"
        case .openSpeechRecognitionSettings: return "Speech Settings"
        case .selectAnotherSource: return "Choose Source"
        case .freeUpDiskSpace: return "Show Recordings Folder"
        case .reconnectStorageAccount: return "Reconnect Google Drive"
        case .retryUpload: return "Retry Now"
        case .checkNetworkConnection: return "Network Diagnostics"
        case .configureOAuthClientID, .openStorageSettings: return "Storage Settings"
        case .none: return "OK"
        }
    }
}

/// Live hardware-accelerated `AVCaptureVideoPreviewLayer` wrapper for camera setup preview.
public struct CameraPreviewLayerView: NSViewRepresentable {
    public let session: AVCaptureSession
    public let isMirrored: Bool

    public init(session: AVCaptureSession, isMirrored: Bool) {
        self.session = session
        self.isMirrored = isMirrored
    }

    public func makeNSView(context: Context) -> NSView {
        let container = NSView()
        container.wantsLayer = true
        let previewLayer = AVCaptureVideoPreviewLayer(session: session)
        previewLayer.videoGravity = .resizeAspectFill
        container.layer = previewLayer
        return container
    }

    public func updateNSView(_ nsView: NSView, context: Context) {
        if let previewLayer = nsView.layer as? AVCaptureVideoPreviewLayer {
            if previewLayer.session !== session {
                previewLayer.session = session
            }
            if let connection = previewLayer.connection, connection.isVideoMirroringSupported {
                connection.automaticallyAdjustsVideoMirroring = false
                connection.isVideoMirrored = isMirrored
            }
        }
    }
}
