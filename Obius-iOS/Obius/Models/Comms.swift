import Foundation
import GRDB

// Comms: persistent conversations between people, keyed by email address.
//
// Unlike notes, this data is shared and the server is the authority on it.
// Messages are append-only, so there is nothing to merge: the device pulls new
// rows, and anything typed offline waits in an outbox (`sendStatus == .pending`)
// until it can be handed to the server. None of it goes through SyncEngine.

// MARK: - Conversation

struct CommsConversation: Codable, Identifiable, Hashable {
    var id: String
    var title: String?

    // Timestamps (milliseconds since epoch, stamped by the server)
    var createdAt: Int64
    var updatedAt: Int64
}

extension CommsConversation: FetchableRecord, PersistableRecord {
    static let databaseTableName = "commsConversations"

    enum Columns: String, ColumnExpression {
        case id, title, createdAt, updatedAt
    }
}

// MARK: - Participant

struct CommsParticipant: Codable, Identifiable, Hashable {
    var id: String
    var conversationId: String
    var userId: String?                 // nil for an address with no Obius account
    var email: String                   // lowercased
    var displayName: String?

    /// Everything up to this moment has been seen by this person.
    var lastReadAt: Int64
    /// Everything up to this moment needs nothing more from this person.
    /// A newer message reopens the conversation.
    var resolvedAt: Int64

    /// Name to show for this person: their display name, or the part of the
    /// address before the @.
    var name: String {
        if let displayName, !displayName.trimmingCharacters(in: .whitespaces).isEmpty {
            return displayName
        }
        return email.components(separatedBy: "@").first ?? email
    }
}

extension CommsParticipant: FetchableRecord, PersistableRecord {
    static let databaseTableName = "commsParticipants"

    enum Columns: String, ColumnExpression {
        case id, conversationId, userId, email, displayName, lastReadAt, resolvedAt
    }
}

// MARK: - Message

enum CommsMessageKind: String, Codable {
    case message
    case share      // hands over a share link to a node / page
}

enum CommsSendStatus: String, Codable {
    case sent       // on the server (ours or someone else's)
    case pending    // typed here, waiting in the outbox
    case failed     // the server refused it; will not be retried automatically
}

struct CommsMessage: Codable, Identifiable, Hashable {
    var id: String
    var conversationId: String
    var senderUserId: String?
    var senderEmail: String
    var senderName: String?

    var kind: CommsMessageKind
    var body: String
    var shareSlug: String?
    var shareTitle: String?

    /// Server time once sent; device time while pending.
    var createdAt: Int64

    var sendStatus: CommsSendStatus
    var sendError: String?

    /// One-line summary for the conversation list.
    var preview: String {
        switch kind {
        case .share:
            let title = shareTitle?.isEmpty == false ? shareTitle! : "a page"
            return body.isEmpty ? "Shared \(title)" : body
        case .message:
            return body
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .replacingOccurrences(of: "\n", with: " ")
        }
    }

    var senderDisplayName: String {
        if let senderName, !senderName.trimmingCharacters(in: .whitespaces).isEmpty {
            return senderName
        }
        return senderEmail.components(separatedBy: "@").first ?? senderEmail
    }
}

extension CommsMessage: FetchableRecord, PersistableRecord {
    static let databaseTableName = "commsMessages"

    enum Columns: String, ColumnExpression {
        case id, conversationId, senderUserId, senderEmail, senderName
        case kind, body, shareSlug, shareTitle
        case createdAt, sendStatus, sendError
    }
}

// MARK: - Conversation summary (what the list shows)

/// What a conversation currently asks of the signed-in user.
enum CommsAttention: Equatable {
    case needsReply     // the other side spoke last
    case waiting        // you spoke last
    case settled        // nothing outstanding (no messages, or marked done)
}

struct CommsConversationSummary: Identifiable, Hashable {
    let conversation: CommsConversation
    let participants: [CommsParticipant]
    let lastMessage: CommsMessage?
    let sharedCount: Int
    /// The signed-in user's id, lowercased. Decides which side is "you".
    let myUserId: String?

    var id: String { conversation.id }

    var me: CommsParticipant? {
        guard let myUserId else { return nil }
        return participants.first { $0.userId == myUserId }
    }

    /// Everyone in the conversation except the signed-in user.
    var others: [CommsParticipant] {
        guard let myUserId else { return participants }
        return participants.filter { $0.userId != myUserId }
    }

    var title: String {
        if let title = conversation.title, !title.isEmpty { return title }
        let names = others.map(\.name)
        return names.isEmpty ? "Conversation" : names.joined(separator: ", ")
    }

    /// Shown under the title in the conversation header.
    var subtitle: String {
        others.map(\.email).joined(separator: ", ")
    }

    var initials: String {
        let words = title
            .split(whereSeparator: { $0 == " " || $0 == "." || $0 == "_" || $0 == "-" })
            .prefix(2)
        let letters = words.compactMap { $0.first }.map { String($0).uppercased() }
        return letters.isEmpty ? "?" : letters.joined()
    }

    var lastActivityAt: Int64 {
        lastMessage?.createdAt ?? conversation.updatedAt
    }

    var lastMessageIsMine: Bool {
        guard let lastMessage, let myUserId else { return false }
        return lastMessage.senderUserId == myUserId
    }

    var attention: CommsAttention {
        guard let lastMessage else { return .settled }
        if lastMessage.createdAt <= (me?.resolvedAt ?? 0) { return .settled }
        return lastMessageIsMine ? .waiting : .needsReply
    }

    var isUnread: Bool {
        guard let lastMessage, !lastMessageIsMine else { return false }
        return lastMessage.createdAt > (me?.lastReadAt ?? 0)
    }
}

// MARK: - Helpers

enum CommsID {
    /// Postgres returns UUIDs lowercased, so ids minted on the device have to
    /// be lowercased too or the same row would exist twice locally.
    static func make() -> String {
        UUID().uuidString.lowercased()
    }
}

enum CommsEmail {
    static func normalize(_ raw: String) -> String {
        raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    static func isValid(_ raw: String) -> Bool {
        let email = normalize(raw)
        guard let at = email.firstIndex(of: "@"), at != email.startIndex else { return false }
        let domain = email[email.index(after: at)...]
        return !domain.isEmpty
            && domain.contains(".")
            && !domain.hasPrefix(".")
            && !domain.hasSuffix(".")
            && !email.contains(" ")
            && email.filter({ $0 == "@" }).count == 1
    }
}
