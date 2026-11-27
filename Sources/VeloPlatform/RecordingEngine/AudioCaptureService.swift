@preconcurrency import AVFoundation
@preconcurrency import CoreMedia
import Foundation
import os
#if canImport(VeloDomain)
import VeloDomain
#endif

/// Captures microphone audio via `AVCaptureAudioDataOutput`, computes live RMS/peak levels for UI meters,
/// supports mute/unmute without introducing timeline discontinuities, and handles hot-unplug events gracefully.
public final class AudioCaptureService: NSObject, AVCaptureAudioDataOutputSampleBufferDelegate, @unchecked Sendable {
    private let session = AVCaptureSession()
    private let sessionQueue = DispatchQueue(label: "com.velo.audio.session", qos: .userInitiated)
    private let sampleQueue = DispatchQueue(label: "com.velo.audio.samples", qos: .userInteractive)

    private struct State {
        var isMuted: Bool = false
        var normalizedLevel: Float = 0.0
        var activeDeviceID: String?
        var sampleHandler: (@Sendable (CMSampleBuffer) -> Void)?
        var disconnectHandler: (@Sendable (String) -> Void)?
        var deviceListChangeHandler: (@Sendable () -> Void)?
    }

    private let stateLock = OSAllocatedUnfairLock(initialState: State())

