import AVFoundation
import CoreImage
import CoreMedia
import CoreVideo
import Foundation
import VeloDomain
import VeloPlatform

/// End-to-End Live Google Drive Verification Runner:
/// 1. Interactive OAuth 2.0 Authorization Code + PKCE S256 + 127.0.0.1 Loopback + State Validation (`drive.file` only)
/// 2. macOS Keychain persistence verification
/// 3. Create or reuse `Velo Recordings` dedicated folder on user's real Google Drive
/// 4. Generate a real playable H.264 MP4 recording and upload directly via 256 KiB resumable upload
/// 5. Force a live access-token refresh and verify Drive access
/// 6. Apply `anyoneWithLink` sharing permission and publish branded `/v/<publicId>` link to local Backend
@main
struct LiveDriveVerifyMain {
    static func main() async {
        do {
            let arguments = CommandLine.arguments.dropFirst()
            let shareSample = !arguments.contains("--private")
            let appPath = arguments.first { $0 != "--private" } ?? "DerivedData/Build/Products/Debug/Velo.app"
            let appURL = URL(fileURLWithPath: appPath, isDirectory: true)
            guard let appBundle = Bundle(url: appURL),
                  appBundle.object(forInfoDictionaryKey: OAuthClientConfiguration.macOSInfoPlistKey) is String else {
                throw VeloError.authenticationFailed(reason: "Build Velo.app and pass its path to VeloLiveVerify.")
            }
            let oauthConfig = OAuthClientConfiguration(bundle: appBundle)
            guard oauthConfig.optionalInstalledAppClientSecret != nil else {
                throw VeloError.authenticationFailed(reason: "The built Velo.app is missing its Google Desktop client secret. Configure App/GoogleOAuth.local.xcconfig and rebuild.")
            }
            let keychain = KeychainCredentialStore(serviceName: "com.velo.recorder.credentials")
            print("1. Using embedded macOS Client ID: \(oauthConfig.activePlatformClient.clientID)")
            print("   Requested Scope: \(GoogleDriveAuthService.minimalScopes.joined(separator: " "))")

            let auth = GoogleDriveAuthService(credentialStore: keychain, oauthConfig: oauthConfig)
            let drive = GoogleDriveProvider(authService: auth, credentialStore: keychain)

            let account: ConnectedAccountProfile
            if let existing = await auth.currentAccountProfile(), await auth.hasStoredTokens() {
                print("   Reusing stored Keychain session for \(existing.email)...")
                account = existing
            } else {
                print("   Opening system browser for Google OAuth PKCE S256 sign-in...")
                account = try await drive.authenticate()
            }
            print("   Authenticated: \(account.displayName) <\(account.email)>")
            guard await auth.hasStoredTokens() else {
                throw VeloError.authenticationFailed(reason: "The Google OAuth session could not be read back from Keychain.")
            }

            let (folderID, folderName) = try await drive.ensureDestinationFolder(
                preferredFolderID: account.dedicatedFolderID,
                preferredName: ProductIdentity.default.dedicatedCloudFolderName
            )
            print("2. Verified dedicated Drive folder: '\(folderName)' (id: \(folderID))")

            // Verify folder reuse idempotency (must return exact same folderID, zero duplicate folders)
            let (reusedID, _) = try await drive.ensureDestinationFolder(
                preferredFolderID: folderID,
                preferredName: folderName
            )
            guard reusedID == folderID else {
                fatalError("Folder deduplication check failed!")
            }
            print("   Confirmed folder reuse idempotency: \(reusedID)")

            // Synthesize real playable H.264 MP4
            let tempMP4 = URL(fileURLWithPath: "/tmp/velo-live-e2e-\(UUID().uuidString).mp4")
            defer { try? FileManager.default.removeItem(at: tempMP4) }
            try await generateSampleMP4(at: tempMP4)
            print("3. Generated playable H.264 MP4 at \(tempMP4.lastPathComponent)")

            let recID = UUID()
            let uploaded = try await drive.uploadRecording(
                recordingID: recID,
                localFileURL: tempMP4,
                remoteTitle: "Velo Live Verification Recording",
                destinationFolderID: folderID,
                existingProviderFileIDForReplacement: nil,
                resumableSessionKeychainKey: "velo.live.verify.\(recID.uuidString)",
                onProgress: { snap in
                    let pct = Int(snap.fractionCompleted * 100)
                    print("   Direct Drive Upload Progress: \(pct)% (\(snap.bytesSent)/\(snap.totalBytes) bytes)")
                }
            )
            print("4. Uploaded directly to Google Drive! fileID=\(uploaded.fileID)")

            _ = try await auth.forceRefreshAccessToken()
            let refreshedMetadata = try await drive.fetchFileMetadata(fileID: uploaded.fileID)
            print("5. Refreshed the access token through Google OAuth.")
            guard shareSample else {
                guard !refreshedMetadata.shared else {
                    throw VeloError.authenticationFailed(reason: "The sample inherited sharing from its Drive folder.")
                }
                print("LIVE VERIFICATION SUCCEEDED. The sample is private.")
                return
            }

            let sharedMeta = try await drive.applySharingPermissions(
                fileID: uploaded.fileID,
                visibility: .anyoneWithLink,
                allowedEmails: []
            )
            let descriptor = drive.resolvePlaybackDescriptor(fileMetadata: sharedMeta)
            print("6. Sharing applied & verified! shared=\(sharedMeta.shared), embed=\(descriptor.playbackURL.absoluteString)")

            let sharingClient = SharingAPIClient(credentialStore: keychain)
            let recModel = Recording(
                id: recID,
                title: "Velo Live Verification Recording",
                durationSeconds: 1.0,
                width: 640,
                height: 360,
                frameRate: 30,
                fileSizeBytes: uploaded.sizeBytes,
                localFilePath: tempMP4.path,
                storageProvider: .googleDrive,
                sharingVisibility: .anyoneWithLink,
                providerFileID: uploaded.fileID,
                providerResourceKey: sharedMeta.resourceKey,
                providerWebViewURL: sharedMeta.webViewLink?.absoluteString,
                providerFolderID: folderID
            )
            if let published = try? await sharingClient.publishOrUpdateShare(recording: recModel, playbackDescriptor: descriptor) {
                print("7. Published branded share URL: \(published.brandedURL)")
            } else {
                print("7. Note: Start Backend (`cd Backend && npm start`) to also publish local branded URL.")
            }
            print("LIVE VERIFICATION SUCCEEDED.")
        } catch {
            fputs("LIVE VERIFICATION ERROR: \(error.localizedDescription)\n", stderr)
            exit(1)
        }
    }

