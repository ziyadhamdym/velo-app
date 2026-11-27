# Architecture & Module Responsibilities

## Dependency Direction

```mermaid
flowchart TD
    App["VeloApp (macOS Entry Point, Info.plist, Entitlements)"] --> UI["VeloAppUI (SwiftUI + AppKit Views, Coordinator, DesignSystem)"]
    UI --> Platform["VeloPlatform (ScreenCaptureKit, AVFoundation, Metal/CI, Keychain, Drive, LocalAI)"]
    UI --> Persistence["VeloPersistence (SQLite3 WAL Actor & Repositories)"]
    Platform --> Persistence
    Platform --> Domain["VeloDomain (Models, State Machines, Provider & Player Protocols, Typed Errors)"]
    Persistence --> Domain
```

`VeloDomain` has **zero** macOS UI or ScreenCaptureKit dependencies, keeping core state machines, coordinate math, capability contracts, and API models portable for future Windows or browser-extension clients.

---

## Module Responsibilities

### 1. `VeloDomain`
- **`RecordingStateMachine`**: Deterministic transitions across `Idle`, `RequestingPermissions`, `SelectingSource`, `Preparing`, `CountingDown`, `Recording`, `Paused`, `Finalizing`, `Completed`, `Cancelled`, and `Failed`.
- **`UploadStateMachine`**: Durable offline-first lifecycle across `LocalOnly`, `Queued`, `PreparingUpload`, `Uploading`, `WaitingForNetwork`, `WaitingForAuthentication`, `UploadPaused`, `Uploaded`, `ApplyingPermissions`, `PublishingLink`, `Shared`, and `Failed`, plus `normalizedForAppRestart()`.
- **`SpatialCoordinateCalculator`**: Computes normalized `[0, 1]` coordinates strictly within the aspect-fit rendered video content rectangle (rejecting clicks inside black letterbox/pillarbox bars).
- **`RetryPolicy`**: Truncated exponential backoff with jitter + exact `256 KiB` (`262,144`-byte) chunk alignment required by Google Drive resumable uploads.

### 2. `VeloPersistence`
- **`SQLiteDatabase`**: Actor-isolated C `SQLite3` engine configured with `PRAGMA journal_mode = WAL`, `foreign_keys = ON`, and `busy_timeout = 5000`.
- **`RecordingRepository` / `UploadQueueRepository` / `PreferencesStore`**: Crash-safe local persistence, transcript-aware search, sorting, filtering, and daily upload byte ledger. Sensitive resumable upload session URIs are stored in macOS Keychain rather than SQLite.

### 3. `VeloPlatform`
- **`NativeScreenRecorder`**: `ScreenCaptureKit` (`SCStream`) + `AVAssetWriter` (`H.264` High Profile via VideoToolbox + `48 kHz` stereo AAC, `shouldOptimizeForNetworkUse = true` for fast-start progressive web playback). Supports seamless Pause/Resume by tracking paused `CMTime` offsets across video, system audio, and microphone streams.
- **`FrameCompositor`**: Metal-backed `CIContext` with a bounded `CVPixelBufferPool` rendering privacy region Gaussian blur, click ripples, cursor highlight, damped auto-zoom on clicks, live screen annotations, and circular/rounded-card camera PiP without unbounded memory allocation.
- **`RollingBufferController`**: Opt-in "Record the Past" buffer (disabled by default). Uses `SCClipBufferingOutput` (`@available(macOS 27.0, *)`) for 15s native hardware clip export on macOS 27, with a bounded 10s segmented ring buffer fallback for macOS 26 or 30s/60s windows.
- **`LocalIntelligenceService`**: Optional 100% on-device transcription (`SFSpeechRecognizer` with `requiresOnDeviceRecognition = true` for English `en-US` and Arabic `ar-SA`) paired with `FoundationModels.SystemLanguageModel.default` (strictly on-device) and a deterministic local NLP fallback.

### 4. `VeloAppUI` & `VeloApp`
- `@MainActor @Observable AppCoordinator` serving as the single source of truth across the main `NavigationSplitView` library window, `MenuBarExtra` popover, non-activating `NSPanel` Liquid Glass recording HUD (`sharingType = .none`), live annotation overlay, video trimmer, and 7-tab Settings window.

### 5. `Backend` (Metadata & Branded Web Companion)
- Zero-dependency Node 26 HTTP + `node:sqlite` WAL service implementing `/v1/recordings`, `/v1/shares/:publicId`, comments, replies, spatial pins, interactive polls/approvals, and tasks while enforcing zero video storage and zero media relay.
