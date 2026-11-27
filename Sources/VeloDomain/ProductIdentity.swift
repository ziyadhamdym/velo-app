import Foundation

/// Central configurable product identity so branding, storage folder naming,
/// URL scheme, and quota safeguards remain decoupled from business logic.
public struct ProductIdentity: Sendable, Codable, Equatable {
    public var productName: String
    public var tagline: String
    public var bundleIdentifier: String
    public var urlScheme: String
    public var dedicatedCloudFolderName: String
    public var defaultAPIBaseURL: URL
    public var defaultShareBaseURL: URL
    /// Soft daily upload ceiling per user (700 GiB) below Google Drive's 750 GiB/day hard cap.
    public var dailyUploadSoftLimitBytes: Int64
    /// Maximum allowed metadata request payload size (64 KiB) to guarantee no media bytes traverse the API.
    public var maxMetadataPayloadBytes: Int
    /// Minimum required free local disk space before starting a recording (512 MiB).
    public var minimumFreeDiskBytes: Int64

    public init(
        productName: String = "Velo",
        tagline: String = "Your recordings. Your storage. Your rules.",
        bundleIdentifier: String = "com.velo.recorder",
        urlScheme: String = "velo",
        dedicatedCloudFolderName: String = "Velo Recordings",
        defaultAPIBaseURL: URL = URL(string: "https://velo-sharing.ziyadhamdym.workers.dev")!,
        defaultShareBaseURL: URL = URL(string: "https://velo-sharing.ziyadhamdym.workers.dev")!,
        dailyUploadSoftLimitBytes: Int64 = 700 * 1024 * 1024 * 1024,
        maxMetadataPayloadBytes: Int = 64 * 1024,
        minimumFreeDiskBytes: Int64 = 512 * 1024 * 1024
    ) {
        self.productName = productName
        self.tagline = tagline
        self.bundleIdentifier = bundleIdentifier
        self.urlScheme = urlScheme
        self.dedicatedCloudFolderName = dedicatedCloudFolderName
        self.defaultAPIBaseURL = defaultAPIBaseURL
        self.defaultShareBaseURL = defaultShareBaseURL
        self.dailyUploadSoftLimitBytes = dailyUploadSoftLimitBytes
        self.maxMetadataPayloadBytes = maxMetadataPayloadBytes
        self.minimumFreeDiskBytes = minimumFreeDiskBytes
    }

    public static let `default` = ProductIdentity()
}
