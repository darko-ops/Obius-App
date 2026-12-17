import Foundation
import GRDB
import Combine

@MainActor
final class CommsRepository: ObservableObject {
    private let database: DatabaseManager

    init(database: DatabaseManager) {
        self.database = database
    }

    // MARK: - Applying server state

    /// Store a batch pulled from the server.
    ///
    /// Rows are written with `save` (update, else insert) rather than
    /// insert-or-replace: replacing a conversation row deletes it first, and
    /// the cascade would take its messages with it.
    func applyServerState(
        conversations: [CommsConversation],
        participants: [CommsParticipant],
        messages: [CommsMessage]
    ) async throws {
        try await database.write { db in
            for conversation in conversations {
                try conversation.save(db)
            }

            let knownConversations = try Set(String.fetchAll(db, sql: "SELECT id FROM commsConversations"))

            for var participant in participants where knownConversations.contains(participant.conversationId) {
                // Read / resolved marks only move forward. A mark set on this
                // device may not have reached the server yet, so never let an
                // older server value pull it back.
                if let existing = try CommsParticipant.fetchOne(db, key: participant.id) {
                    participant.lastReadAt = max(participant.lastReadAt, existing.lastReadAt)
                    participant.resolvedAt = max(participant.resolvedAt, existing.resolvedAt)
                }
                try participant.save(db)
            }

            for message in messages where knownConversations.contains(message.conversationId) {
                try message.save(db)
            }
        }
    }

    /// Record that the server accepted a message from the outbox.
    func markSent(_ serverMessage: CommsMessage) async throws {
        try await database.write { db in
            guard try CommsConversation.exists(db, key: serverMessage.conversationId) else { return }
            try serverMessage.save(db)
        }
    }

    func markFailed(messageId: String, error: String) async throws {
        try await database.write { db in
            try db.execute(
                sql: "UPDATE commsMessages SET sendStatus = ?, sendError = ? WHERE id = ?",
                arguments: [CommsSendStatus.failed.rawValue, error, messageId]
            )
        }
    }

    // MARK: - Outbox

    func insertOutgoing(_ message: CommsMessage) async throws {
        try await database.write { db in
            try message.insert(db)
        }
    }

    /// Messages waiting to be sent, oldest first.
    func pendingMessages() async throws -> [CommsMessage] {
        try await database.read { db in
            try CommsMessage
                .filter(CommsMessage.Columns.sendStatus == CommsSendStatus.pending.rawValue)
                .order(CommsMessage.Columns.createdAt.asc)
                .fetchAll(db)
        }
    }

    /// Put a failed message back in the outbox.
    func requeue(messageId: String) async throws {
        try await database.write { db in
            try db.execute(
                sql: "UPDATE commsMessages SET sendStatus = ?, sendError = NULL WHERE id = ? AND sendStatus = ?",
                arguments: [CommsSendStatus.pending.rawValue, messageId, CommsSendStatus.failed.rawValue]
            )
        }
    }

    /// Discard a message that never reached the server.
    func deleteUnsent(messageId: String) async throws {
        try await database.write { db in
            try db.execute(
                sql: "DELETE FROM commsMessages WHERE id = ? AND sendStatus != ?",
                arguments: [messageId, CommsSendStatus.sent.rawValue]
            )
        }
    }

    // MARK: - Read

    /// Newest server-stamped message time on this device; the pull cursor.
    func latestServerMessageTime() async throws -> Int64 {
        try await database.read { db in
            try Int64.fetchOne(
                db,
                sql: "SELECT MAX(createdAt) FROM commsMessages WHERE sendStatus = ?",
                arguments: [CommsSendStatus.sent.rawValue]
            ) ?? 0
        }
    }

    func getMessages(conversationId: String) async throws -> [CommsMessage] {
        try await database.read { db in
            try CommsMessage
                .filter(CommsMessage.Columns.conversationId == conversationId)
                .order(CommsMessage.Columns.createdAt.asc)
                .fetchAll(db)
        }
    }

    /// The one-to-one conversation with `email`, if this device knows of one.
    func findDirectConversation(withEmail email: String) async throws -> CommsConversation? {
        let email = CommsEmail.normalize(email)
        return try await database.read { db in
            try CommsConversation.fetchOne(
                db,
                sql: """
                    SELECT c.* FROM commsConversations c
                    WHERE EXISTS (
                        SELECT 1 FROM commsParticipants p
                        WHERE p.conversationId = c.id AND p.email = ?
                    )
                    AND (SELECT COUNT(*) FROM commsParticipants p WHERE p.conversationId = c.id) = 2
                    ORDER BY c.updatedAt DESC
                    LIMIT 1
                    """,
                arguments: [email]
            )
        }
    }