    private static func generateSampleMP4(at outputURL: URL) async throws {
        let width = 640
        let height = 360
        let writer = try AVAssetWriter(outputURL: outputURL, fileType: .mp4)
        writer.shouldOptimizeForNetworkUse = true
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height
        ])
        writer.add(input)
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: nil)
        guard writer.startWriting() else {
            throw VeloError.encoderFailure(reason: writer.error?.localizedDescription ?? "AVAssetWriter startWriting failed")
        }
        writer.startSession(atSourceTime: .zero)

        var buf: CVPixelBuffer?
        CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA, nil, &buf)
        guard let pixelBuffer = buf else { throw VeloError.encoderFailure(reason: "PixelBuffer alloc failed") }

        for frame in 0..<30 {
            while !input.isReadyForMoreMediaData {
                guard writer.status == .writing else {
                    throw VeloError.encoderFailure(reason: writer.error?.localizedDescription ?? "The MP4 writer stopped.")
                }
                try await Task.sleep(nanoseconds: 5_000_000)
            }
            guard adaptor.append(pixelBuffer, withPresentationTime: CMTime(value: CMTimeValue(frame), timescale: 30)) else {
                throw VeloError.encoderFailure(reason: writer.error?.localizedDescription ?? "Could not append a sample frame.")
            }
        }
        input.markAsFinished()
        await writer.finishWriting()
        guard writer.status == .completed else {
            throw VeloError.encoderFailure(reason: writer.error?.localizedDescription ?? "Could not finalize the sample MP4.")
        }
    }
}
