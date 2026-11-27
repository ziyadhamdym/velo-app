import AppKit
import AVFoundation
import CoreGraphics
import Foundation
import os
import ScreenCaptureKit
import Speech
#if canImport(VeloDomain)
import VeloDomain
#endif

public enum PermissionGrantState: String, Sendable, Codable, Equatable {
    case notDetermined
    case granted
    case denied
}

public struct PermissionSnapshot: Sendable, Equatable {
    public var screenRecording: PermissionGrantState
    public var microphone: PermissionGrantState
    public var camera: PermissionGrantState
    public var speechRecognition: PermissionGrantState

    public init(
        screenRecording: PermissionGrantState = .notDetermined,
        microphone: PermissionGrantState = .notDetermined,
        camera: PermissionGrantState = .notDetermined,
        speechRecognition: PermissionGrantState = .notDetermined
    ) {
        self.screenRecording = screenRecording
        self.microphone = microphone
        self.camera = camera
        self.speechRecognition = speechRecognition
    }
}

public final class PermissionManager: @unchecked Sendable {
    private struct ScreenCaptureAuthState {
        var verifiedState: PermissionGrantState = .notDetermined
        var didPromptInCurrentProcess: Bool = false
    }

    private let screenAuthLock = OSAllocatedUnfairLock(initialState: ScreenCaptureAuthState())

    public init() {}

    public func markScreenRecordingGranted() {
        screenAuthLock.withLock { state in
            state.verifiedState = .granted
        }
    }

    public func markScreenRecordingDenied() {
        screenAuthLock.withLock { state in
            state.verifiedState = .denied
        }
    }

    public func currentSnapshot() -> PermissionSnapshot {
        let preflightGranted = CGPreflightScreenCaptureAccess()
        let screenState: PermissionGrantState = screenAuthLock.withLock { state in
            if preflightGranted {
                state.verifiedState = .granted
                return .granted
            }
            return state.verifiedState
        }
        return PermissionSnapshot(
            screenRecording: screenState,
            microphone: mapAVStatus(AVCaptureDevice.authorizationStatus(for: .audio)),
            camera: mapAVStatus(AVCaptureDevice.authorizationStatus(for: .video)),
            speechRecognition: mapSpeechStatus(SFSpeechRecognizer.authorizationStatus())
        )
    }

    public func ensureScreenRecordingPermission(promptIfNeeded: Bool) async -> Bool {
        if CGPreflightScreenCaptureAccess() {
            markScreenRecordingGranted()
            return true
        }

        let (cachedState, alreadyPrompted) = screenAuthLock.withLock {
            ($0.verifiedState, $0.didPromptInCurrentProcess)
        }

        if !promptIfNeeded && cachedState == .notDetermined && !alreadyPrompted {
            return false
        }

        do {
            _ = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            screenAuthLock.withLock { state in
                state.verifiedState = .granted
                state.didPromptInCurrentProcess = true
            }
            return true
        } catch {
            if CGPreflightScreenCaptureAccess() {
                markScreenRecordingGranted()
                return true
            }
            let shouldRequestViaCoreGraphics = screenAuthLock.withLock { state -> Bool in
                state.verifiedState = .denied
                if promptIfNeeded && !state.didPromptInCurrentProcess {
                    state.didPromptInCurrentProcess = true
                    return true
                }
                return false
            }
            if shouldRequestViaCoreGraphics {
                _ = CGRequestScreenCaptureAccess()
            }
            return false
        }
    }

    public func ensureMicrophonePermission() async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            return true
        case .notDetermined:
            return await AVCaptureDevice.requestAccess(for: .audio)
        case .denied, .restricted:
            return false
        @unknown default:
            return false
        }
    }

    public func ensureCameraPermission() async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            return true
        case .notDetermined:
            return await AVCaptureDevice.requestAccess(for: .video)
        case .denied, .restricted:
            return false
        @unknown default:
            return false
        }
    }

    public func ensureSpeechRecognitionPermission() async -> Bool {
        let current = SFSpeechRecognizer.authorizationStatus()
        if current == .authorized { return true }
        if current == .denied || current == .restricted { return false }
        return await withCheckedContinuation { continuation in
            SFSpeechRecognizer.requestAuthorization { status in
                continuation.resume(returning: status == .authorized)
            }
        }
    }

    public func availableDiskSpaceBytes(at directoryURL: URL) -> Int64 {
        let values = try? directoryURL.resourceValues(forKeys: [
            .volumeAvailableCapacityForImportantUsageKey,
            .volumeAvailableCapacityKey
        ])
        if let important = values?.volumeAvailableCapacityForImportantUsage {
            return important
        }
        if let standard = values?.volumeAvailableCapacity {
            return Int64(standard)
        }
        return Int64.max
    }

    public func verifySufficientDiskSpace(
        at directoryURL: URL,
        minimumBytes: Int64 = ProductIdentity.default.minimumFreeDiskBytes
    ) throws {
        let available = availableDiskSpaceBytes(at: directoryURL)
        if available < minimumBytes {
            throw VeloError.insufficientDiskSpace(availableBytes: available, requiredBytes: minimumBytes)
        }
    }

    @MainActor
    public func openSystemSettings(for action: RecoveryAction) {
        let urlString: String?
        switch action {
        case .openScreenRecordingSettings:
            urlString = "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture"
        case .openMicrophoneSettings:
            urlString = "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone"
        case .openCameraSettings:
            urlString = "x-apple.systempreferences:com.apple.preference.security?Privacy_Camera"
        case .openSpeechRecognitionSettings:
            urlString = "x-apple.systempreferences:com.apple.preference.security?Privacy_SpeechRecognition"
        default:
            urlString = nil
        }
        if let urlString, let url = URL(string: urlString) {
            NSWorkspace.shared.open(url)
        }
    }

    private func mapAVStatus(_ status: AVAuthorizationStatus) -> PermissionGrantState {
        switch status {
        case .authorized: return .granted
        case .notDetermined: return .notDetermined
        case .denied, .restricted: return .denied
        @unknown default: return .denied
        }
    }

    private func mapSpeechStatus(_ status: SFSpeechRecognizerAuthorizationStatus) -> PermissionGrantState {
        switch status {
        case .authorized: return .granted
        case .notDetermined: return .notDetermined
        case .denied, .restricted: return .denied
        @unknown default: return .denied
        }
    }
}
