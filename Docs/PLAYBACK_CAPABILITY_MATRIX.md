# Phase 0 Engineering Investigation: Playback Capability Matrix

## Core Research Question
> **Can a video stored in a user's Google Drive account be played through our branded interactive web experience without routing video bytes through our infrastructure?**

**Verified Answer**:
- **Yes — via `GoogleDriveEmbeddedPlayer` (`https://drive.google.com/file/d/{FILE_ID}/preview`)**, zero video bytes traverse our infrastructure, files >100 MB stream reliably using Google's adaptive transcoder, Google Workspace permissions are honored natively, and owner OAuth credentials are never exposed. However, because Google's cross-origin `/preview` iframe exposes **no documented `postMessage` or JS control API**, automatic timestamp synchronization, programmatic seeking, and spatial video overlays are **unsupported** on Google Drive embeds and are transparently disabled/degraded to manual `MM:SS` timestamp references.
- **Direct HTML5 `<video>` streaming (`DirectMediaPlayer`) is NOT viable for Google Drive without a backend proxy**: `webContentLink` returns an HTML virus-scan interstitial (`text/html`) for videos >100 MB, omits permissive CORS headers, cannot attach `Authorization: Bearer` headers for restricted files without leaking credentials, and hits aggressive per-file download bandwidth throttles (`403`). Proxying through our server would violate the zero-video-bandwidth architectural constraint. `DirectMediaPlayer` **is** implemented and verified for providers that natively serve CORS + HTTP `206 Partial Content` streams (e.g., personal S3/R2 buckets and local preview/harness media), where it unlocks full custom controls, synced timestamps, and Figma-style spatial annotations.

---

## Evidence-Based Capability Matrix

| Capability / Criterion | Approach A: Google Drive Embedded (`/preview`) | Approach B: Direct Google Drive `<video>` (`alt=media` / `webContentLink`) | Direct CORS Object Storage (`DirectMediaPlayer` — S3/R2/Local) | Approach C: Optional YouTube Unlisted (`YouTubeEmbeddedPlayer`) |
| :--- | :--- | :--- | :--- | :--- |
| **0 Video Bytes via Velo Backend** | **Verified Supported** | Verified Supported (until broken) | **Verified Supported** | **Verified Supported** |
| **Anonymous Playback (Shared Link)** | **Verified Supported** (`anyone` reader) | Fails >100 MB (`text/html` interstitial) | **Verified Supported** | Blocked (locked `private` until YT Compliance Audit) |
| **Authenticated Restricted Playback** | **Verified Supported** (Google session; Safari ITP may prompt) | **Unsupported** (`<video>` cannot send Bearer header safely) | Supported via presigned URLs | Unsupported for external viewers on `private` videos |
| **Large Videos (>100 MB – Multi-GB)** | **Verified Supported** (Google HLS/DASH) | **Unsupported** (Virus-scan warning HTML breaks decoder) | **Verified Supported** (`206 Partial Content` Range) | **Verified Supported** |
| **Programmatic Play / Pause / Seek** | **Unsupported** (Cross-origin sandbox, no `postMessage` API) | Supported only when stream loads | **Verified Supported** | **Verified Supported** (`YT.Player` IFrame API) |
| **Read Current Playback Time** | **Unsupported** | Supported only when stream loads | **Verified Supported** | **Verified Supported** |
| **Auto-Synced Timestamp Comments** | **Unsupported** (Degrades cleanly to manual `MM:SS`) | Unreliable on Drive | **Verified Supported** | **Verified Supported** |
| **Spatial Video Pin Annotations** | **Unsupported** (Disabled honestly in UI & API) | Unreliable on Drive | **Verified Supported** (Contained-video-rect normalized `[0,1]`) | **Unsupported** (Prohibited by YouTube ToS overlay policy) |
| **Provider Processing Delay** | 15s – several minutes post-upload | Immediate raw bytes (under 100 MB) | Immediate (fast-start `moov` MP4) | Minutes (SD/HD transcode queue) |
| **Owner Credential Safety** | **Safe** (No OAuth token or API key in page) | **Unsafe** if API key / Bearer token exposed to client | **Safe** (Read-only object URL) | **Safe** |

---

## Executable Verification
Run `node Scripts/phase0_playback_probe.mjs` or open `http://127.0.0.1:8787/harness.html` while running the backend service to inspect live capabilities, simulated `206` Range slices, `415` media upload rejection, and `PerformanceObserver` resource routing.
