import Foundation

public enum SharingVisibility: String, Sendable, Codable, CaseIterable, Identifiable {
    case privateAccess = "private"
    case anyoneWithLink = "anyone_with_link"
    case restricted = "restricted"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .privateAccess: return "Private (Only You)"
        case .anyoneWithLink: return "Anyone with the Link"
        case .restricted: return "Restricted Collaborators"
        }
    }

    public var privacyDisclosure: String {
        switch self {
        case .privateAccess:
            return "File stays private in your cloud storage. Only you can view it while signed in."
        case .anyoneWithLink:
            return "Enables 'Anyone with the link can view' on your Google Drive file so recipients can play it without signing in. Note: anyone who obtains the underlying Google Drive link can also view the video."
        case .restricted:
            return "Grants access only to specific Google email addresses you authorize."
        }
    }
}

public enum SharingStatus: String, Sendable, Codable, Equatable {
    case notShared = "not_shared"
    case privateLinkCreated = "private_link"
    case processingOnProvider = "processing_on_provider"
    case active = "active"
    case revoked = "revoked"
    case remoteDeleted = "remote_deleted"
}

public struct ShareLinkRecord: Sendable, Codable, Equatable, Identifiable {
    public var id: UUID
    public var recordingID: UUID
    public var publicID: String
    public var brandedURL: URL
    public var visibility: SharingVisibility
    public var allowedEmails: [String]
    public var status: SharingStatus
    public var recordingVersion: Int
    public var expiresAt: Date?
    public var createdAt: Date
    public var updatedAt: Date

    public init(
        id: UUID = UUID(),
        recordingID: UUID,
        publicID: String,
        brandedURL: URL,
        visibility: SharingVisibility,
        allowedEmails: [String] = [],
        status: SharingStatus,
        recordingVersion: Int = 1,
        expiresAt: Date? = nil,
        createdAt: Date = Date(),
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.recordingID = recordingID
        self.publicID = publicID
        self.brandedURL = brandedURL
        self.visibility = visibility
        self.allowedEmails = allowedEmails
        self.status = status
        self.recordingVersion = recordingVersion
        self.expiresAt = expiresAt
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }
}
