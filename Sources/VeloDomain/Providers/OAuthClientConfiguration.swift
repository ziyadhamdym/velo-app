import Foundation

/// Per-platform Google OAuth 2.0 Desktop Client descriptor.
/// Allows macOS and future native Windows builds to each use their own Google Cloud OAuth Desktop Client ID
/// without reading any `.env` files or exposing manual Client ID fields in the user interface.
public struct PlatformOAuthClientDescriptor: Sendable, Codable, Equatable {
    public let platformName: String
    public let clientID: String
    public let usesLoopbackRedirect: Bool

    public init(platformName: String, clientID: String, usesLoopbackRedirect: Bool = true) {
        self.platformName = platformName
        self.clientID = clientID
        self.usesLoopbackRedirect = usesLoopbackRedirect
    }

    public var isConfigured: Bool {
        !clientID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// Reversed client ID scheme (`com.googleusercontent.apps.<prefix>`) registered in `Info.plist`.
    public var reversedClientIDScheme: String? {
        let suffix = ".apps.googleusercontent.com"
        guard clientID.hasSuffix(suffix) else { return nil }
        let prefix = String(clientID.dropLast(suffix.count))
        guard !prefix.isEmpty else { return nil }
        return "com.googleusercontent.apps.\(prefix)"
    }
}

public struct OAuthClientConfiguration: Sendable, Equatable {
    /// Production/Testing macOS Desktop OAuth 2.0 Client ID embedded via Xcode Build Settings / `Info.plist`.
    public static let embeddedMacOSClientID = "390306369936-u0usbeon4o6uitd2t6hjl6bfnu9tk3tk.apps.googleusercontent.com"

    /// Dedicated slot for the future native Windows Desktop OAuth 2.0 Client ID (Phase 6 expansion).
    public static let embeddedWindowsClientID = ""

    /// Info.plist key populated from Xcode build setting `$(GOOGLE_OAUTH_MACOS_CLIENT_ID)`.
    public static let macOSInfoPlistKey = "VeloGoogleOAuthClientID"
    public static let macOSClientSecretInfoPlistKey = "VeloGoogleOAuthClientSecret"

    public let macOSClient: PlatformOAuthClientDescriptor
    public let windowsClient: PlatformOAuthClientDescriptor
    public let optionalInstalledAppClientSecret: String?

    public init(
        macOSClientID: String? = nil,
        windowsClientID: String? = nil,
        optionalInstalledAppClientSecret: String? = nil,
        bundle: Bundle = .main
    ) {
        let plistClientID = (bundle.object(forInfoDictionaryKey: Self.macOSInfoPlistKey) as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedMacID: String
        if let explicit = macOSClientID?.trimmingCharacters(in: .whitespacesAndNewlines), !explicit.isEmpty {
            resolvedMacID = explicit
        } else if let plistClientID, !plistClientID.isEmpty, !plistClientID.hasPrefix("$(") {
            resolvedMacID = plistClientID
        } else {
            resolvedMacID = Self.embeddedMacOSClientID
        }

        let resolvedWinID = (windowsClientID ?? Self.embeddedWindowsClientID)
            .trimmingCharacters(in: .whitespacesAndNewlines)

        let plistSecret = (bundle.object(forInfoDictionaryKey: Self.macOSClientSecretInfoPlistKey) as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedSecret: String?
        if let explicitSecret = optionalInstalledAppClientSecret?.trimmingCharacters(in: .whitespacesAndNewlines), !explicitSecret.isEmpty {
            resolvedSecret = explicitSecret
        } else if let plistSecret, !plistSecret.isEmpty, !plistSecret.hasPrefix("$(") {
            resolvedSecret = plistSecret
        } else {
            resolvedSecret = nil
        }

        self.macOSClient = PlatformOAuthClientDescriptor(
            platformName: "macOS",
            clientID: resolvedMacID,
            usesLoopbackRedirect: true
        )
        self.windowsClient = PlatformOAuthClientDescriptor(
            platformName: "Windows",
            clientID: resolvedWinID,
            usesLoopbackRedirect: true
        )
        self.optionalInstalledAppClientSecret = resolvedSecret
    }

    /// Resolves the active platform's OAuth client descriptor at compile time (`macOS` vs `Windows`).
    public var activePlatformClient: PlatformOAuthClientDescriptor {
        #if os(Windows)
        return windowsClient
        #else
        return macOSClient
        #endif
    }

    public static let `default` = OAuthClientConfiguration()
}
