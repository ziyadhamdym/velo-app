# Velo — Native macOS Screen Recording & Interactive Video Collaboration Platform

> **Your recordings. Your storage. Your rules.**

Velo is a native macOS 26 / 27 screen recording and asynchronous video collaboration platform built with **Swift 6.4**, **SwiftUI**, **AppKit**, **ScreenCaptureKit**, **AVFoundation**, **VideoToolbox**, **CoreImage / Metal**, **SQLite3 WAL**, and a lightweight **zero-video-bandwidth** `/v1` metadata & branded viewing companion service.

---

## Core Architectural Guarantees

1. **Bring Your Own Storage (BYOS)**: Recordings are finalized locally as fast-start H.264/AAC MP4 files and uploaded directly from the user's Mac to their own Google Drive (`drive.file` minimal scope).
2. **Zero Video Storage or Relay on Velo Infrastructure**: The `/v1` backend rejects `video/*`, `audio/*`, `multipart/form-data`, and `application/octet-stream` requests (`HTTP 415 MEDIA_PAYLOAD_FORBIDDEN`) and enforces a `64 KiB` JSON payload cap (`HTTP 413`). Video bytes flow strictly between the user's Mac, their cloud storage provider, and authorized viewers.
3. **Offline-First Native Reliability**: Users can launch Velo, record displays/windows/apps/regions with camera PiP, microphone, system audio, cursor highlights, privacy region blur, and live annotations, preview/trim locally, and manage their library completely offline.
4. **Honest Capability-Aware Playback**: The branded web viewer (`/v/:publicId`) dynamically adapts to verified provider capabilities (`GoogleDriveEmbeddedPlayer`, `DirectMediaPlayer`, `YouTubeEmbeddedPlayer`)—never faking synchronized timestamps or spatial canvas overlays over cross-origin sandboxed players that do not support them.

---

## Repository Layout

- `Package.swift` & `Velo.xcodeproj` — Reproducible Swift 6 package & native macOS Xcode project (`macOS 26.0+` deployment target, `macOS 27.0` `@available` checks)
- `App/` — `VeloApp.swift` entry point, `Info.plist` usage descriptions, and `Velo.entitlements` (Hardened Runtime)
- `Sources/VeloDomain/` — Platform-independent models, `RecordingStateMachine`, `UploadStateMachine`, `StorageProvider` & `PlayerCapabilities`, spatial coordinate math, Base62 public ID generator, and `RetryPolicy`
- `Sources/VeloPersistence/` — ACID `SQLite3` WAL database actor, `RecordingRepository`, `UploadQueueRepository`, and `PreferencesStore`
- `Sources/VeloPlatform/` — `NativeScreenRecorder` (`ScreenCaptureKit` + `AVAssetWriter`), `CameraCaptureService`, `AudioCaptureService`, `FrameCompositor` (Metal/CoreImage), `RollingBufferController` (`SCClipBufferingOutput` on macOS 27 + segmented ring buffer fallback), `VideoPostProcessor`, `KeychainCredentialStore`, `GoogleDriveAuthService` (OAuth 2.0 + PKCE S256), `GoogleDriveProvider`, `UploadQueueCoordinator`, `SharingAPIClient`, `LocalIntelligenceService`, global hotkeys, and floating `NSPanel` HUDs
- `Sources/VeloAppUI/` — Design system (Liquid Glass floating controls), onboarding, menu bar popover, recording setup & HUD, library, video trimmer, collaboration inspector, and 7-tab Settings window
- `Tests/` — `VeloDomainTests` (unit) and `VeloIntegrationTests` (SQLite recovery, OAuth PKCE, resumable Drive chunking, native MP4 composition & trimming)
- `Backend/` — Zero-dependency Node 26 (`node:http` + `node:sqlite`) `/v1` metadata & collaboration service, responsive `/v/:publicId` viewer, and `/harness.html` Phase 0 playback evaluator
- `Scripts/phase0_playback_probe.mjs` — Executable Phase 0 playback feasibility and zero-video-bandwidth verification script
- `Docs/` — Synchronized architecture, playback capability matrix, Google OAuth setup, API contracts, and security/cost documentation

---

## Local Development, Build & Test Instructions

### Prerequisites
- macOS 26.0 or macOS 27.0+ (verified on **macOS 27.2.1** with **Xcode 27.2** and **Swift 6.4.2**)
- Node.js 22.5+ (verified on **Node v26.13.1** with built-in `node:sqlite` and `node:test`)

### 1. Build & Test Native macOS Modules (SwiftPM)
```bash
swift build --package-path .
swift test --package-path .
```

### 2. Build Native `Velo.app` Bundle via Xcode
```bash
xcodebuild -project Velo.xcodeproj -scheme Velo -configuration Debug build
```
Or open `Velo.xcodeproj` directly in Xcode and press **Run (`⌘R`)**.

### 3. Run the Metadata & Branded Viewing Companion Service
```bash
cd Backend
npm start
# Listens on http://127.0.0.1:8787
# Branded share links: http://127.0.0.1:8787/v/<publicId>
# Phase 0 Playback Harness: http://127.0.0.1:8787/harness.html
```

### 4. Run Phase 0 Probe & Web/API Automated Tests
```bash
node Scripts/phase0_playback_probe.mjs
npm --prefix Backend test
```

---

## Default Global Keyboard Shortcuts
- **`⌘⇧R`** — Start / Stop screen recording
- **`⌘⇧P`** — Pause / Resume active recording
- **`⌘⇧K`** — Open recording configuration panel
- **`⌘⇧L`** — Copy latest branded share link

---

## Google Drive OAuth Integration (Bring Your Own Storage)
- **Embedded macOS Desktop Client ID**: Configured in `Velo.xcodeproj` (`GOOGLE_OAUTH_MACOS_CLIENT_ID = 390306369936-u0usbeon4o6uitd2t6hjl6bfnu9tk3tk.apps.googleusercontent.com`) and `App/Info.plist` (`VeloGoogleOAuthClientID`) via `OAuthClientConfiguration`—with zero `.env` files and zero manual Client ID input fields in the UI.
- **One-Click PKCE Flow (`drive.file` Only)**: Clicking **Connect Google Drive** starts an ephemeral `http://127.0.0.1:<port>` loopback listener, opens the system browser with PKCE `S256` and `state` validation, requests **`https://www.googleapis.com/auth/drive.file` only**, stores tokens in **macOS Keychain**, creates/reuses `Velo Recordings`, and handles both 1-hour `access_token` refreshes and 7-day Google OAuth **Testing** `refresh_token` expirations (`invalid_grant`).
- **Google Desktop Client Secret**: The configured Velo macOS client needs its matching secret for Google's token endpoint. Set `GOOGLE_OAUTH_MACOS_CLIENT_SECRET` in the local Xcode configuration at `App/GoogleOAuth.local.xcconfig`.
- **Windows Readiness**: `OAuthClientConfiguration` includes a separate `windowsClient` (`GOOGLE_OAUTH_WINDOWS_CLIENT_ID`) ready for a future native Windows build.

See [Docs/GOOGLE_DRIVE_AND_OAUTH_SETUP.md](Docs/GOOGLE_DRIVE_AND_OAUTH_SETUP.md) and [Docs/PLAYBACK_CAPABILITY_MATRIX.md](Docs/PLAYBACK_CAPABILITY_MATRIX.md) for full details.
