import Foundation
import Testing
@testable import VeloDomain

@Suite("VeloDomain Unit Tests")
struct VeloDomainTests {

    @Test("RecordingStateMachine enforces valid lifecycle transitions and rejects invalid ones")
    func recordingStateMachineTransitions() throws {
        var machine = RecordingStateMachine()
        #expect(machine.state == .idle)

        // Illegal transition from Idle -> stop must throw
        #expect(throws: VeloError.self) {
            try machine.apply(.stop)
        }

        try machine.apply(.requestPermissions)
        #expect(machine.state == .requestingPermissions)

        try machine.apply(.permissionsGranted)
        #expect(machine.state == .selectingSource)

        try machine.apply(.sourceConfirmed)
        #expect(machine.state == .preparing)

        try machine.apply(.startCountdown(seconds: 3))
        #expect(machine.state == .countingDown(secondsRemaining: 3))

        let t0 = Date(timeIntervalSince1970: 1_000)
        try machine.apply(.beginRecording(at: t0))
        #expect(machine.state.isActiveSession)

        // Accumulate 12.5s before pause
        let tPause = t0.addingTimeInterval(12.5)
        try machine.apply(.pause(at: tPause))
        #expect(machine.state == .paused(accumulatedDuration: 12.5))

        // Pause for 30s, then resume and record 7.5s more -> total elapsed should be 20.0s
        let tResume = tPause.addingTimeInterval(30.0)
        try machine.apply(.resume(at: tResume))
        let elapsed = machine.state.elapsedDuration(at: tResume.addingTimeInterval(7.5))
        #expect(abs(elapsed - 20.0) < 0.001)

        try machine.apply(.stop)
        #expect(machine.state == .finalizing)

