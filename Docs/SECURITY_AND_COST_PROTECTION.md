# Security, Privacy & Cost Protection Review

## 1. Environment & Secret Hygiene
- `.env` and `.env.*` files are excluded in `.gitignore` and never read, inspected, or committed.
- Configuration references only explicit environment variable names (`VELO_GOOGLE_CLIENT_ID`, `VELO_PORT`, `VELO_HOST`, `VELO_DB_PATH`) or user-configured preferences.
- Native OAuth tokens, owner API bearer tokens, and active Google Drive resumable upload session URIs are stored exclusively in **macOS Keychain** (`kSecClassGenericPassword`, `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`) and never logged or sent to the metadata API.

## 2. Backend & Web Security Controls
- **IDOR & Ownership Enforcement**: Every mutation on `/v1/recordings/:id` and `/v1/shares/:publicId` verifies `rec.owner_id === currentUser.id` on the server. Comment edits/deletes require matching recording ownership or SHA-256 `author_token_hash`.
- **XSS & Injection Prevention**: SQLite queries use parameterized prepared statements exclusively; viewer DOM rendering uses `textContent` and DOM element construction (never `innerHTML` with user data); strict `Content-Security-Policy` blocks inline scripts and untrusted `frame-src` origins.
- **SSRF & Credential Leak Prevention**: `validatePlaybackUrl` enforces HTTPS (or localhost test harness), blocks private network/cloud metadata IPs (`169.254.169.254`, `10.0.0.0/8`, `192.168.0.0/16`), restricts embed origins to `drive.google.com` / `youtube.com`, and rejects URLs containing `access_token`, `refresh_token`, or `client_secret`.
- **Abuse & Rate Limiting**: In-memory token-bucket rate limiter (`HTTP 429`), socket-level `128 KiB` cutoff, and `64 KiB` JSON body limit.

## 3. Recording & AI Privacy
- Permissions (Screen, Microphone, Camera, Speech Recognition) are requested lazily only when the user enables the corresponding feature.
- "Record the Past" rolling clip buffering is **disabled by default** and displays a prominent `"Buffer Active"` badge when opted into.
- Floating HUD and annotation controls set `NSPanel.sharingType = .none` and pass their window IDs into `SCContentFilter` exclusions.
- Local AI uses `SFSpeechURLRecognitionRequest.requiresOnDeviceRecognition = true` and `FoundationModels.SystemLanguageModel.default` (strictly on-device; never Private Cloud Compute or external LLM APIs).

## 4. Zero Mandatory Recurring Cost Safeguards
- Zero video object storage, zero transcoding servers, zero media proxy/CDN bandwidth, and zero paid AI API calls.
- Local `daily_upload_ledger` halts automated uploads at `700 GiB/day` before hitting Google Drive's `750 GB/day` hard account quota.
- Truncated exponential backoff with full jitter prevents retry storms during provider rate limiting (`429` / `503`).
