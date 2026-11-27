# Google OAuth 2.0 & Google Drive Integration Guide

## 1. Embedded Multi-Platform Client ID Architecture (Zero `.env` Usage)
- **macOS Desktop Client ID**: Embedded in `Velo.xcodeproj` (`GOOGLE_OAUTH_MACOS_CLIENT_ID = 390306369936-u0usbeon4o6uitd2t6hjl6bfnu9tk3tk.apps.googleusercontent.com`), injected into `App/Info.plist` (`VeloGoogleOAuthClientID`), and resolved via `OAuthClientConfiguration` (`Sources/VeloDomain/Providers/OAuthClientConfiguration.swift`).
- **Windows Readiness**: `OAuthClientConfiguration` includes a dedicated `windowsClient` descriptor (`GOOGLE_OAUTH_WINDOWS_CLIENT_ID`) resolved automatically under `#if os(Windows)`, allowing a separate Desktop Client ID for the future Windows build without UI or domain changes.
- **No UI Client ID Input & Zero `.env` Files**: Manual Client ID text fields have been removed from both Onboarding and Settings, and no `.env` file is ever read or referenced.

## 2. Authorization Code + PKCE S256 + Loopback + State Validation
- Clicking **Connect Google Drive** immediately starts an ephemeral loopback listener on `http://127.0.0.1:<port>`, generates a cryptographic RFC 7636 `code_verifier` / `S256` `code_challenge` and random `state`, and opens the macOS default browser.
- Requests **strictly `https://www.googleapis.com/auth/drive.file` only** (zero `openid`, `email`, `profile`, or broad `drive` scopes).
- User display name and email are retrieved via `GET https://www.googleapis.com/drive/v3/about?fields=user(displayName,emailAddress,permissionId)` using the `drive.file` token.
- Tokens are stored exclusively in **macOS Keychain** (`kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`).

The Velo macOS client uses its matching Desktop app client secret for authorization-code exchange and refresh. Copy `installed.client_secret` from the matching Google Cloud credential JSON into the ignored local file `App/GoogleOAuth.local.xcconfig` as `GOOGLE_OAUTH_MACOS_CLIENT_SECRET = <value>`. Both Xcode configurations embed it as `VeloGoogleOAuthClientSecret` in the built app's `Info.plist`.

To verify with the built app's credentials, run the following from the project root. The verifier uses the signed-in account, creates or reuses the Velo folder, uploads a generated MP4, and enables anyone-with-link sharing on that sample.

```sh
xcodebuild -project Velo.xcodeproj -scheme Velo -configuration Debug -derivedDataPath DerivedData build
swift run VeloLiveVerify DerivedData/Build/Products/Debug/Velo.app
```

Pass `--private` to verify upload and token refresh with a private sample.

## 3. OAuth "Testing" Mode Token Expiration Handling
- **1-Hour `access_token` Expiry**: `GoogleDriveAuthService` refreshes expiring tokens proactively (with coalesced single-flight refresh) and reactively if any Drive request or resumable upload chunk encounters `HTTP 401`.
- **7-Day Google OAuth "Testing" `refresh_token` Expiry (`HTTP 400 invalid_grant`)**: When a Google Cloud project's OAuth Consent Screen is in **Testing** status, Google expires refresh tokens after 7 days. Velo detects `invalid_grant`, purges stale Keychain tokens while preserving `ConnectedAccountProfile` and `dedicatedFolderID`, transitions queued uploads to `WaitingForAuthentication`, surfaces `VeloError.oauthTestingTokenExpired` with a one-click **Reconnect Google Drive** recovery button, and automatically resumes queued uploads upon reconnection.

## 4. Dedicated `Velo Recordings` Folder & Direct Uploads
- Velo reuses stored `dedicatedFolderID` first, reconciles by `appProperties: { veloManagedFolder: "true" }` to avoid duplicate `Velo Recordings` folders, and streams `256 KiB`-aligned resumable chunks directly to the user's Google Drive.
