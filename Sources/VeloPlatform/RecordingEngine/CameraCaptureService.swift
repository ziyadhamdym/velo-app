@preconcurrency import AVFoundation
@preconcurrency import CoreImage
import Foundation
import os
#if canImport(VeloDomain)
import VeloDomain
#endif

public struct MediaInputDeviceDescriptor: Sendable, Equatable, Identifiable, Hashable {
    public var id: String
    public var localizedName: String
    public var isExternal: Bool
    public var isContinuityCamera: Bool

    public init(id: String, localizedName: String, isExternal: Bool, isContinuityCamera: Bool = false) {
        self.id = id
        self.localizedName = localizedName
        self.isExternal = isExternal
        self.isContinuityCamera = isContinuityCamera
    }
}

/// Captures live camera frames via AVFoundation into a bounded single-slot lock-protected buffer
/// so `FrameCompositor` composites the camera PiP directly into the recorded video without memory growth
/// or duplicate on-screen window capture. Keeps an active Continuity Camera discovery session alive
/// so nearby iPhone / iPad cameras appear automatically on macOS.
public final class CameraCaptureService: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, @unchecked Sendable {
    public let previewSession = AVCaptureSession()
    private let sessionQueue = DispatchQueue(label: "com.velo.camera.session", qos: .userInitiated)
    private let sampleQueue = DispatchQueue(label: "com.velo.camera.samples", qos: .userInteractive)
    private let latestFrameLock = OSAllocatedUnfairLock<CIImage?>(uncheckedState: nil)
    private let disconnectHandlerLock = OSAllocatedUnfairLock<(@Sendable (String) -> Void)?>(initialState: nil)
    private let deviceListChangeHandlerLock = OSAllocatedUnfairLock<(@Sendable () -> Void)?>(initialState: nil)
    private let activeDeviceLock = OSAllocatedUnfairLock<String?>(initialState: nil)
    private let discoverySession: AVCaptureDevice.DiscoverySession
    private var devicesObservation: NSKeyValueObservation?

    private static var supportedCameraDeviceTypes: [AVCaptureDevice.DeviceType] {
        [.builtInWideAngleCamera, .continuityCamera, .deskViewCamera, .external]
    }