    /// Ids of conversations containing a message whose text matches `query`.
    func conversationIds(matchingMessageText query: String) async throws -> Set<String> {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        // Escape LIKE wildcards so "100%" searches for the literal text.
        let escaped = trimmed
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "%", with: "\\%")
            .replacingOccurrences(of: "_", with: "\\_")
        return try await database.read { db in
            try Set(String.fetchAll(
                db,
                sql: """
                    SELECT DISTINCT conversationId FROM commsMessages
                    WHERE (body LIKE ? ESCAPE '\\' OR shareTitle LIKE ? ESCAPE '\\')
                    """,
                arguments: ["%\(escaped)%", "%\(escaped)%"]
            ))
        }
    }

    func getSummaries(myUserId: String?) async throws -> [CommsConversationSummary] {
        try await database.read { db in
            try Self.fetchSummaries(db, myUserId: myUserId)
        }
    }

    // MARK: - Per-user state

    func markRead(conversationId: String, userId: String, at time: Int64) async throws {
        try await database.write { db in
            try db.execute(
                sql: """
                    UPDATE commsParticipants SET lastReadAt = MAX(lastReadAt, ?)
                    WHERE conversationId = ? AND userId = ?
                    """,
                arguments: [time, conversationId, userId]
            )
        }
    }

    func markResolved(conversationId: String, userId: String, at time: Int64) async throws {
        try await database.write { db in
            try db.execute(
                sql: """
                    UPDATE commsParticipants SET resolvedAt = MAX(resolvedAt, ?)
                    WHERE conversationId = ? AND userId = ?
                    """,
                arguments: [time, conversationId, userId]
            )
        }
    }

    // MARK: - Observation

    func observeSummaries(myUserId: String?) -> AnyPublisher<[CommsConversationSummary], Error> {
        ValueObservation.tracking { db in
            try Self.fetchSummaries(db, myUserId: myUserId)
        }
        .publisher(in: database.dbQueue, scheduling: .immediate)
        .eraseToAnyPublisher()
    }

    func observeMessages(conversationId: String) -> AnyPublisher<[CommsMessage], Error> {
        ValueObservation.tracking { db in
            try CommsMessage
                .filter(CommsMessage.Columns.conversationId == conversationId)
                .order(CommsMessage.Columns.createdAt.asc)
                .fetchAll(db)
        }
        .publisher(in: database.dbQueue, scheduling: .immediate)
        .eraseToAnyPublisher()
    }

    // MARK: - Summary assembly

    /// Conversations with their people and latest message, most recent first.
    /// A failed message never counts as the latest: it was not said.
    nonisolated private static func fetchSummaries(_ db: Database, myUserId: String?) throws -> [CommsConversationSummary] {
        let conversations = try CommsConversation.fetchAll(db)
        let participants = try CommsParticipant
            .order(CommsParticipant.Columns.email.asc)
            .fetchAll(db)

        let lastMessages = try CommsMessage.fetchAll(
            db,
            sql: """
                SELECT m.* FROM commsMessages m
                WHERE m.rowid = (
                    SELECT m2.rowid FROM commsMessages m2
                    WHERE m2.conversationId = m.conversationId AND m2.sendStatus != ?
                    ORDER BY m2.createdAt DESC, m2.rowid DESC
                    LIMIT 1
                )
                """,
            arguments: [CommsSendStatus.failed.rawValue]
        )

        let shareCounts = try Row.fetchAll(
            db,
            sql: """
                SELECT conversationId, COUNT(*) AS n FROM commsMessages
                WHERE kind = ? AND sendStatus != ?
                GROUP BY conversationId
                """,
            arguments: [CommsMessageKind.share.rawValue, CommsSendStatus.failed.rawValue]
        )

        let participantsByConversation = Dictionary(grouping: participants, by: \.conversationId)
        var lastByConversation: [String: CommsMessage] = [:]
        for message in lastMessages {
            lastByConversation[message.conversationId] = message
        }
        var sharesByConversation: [String: Int] = [:]
        for row in shareCounts {
            let conversationId: String = row["conversationId"]
            let count: Int = row["n"]
            sharesByConversation[conversationId] = count
        }

        return conversations
            .map { conversation in
                CommsConversationSummary(
                    conversation: conversation,
                    participants: participantsByConversation[conversation.id] ?? [],
                    lastMessage: lastByConversation[conversation.id],
                    sharedCount: sharesByConversation[conversation.id] ?? 0,
                    myUserId: myUserId
                )
            }
            .sorted { $0.lastActivityAt > $1.lastActivityAt }
    }
}