    public override init() {
        super.init()
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleAudioDeviceConnected(_:)),
            name: AVCaptureDevice.wasConnectedNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleAudioDeviceDisconnected(_:)),
            name: AVCaptureDevice.wasDisconnectedNotification,
            object: nil
        )
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    public func setDeviceListChangeHandler(_ handler: (@Sendable () -> Void)?) {
        stateLock.withLock { $0.deviceListChangeHandler = handler }
    }

    public func switchMicrophoneDevice(deviceUniqueID: String?) {
        sessionQueue.async { [weak self] in
            guard let self, self.session.isRunning else { return }
            try? self.configureSession(deviceUniqueID: deviceUniqueID)
        }
    }

    public func availableMicrophones() -> [MediaInputDeviceDescriptor] {
        let discovery = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.microphone, .external],
            mediaType: .audio,
            position: .unspecified
        )
        return discovery.devices.map { dev in
            let isContinuity = dev.localizedName.localizedCaseInsensitiveContains("iPhone")
                || dev.localizedName.localizedCaseInsensitiveContains("iPad")
            return MediaInputDeviceDescriptor(
                id: dev.uniqueID,
                localizedName: dev.localizedName,
                isExternal: dev.deviceType == .external,
                isContinuityCamera: isContinuity
            )
        }
    }

    public func setMuted(_ muted: Bool) {
        stateLock.withLock { state in
            state.isMuted = muted
            if muted { state.normalizedLevel = 0.0 }
        }
    }

    public func isMuted() -> Bool {
        stateLock.withLock { $0.isMuted }
    }

    public func currentAudioLevel() -> Float {
        stateLock.withLock { $0.normalizedLevel }
    }

    public func startMicrophoneCapture(
        deviceUniqueID: String?,
        initiallyMuted: Bool,
        sampleHandler: (@Sendable (CMSampleBuffer) -> Void)? = nil
    ) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            sessionQueue.async { [weak self] in
                guard let self else {
                    continuation.resume()
                    return
                }
                self.setMuted(initiallyMuted)
                self.stateLock.withLock { $0.sampleHandler = sampleHandler }
                do {
                    try self.configureSession(deviceUniqueID: deviceUniqueID)
                    continuation.resume()
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    public func stopMicrophoneCapture() {
        sessionQueue.async { [weak self] in
            guard let self else { return }
            if self.session.isRunning {
                self.session.stopRunning()
            }
            for input in self.session.inputs {
                self.session.removeInput(input)
            }
            for output in self.session.outputs {
                self.session.removeOutput(output)
            }
            self.stateLock.withLock { state in
                state.normalizedLevel = 0.0
                state.activeDeviceID = nil
                state.sampleHandler = nil
            }
        }
    }

    private func configureSession(deviceUniqueID: String?) throws {
        try configureInputs(deviceUniqueID: deviceUniqueID)
        if !session.isRunning {
            session.startRunning()
        }
    }

    private func configureInputs(deviceUniqueID: String?) throws {
        session.beginConfiguration()
        defer { session.commitConfiguration() }

        for input in session.inputs { session.removeInput(input) }
        for output in session.outputs { session.removeOutput(output) }

        let discovery = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.microphone, .external],
            mediaType: .audio,
            position: .unspecified
        )
        let selected: AVCaptureDevice?
        if let deviceUniqueID {
            selected = discovery.devices.first { $0.uniqueID == deviceUniqueID }
            guard selected != nil else {
                throw VeloError.sourceUnavailable(reason: "The selected microphone is no longer connected.")
            }
        } else {
            selected = AVCaptureDevice.default(for: .audio) ?? discovery.devices.first
        }

        guard let mic = selected else {
            throw VeloError.sourceUnavailable(reason: "No microphone input device available.")
        }

        let input = try AVCaptureDeviceInput(device: mic)
        guard session.canAddInput(input) else {
            throw VeloError.sourceUnavailable(reason: "Could not configure microphone '\(mic.localizedName)'.")
        }
        session.addInput(input)
        let micID = mic.uniqueID
        stateLock.withLock { $0.activeDeviceID = micID }

        let output = AVCaptureAudioDataOutput()
        output.setSampleBufferDelegate(self, queue: sampleQueue)
        guard session.canAddOutput(output) else {
            throw VeloError.sourceUnavailable(reason: "Could not configure the microphone output.")
        }
        session.addOutput(output)
    }

    @objc private func handleAudioDeviceConnected(_ notification: Notification) {
        let listCallback = stateLock.withLock { $0.deviceListChangeHandler }
        listCallback?()
    }

    @objc private func handleAudioDeviceDisconnected(_ notification: Notification) {
        let listCallback = stateLock.withLock { $0.deviceListChangeHandler }
        listCallback?()
        guard let device = notification.object as? AVCaptureDevice else { return }
        let disconnectedID = device.uniqueID
        let disconnectedName = device.localizedName
        sessionQueue.async { [weak self] in
            guard let self else { return }
            let matched = self.stateLock.withLock { $0.activeDeviceID == disconnectedID }
            guard matched else { return }
            // Attempt automatic fallback to system default microphone so recording continues cleanly
            try? self.configureSession(deviceUniqueID: nil)
            let callback = self.stateLock.withLock { $0.disconnectHandler }
            callback?(disconnectedName)
        }
    }

    public nonisolated func captureOutput(
        _ output: AVCaptureOutput,
        didOutput sampleBuffer: CMSampleBuffer,
        from connection: AVCaptureConnection
    ) {
        let (muted, handler) = stateLock.withLock { ($0.isMuted, $0.sampleHandler) }

        if muted {
            zeroOutAudioSampleBufferIfPossible(sampleBuffer)
            stateLock.withLock { $0.normalizedLevel = 0.0 }
        } else {
            let level = Self.computeNormalizedRMSLevel(sampleBuffer)
            stateLock.withLock { state in
                // Smooth meter decay
                state.normalizedLevel = max(level, state.normalizedLevel * 0.75)
            }
        }
        handler?(sampleBuffer)
    }

    private func zeroOutAudioSampleBufferIfPossible(_ sampleBuffer: CMSampleBuffer) {
        guard let blockBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) else { return }
        let totalLen = CMBlockBufferGetDataLength(blockBuffer)
        guard totalLen > 0 else { return }
        _ = CMBlockBufferFillDataBytes(with: 0, blockBuffer: blockBuffer, offsetIntoDestination: 0, dataLength: totalLen)
    }

    public static func computeNormalizedRMSLevel(_ sampleBuffer: CMSampleBuffer) -> Float {
        guard let formatDesc = CMSampleBufferGetFormatDescription(sampleBuffer),
              let asbdPtr = CMAudioFormatDescriptionGetStreamBasicDescription(formatDesc),
              let blockBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) else {
            return 0.0
        }
        let asbd = asbdPtr.pointee
        var lengthAtOffset: Int = 0
        var totalLength: Int = 0
        var dataPointer: UnsafeMutablePointer<Int8>?
        let status = CMBlockBufferGetDataPointer(
            blockBuffer,
            atOffset: 0,
            lengthAtOffsetOut: &lengthAtOffset,
            totalLengthOut: &totalLength,
            dataPointerOut: &dataPointer
        )
        guard status == kCMBlockBufferNoErr, let rawPtr = dataPointer, totalLength > 0 else {
            return 0.0
        }

        var sumSquares: Float = 0.0
        var sampleCount: Int = 0

        if (asbd.mFormatFlags & kAudioFormatFlagIsFloat) != 0 && asbd.mBitsPerChannel == 32 {
            let count = min(totalLength / MemoryLayout<Float>.size, 2048)
            rawPtr.withMemoryRebound(to: Float.self, capacity: count) { floatPtr in
                for idx in 0..<count {
                    let s = floatPtr[idx]
                    sumSquares += s * s
                }
                sampleCount = count
            }
        } else if asbd.mBitsPerChannel == 16 {
            let count = min(totalLength / MemoryLayout<Int16>.size, 2048)
            rawPtr.withMemoryRebound(to: Int16.self, capacity: count) { int16Ptr in
                for idx in 0..<count {
                    let s = Float(int16Ptr[idx]) / Float(Int16.max)
                    sumSquares += s * s
                }
                sampleCount = count
            }
        }

        guard sampleCount > 0 else { return 0.0 }
        let rms = sqrt(sumSquares / Float(sampleCount))
        let db = 20.0 * log10(max(rms, 1e-5))
        // Map [-55 dB ... 0 dB] -> [0.0 ... 1.0]
        return min(1.0, max(0.0, (db + 55.0) / 55.0))
    }
}