    public override init() {
        self.discoverySession = AVCaptureDevice.DiscoverySession(
            deviceTypes: Self.supportedCameraDeviceTypes,
            mediaType: .video,
            position: .unspecified
        )
        super.init()
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleDeviceConnected(_:)),
            name: AVCaptureDevice.wasConnectedNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleDeviceDisconnected(_:)),
            name: AVCaptureDevice.wasDisconnectedNotification,
            object: nil
        )
        devicesObservation = discoverySession.observe(\.devices, options: [.new]) { [weak self] _, _ in
            let callback = self?.deviceListChangeHandlerLock.withLock { $0 }
            callback?()
        }
    }

    deinit {
        devicesObservation?.invalidate()
        NotificationCenter.default.removeObserver(self)
    }

    public func availableCameras() -> [MediaInputDeviceDescriptor] {
        let freshDiscovery = AVCaptureDevice.DiscoverySession(
            deviceTypes: Self.supportedCameraDeviceTypes,
            mediaType: .video,
            position: .unspecified
        )
        var seen = Set<String>()
        let allDevices = (discoverySession.devices + freshDiscovery.devices).filter { seen.insert($0.uniqueID).inserted }
        return allDevices.map { device in
            let isContinuity = device.deviceType == .continuityCamera
                || device.deviceType == .deskViewCamera
                || device.localizedName.localizedCaseInsensitiveContains("iPhone")
                || device.localizedName.localizedCaseInsensitiveContains("iPad")
            return MediaInputDeviceDescriptor(
                id: device.uniqueID,
                localizedName: device.localizedName,
                isExternal: device.deviceType != .builtInWideAngleCamera,
                isContinuityCamera: isContinuity
            )
        }
    }

    public func setDisconnectHandler(_ handler: (@Sendable (String) -> Void)?) {
        disconnectHandlerLock.withLock { $0 = handler }
    }

    public func setDeviceListChangeHandler(_ handler: (@Sendable () -> Void)?) {
        deviceListChangeHandlerLock.withLock { $0 = handler }
    }

    public var currentActiveDeviceID: String? {
        activeDeviceLock.withLock { $0 }
    }

    public func startCapture(deviceUniqueID: String?) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            sessionQueue.async { [weak self] in
                guard let self else {
                    continuation.resume()
                    return
                }
                do {
                    try self.configureAndStartSession(deviceUniqueID: deviceUniqueID)
                    continuation.resume()
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    public func stopCapture() {
        sessionQueue.async { [weak self] in
            guard let self else { return }
            if self.previewSession.isRunning {
                self.previewSession.stopRunning()
            }
            for input in self.previewSession.inputs {
                self.previewSession.removeInput(input)
            }
            for output in self.previewSession.outputs {
                self.previewSession.removeOutput(output)
            }
            self.activeDeviceLock.withLock { $0 = nil }
            self.latestFrameLock.withLockUnchecked { $0 = nil }
        }
    }

    public func latestCameraImage() -> CIImage? {
        latestFrameLock.withLockUnchecked { $0 }
    }

    private func configureAndStartSession(deviceUniqueID: String?) throws {
        let discovery = AVCaptureDevice.DiscoverySession(
            deviceTypes: Self.supportedCameraDeviceTypes,
            mediaType: .video,
            position: .unspecified
        )
        let targetDevice: AVCaptureDevice?
        if let deviceUniqueID, !deviceUniqueID.isEmpty {
            targetDevice = discovery.devices.first { $0.uniqueID == deviceUniqueID }
        } else {
            targetDevice = AVCaptureDevice.default(for: .video) ?? discovery.devices.first
        }

        // Reuse live session seamlessly if already streaming from the requested camera (zero black flash on record start!)
        if let targetDevice,
           previewSession.isRunning,
           activeDeviceLock.withLock({ $0 }) == targetDevice.uniqueID,
           !previewSession.inputs.isEmpty,
           !previewSession.outputs.isEmpty {
            return
        }

        try configureInputs(deviceUniqueID: deviceUniqueID, discovery: discovery)
        if !previewSession.isRunning {
            previewSession.startRunning()
        }
    }

    private func configureInputs(deviceUniqueID: String?, discovery: AVCaptureDevice.DiscoverySession) throws {
        previewSession.beginConfiguration()
        defer { previewSession.commitConfiguration() }

        for input in previewSession.inputs {
            previewSession.removeInput(input)
        }
        for output in previewSession.outputs {
            previewSession.removeOutput(output)
        }

        if previewSession.canSetSessionPreset(.hd1280x720) {
            previewSession.sessionPreset = .hd1280x720
        }

        let selectedDevice: AVCaptureDevice?
        if let deviceUniqueID, !deviceUniqueID.isEmpty {
            selectedDevice = discovery.devices.first { $0.uniqueID == deviceUniqueID }
            guard selectedDevice != nil else {
                throw VeloError.sourceUnavailable(reason: "The selected camera is no longer connected.")
            }
        } else {
            selectedDevice = AVCaptureDevice.default(for: .video) ?? discovery.devices.first
        }

        guard let camera = selectedDevice else {
            throw VeloError.sourceUnavailable(reason: "No camera device found on this Mac.")
        }

        let input = try AVCaptureDeviceInput(device: camera)
        guard previewSession.canAddInput(input) else {
            throw VeloError.sourceUnavailable(reason: "Cannot attach camera input '\(camera.localizedName)'.")
        }
        previewSession.addInput(input)
        activeDeviceLock.withLock { $0 = camera.uniqueID }

        let output = AVCaptureVideoDataOutput()
        output.alwaysDiscardsLateVideoFrames = true
        output.videoSettings = [
            kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_32BGRA)
        ]
        output.setSampleBufferDelegate(self, queue: sampleQueue)
        guard previewSession.canAddOutput(output) else {
            throw VeloError.sourceUnavailable(reason: "Could not configure the camera output.")
        }
        previewSession.addOutput(output)
    }

    @objc private func handleDeviceConnected(_ notification: Notification) {
        let listCallback = deviceListChangeHandlerLock.withLock { $0 }
        listCallback?()
    }

    @objc private func handleDeviceDisconnected(_ notification: Notification) {
        let listCallback = deviceListChangeHandlerLock.withLock { $0 }
        listCallback?()
        guard let device = notification.object as? AVCaptureDevice else { return }
        let disconnectedID = device.uniqueID
        let disconnectedName = device.localizedName
        sessionQueue.async { [weak self] in
            guard let self, disconnectedID == self.activeDeviceLock.withLock({ $0 }) else { return }
            self.latestFrameLock.withLockUnchecked { $0 = nil }
            if self.previewSession.isRunning {
                self.previewSession.stopRunning()
            }
            self.activeDeviceLock.withLock { $0 = nil }
            let callback = self.disconnectHandlerLock.withLock { $0 }
            callback?(disconnectedName)
        }
    }

    public nonisolated func captureOutput(
        _ output: AVCaptureOutput,
        didOutput sampleBuffer: CMSampleBuffer,
        from connection: AVCaptureConnection
    ) {
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let ciImage = CIImage(cvPixelBuffer: pixelBuffer)
        latestFrameLock.withLockUnchecked { $0 = ciImage }
    }
}