        let id = UUID()
        try machine.apply(.finalizationSucceeded(recordingID: id))
        #expect(machine.state == .completed(recordingID: id))
    }

    @Test("UploadStateMachine transitions and crash-restart normalization preserve durability")
    func uploadStateMachineAndRecovery() throws {
        var upload = UploadStateMachine()
        #expect(upload.state == .localOnly)

        try upload.apply(.enqueue)
        #expect(upload.state == .queued)

        try upload.apply(.beginPreparing)
        try upload.apply(.progress(bytesSent: 8 * 1024 * 1024, totalBytes: 32 * 1024 * 1024))
        #expect(upload.state.normalizedForAppRestart() == .queued)

        try upload.apply(.lostNetwork(resumeOffset: 8 * 1024 * 1024))
        #expect(upload.state == .waitingForNetwork(resumeOffset: 8 * 1024 * 1024))

        try upload.apply(.resume)
        try upload.apply(.beginPreparing)
        try upload.apply(.finishUpload(providerFileID: "drive_file_123"))
        #expect(upload.state == .uploaded(providerFileID: "drive_file_123"))

        try upload.apply(.beginApplyingPermissions(providerFileID: "drive_file_123"))
        #expect(upload.state.normalizedForAppRestart() == .uploaded(providerFileID: "drive_file_123"))

        try upload.apply(.beginPublishingLink(providerFileID: "drive_file_123"))
        try upload.apply(.finishSharing(publicShareID: "7Xq9mT2kP4nR", shareURL: "https://velo.example/v/7Xq9mT2kP4nR"))
        #expect(upload.state == .shared(publicShareID: "7Xq9mT2kP4nR", shareURL: "https://velo.example/v/7Xq9mT2kP4nR"))
    }

    @Test("SpatialCoordinateCalculator normalizes relative to contained video rect and rejects letterbox clicks")
    func spatialCoordinatesAcrossLetterboxAndPillarbox() {
        // 1920×1080 (16:9) video inside a tall 400×600 container -> rendered video is 400×225 centered at Y=[187.5 ... 412.5]
        let rect = SpatialCoordinateCalculator.containedVideoRect(
            containerWidth: 400,
            containerHeight: 600,
            videoWidth: 1920,
            videoHeight: 1080
        )
        #expect(rect != nil)
        #expect(abs((rect?.originY ?? 0) - 187.5) < 0.001)
        #expect(abs((rect?.height ?? 0) - 225.0) < 0.001)

        // Click inside top black letterbox bar (y = 50) must be rejected (nil)
        let inBlackBar = SpatialCoordinateCalculator.normalizePoint(
            containerX: 200,
            containerY: 50,
            containerWidth: 400,
            containerHeight: 600,
            videoWidth: 1920,
            videoHeight: 1080
        )
        #expect(inBlackBar == nil)

        // Click at exact center of container (200, 300) must normalize to (0.5, 0.5)
        let centerNorm = SpatialCoordinateCalculator.normalizePoint(
            containerX: 200,
            containerY: 300,
            containerWidth: 400,
            containerHeight: 600,
            videoWidth: 1920,
            videoHeight: 1080
        )
        #expect(centerNorm != nil)
        #expect(abs((centerNorm?.x ?? 0) - 0.5) < 0.0001)
        #expect(abs((centerNorm?.y ?? 0) - 0.5) < 0.0001)

        // Project (0.5, 0.5) onto an ultrawide 1200×450 pillarboxed container -> video is 800×450 at originX=200 -> center=(600, 225)
        let anchor = SpatialAnnotationAnchor(x: 0.5, y: 0.5)
        let projected = SpatialCoordinateCalculator.projectToContainer(
            anchor: anchor,
            containerWidth: 1200,
            containerHeight: 450,
            videoWidth: 1920,
            videoHeight: 1080
        )
        #expect(abs((projected?.originX ?? 0) - 600.0) < 0.001)
        #expect(abs((projected?.originY ?? 0) - 225.0) < 0.001)
    }

    @Test("TimestampFormatter formats and parses MM:SS and HH:MM:SS accurately")
    func timestampFormattingAndParsing() {
        #expect(TimestampFormatter.formatMilliseconds(84_000) == "01:24")
        #expect(TimestampFormatter.formatMilliseconds(3_725_000) == "1:02:05")
        #expect(TimestampFormatter.parseToMilliseconds("01:24") == 84_000)
        #expect(TimestampFormatter.parseToMilliseconds("1:02:05") == 3_725_000)
        #expect(TimestampFormatter.parseToMilliseconds("01:75") == nil)
        #expect(TimestampFormatter.parseToMilliseconds("invalid") == nil)
    }

    @Test("PublicIDGenerator produces cryptographically unique Base62 identifiers")
    func publicIDUniquenessAndCharset() {
        let allowed = CharacterSet.alphanumerics
        var seen = Set<String>()
        for _ in 0..<500 {
            let id = PublicIDGenerator.generate(length: 12)
            #expect(id.count == 12)
            #expect(id.unicodeScalars.allSatisfy { allowed.contains($0) })
            seen.insert(id)
        }
        #expect(seen.count == 500)
    }

    @Test("RetryPolicy enforces Google Drive 256 KiB chunk alignment and bounded jitter backoff")
    func retryAndChunkAlignment() {
        let chunk1 = RetryPolicy.alignedChunkLength(
            preferredChunkSize: 8 * 1024 * 1024 + 137, // Misaligned input
            remainingBytes: 25 * 1024 * 1024
        )
        #expect(chunk1 % RetryPolicy.googleDriveChunkAlignmentBytes == 0)
        #expect(chunk1 == 8 * 1024 * 1024)

        // Final chunk smaller than preferred size must return exact remaining bytes
        let finalChunk = RetryPolicy.alignedChunkLength(
            preferredChunkSize: 8 * 1024 * 1024,
            remainingBytes: 412_999
        )
        #expect(finalChunk == 412_999)

        let policy = RetryPolicy(maxAttempts: 5, baseDelaySeconds: 1.0, maxDelaySeconds: 16.0)
        for attempt in 1...6 {
            let d = policy.delaySeconds(forAttempt: attempt)
            #expect(d >= 0.25 && d <= 16.0)
        }
    }

    @Test("Provider and Player capabilities honestly distinguish Google Drive Embed vs Direct HTML5 Media")
    func capabilityProfilesAreHonest() {
        #expect(ProviderCapabilities.googleDriveVerified.resumableUploads == true)
        #expect(ProviderCapabilities.googleDriveVerified.embeddedIframePlayback == true)
        #expect(ProviderCapabilities.googleDriveVerified.directBrowserPlayback == false)
        #expect(ProviderCapabilities.googleDriveVerified.programmaticPlaybackControl == false)

        #expect(PlayerCapabilities.googleDriveEmbedded.supportsSpatialAnnotations == false)
        #expect(PlayerCapabilities.googleDriveEmbedded.supportsAutoSyncedTimestamps == false)
        #expect(PlayerCapabilities.googleDriveEmbedded.supportsManualTimestamps == true)

        #expect(PlayerCapabilities.directHTML5Media.supportsSpatialAnnotations == true)
        #expect(PlayerCapabilities.directHTML5Media.canSeekProgrammatically == true)
    }

    @Test("VideoQualityPreset produces even H.264 dimensions and VeloError exposes recovery actions")
    func qualityPresetsAndErrorMapping() {
        let dims = VideoQualityPreset.p720.scaledDimensions(sourceWidth: 3024, sourceHeight: 1964)
        #expect(dims.height == 720)
        #expect(dims.width % 2 == 0)

        let err = VeloError.screenRecordingPermissionDenied
        #expect(err.recoveryAction == .openScreenRecordingSettings)
        #expect(err.localizedDescription.contains("System Settings"))
    }

    @Test("OAuthClientConfiguration embeds macOS Desktop Client ID and prepares separate Windows Client ID slot")
    func multiPlatformOAuthConfiguration() {
        let config = OAuthClientConfiguration.default
        #expect(config.macOSClient.clientID == "390306369936-u0usbeon4o6uitd2t6hjl6bfnu9tk3tk.apps.googleusercontent.com")
        #expect(config.macOSClient.isConfigured == true)
        #expect(config.macOSClient.reversedClientIDScheme == "com.googleusercontent.apps.390306369936-u0usbeon4o6uitd2t6hjl6bfnu9tk3tk")
        #expect(config.activePlatformClient.platformName == "macOS")
        #expect(config.windowsClient.platformName == "Windows")
        #expect(config.windowsClient.isConfigured == false)

        let withWindows = OAuthClientConfiguration(
            windowsClientID: "999888777-winclient.apps.googleusercontent.com"
        )
        #expect(withWindows.windowsClient.isConfigured == true)
        #expect(withWindows.windowsClient.clientID == "999888777-winclient.apps.googleusercontent.com")

        #expect(VeloError.oauthTestingTokenExpired.recoveryAction == .reconnectStorageAccount)
    }
}
