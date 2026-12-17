import Foundation
import Combine
import Supabase

// MARK: - Errors

enum CommsError: LocalizedError {
    case notAuthenticated
    case offline
    case invalidEmail
    case cannotMessageSelf
    case recipientNotOnObius(String)
    case rejected(String)

    var errorDescription: String? {
        switch self {
        case .notAuthenticated:
            return "Sign in to use Comms."
        case .offline:
            return "You're offline. Connect to start a new conversation."
        case .invalidEmail:
            return "Enter a valid email address."
        case .cannotMessageSelf:
            return "That's your own address."
        case .recipientNotOnObius(let email):
            return "\(email) isn't on Obius yet. Sending to any email address is coming soon."
        case .rejected(let message):
            return message
        }
    }
}

// MARK: - Wire types

private struct CommsSendRequest: Encodable {
    let messageId: String
    let conversationId: String?
    let recipientEmail: String?
    let kind: String
    let body: String
    let shareSlug: String?
    let shareTitle: String?
}

private struct CommsSendResponse: Decodable {
    struct Message: Decodable {
        let id: String
        let conversationId: String
        let senderUserId: String?
        let senderEmail: String
        let senderName: String?
        let kind: String
        let body: String
        let shareSlug: String?
        let shareTitle: String?
        let createdAtMs: Int64
    }

    let conversationId: String
    let message: Message
}

private struct CommsErrorEnvelope: Decodable {
    struct Detail: Decodable {
        let code: String
        let message: String
    }
    let error: Detail
}

private struct ConversationRow: Decodable {
    let id: String
    let title: String?
    let createdAtMs: Int64
    let updatedAtMs: Int64

    enum CodingKeys: String, CodingKey {
        case id, title
        case createdAtMs = "created_at_ms"
        case updatedAtMs = "updated_at_ms"
    }
}

private struct ParticipantRow: Decodable {
    let id: String
    let conversationId: String
    let userId: String?
    let email: String
    let displayName: String?
    let lastReadAtMs: Int64
    let resolvedAtMs: Int64

    enum CodingKeys: String, CodingKey {
        case id, email
        case conversationId = "conversation_id"
        case userId = "user_id"
        case displayName = "display_name"
        case lastReadAtMs = "last_read_at_ms"
        case resolvedAtMs = "resolved_at_ms"
    }
}

private struct MessageRow: Decodable {
    let id: String
    let conversationId: String
    let senderUserId: String?
    let senderEmail: String
    let senderName: String?
    let kind: String
    let body: String
    let shareSlug: String?
    let shareTitle: String?
    let createdAtMs: Int64

    enum CodingKeys: String, CodingKey {
        case id, kind, body
        case conversationId = "conversation_id"
        case senderUserId = "sender_user_id"
        case senderEmail = "sender_email"
        case senderName = "sender_name"
        case shareSlug = "share_slug"
        case shareTitle = "share_title"
        case createdAtMs = "created_at_ms"
    }
}

private struct MarkParams: Encodable {
    let conv: String
    let at_ms: Int64
}

// MARK: - CommsManager

/// Owns Comms for the signed-in user: keeps the local copy current, drains the
/// outbox, and exposes the conversation list to the views.
///
/// The server is the authority. Reads come straight from the comms_* tables
/// (row-level security limits them to conversations the user is in); every
/// send goes through the `comms-send` edge function.
@MainActor
final class CommsManager: ObservableObject {
    static let shared = CommsManager()

    @Published private(set) var summaries: [CommsConversationSummary] = []
    @Published private(set) var isRefreshing = false
    @Published private(set) var hasLoadedOnce = false

    private var repository: CommsRepository?
    private let supabase = SupabaseManager.shared

    private var summariesCancellable: AnyCancellable?
    private var observedUserId: String?

    private var realtimeChannel: RealtimeChannelV2?
    private var realtimeTask: Task<Void, Never>?
    private var realtimeRefreshTask: Task<Void, Never>?

    private var isFlushing = false
    private var isPulling = false
    private var pullRequestedWhileBusy = false

    /// Messages are re-read from a little before the newest one we hold, so a
    /// row that committed slightly out of order is not skipped.
    private static let pullOverlapMs: Int64 = 10_000
    private static let pullPageSize = 500

    private init() {}

    // MARK: - Lifecycle

    /// Initialize with a repository — call during app startup.
    /// Safe to re-call on account switch.
    func initialize(repository: CommsRepository) {
        self.repository = repository
        observeSummaries()
    }

    /// Drop per-user state. Called on sign-out / account switch before re-initialize.
    func reset() {
        summariesCancellable = nil
        observedUserId = nil
        repository = nil
        summaries = []
        hasLoadedOnce = false
        realtimeRefreshTask?.cancel()
        realtimeRefreshTask = nil
        Task { await unsubscribeRealtime() }
    }

    // MARK: - Identity

    var myUserId: String? {
        supabase.currentUser?.id.uuidString.lowercased()
    }

    var myEmail: String? {
        supabase.currentUser?.email.map(CommsEmail.normalize)
    }

    var isAvailable: Bool {
        supabase.isConfigured && supabase.isAuthenticated && myUserId != nil
    }

    /// Conversations where the other side spoke last and you haven't seen it.
    var unreadCount: Int {
        summaries.filter(\.isUnread).count
    }

    private func observeSummaries() {
        guard let repository else { return }
        let userId = myUserId
        observedUserId = userId
        summariesCancellable = repository.observeSummaries(myUserId: userId)
            .receive(on: DispatchQueue.main)
            .catch { error -> Just<[CommsConversationSummary]> in
                print("[Comms] Error observing conversations: \(error)")
                return Just([])
            }
            .sink { [weak self] summaries in
                self?.summaries = summaries
            }
    }

    // MARK: - Refresh

    /// Send anything waiting, then pull what's new. Cheap to call often.
    func refresh() async {
        guard isAvailable, repository != nil else { return }

        // The summaries are computed relative to "me". If the observation was
        // set up before the session was known, rebuild it now.
        if observedUserId != myUserId {
            observeSummaries()
        }

        isRefreshing = true
        defer { isRefreshing = false }

        await flushOutbox()
        await pull()
        hasLoadedOnce = true
    }

    private func pull() async {
        guard let repository, isAvailable else { return }
        guard !isPulling else {
            pullRequestedWhileBusy = true
            return
        }
        isPulling = true
        defer { isPulling = false }

        repeat {
            pullRequestedWhileBusy = false
            do {
                // Messages first: any conversation a fetched message belongs to
                // already existed, so the conversation fetch that follows is
                // guaranteed to include it.
                let newestHeld = try await repository.latestServerMessageTime()
                let cursor = max(0, newestHeld - Self.pullOverlapMs)
                let messageRows = try await fetchMessages(after: cursor)

                let conversationRows: [ConversationRow] = try await supabase.client
                    .from("comms_conversations")
                    .select("id, title, created_at_ms, updated_at_ms")
                    .execute()
                    .value

                let participantRows: [ParticipantRow] = try await supabase.client
                    .from("comms_participants")
                    .select("id, conversation_id, user_id, email, display_name, last_read_at_ms, resolved_at_ms")
                    .execute()
                    .value

                try await repository.applyServerState(
                    conversations: conversationRows.map { row in
                        CommsConversation(
                            id: row.id.lowercased(),
                            title: row.title,
                            createdAt: row.createdAtMs,
                            updatedAt: row.updatedAtMs
                        )
                    },
                    participants: participantRows.map { row in
                        CommsParticipant(
                            id: row.id.lowercased(),
                            conversationId: row.conversationId.lowercased(),
                            userId: row.userId?.lowercased(),
                            email: CommsEmail.normalize(row.email),
                            displayName: row.displayName,
                            lastReadAt: row.lastReadAtMs,
                            resolvedAt: row.resolvedAtMs
                        )
                    },
                    messages: messageRows.map { row in
                        CommsMessage(
                            id: row.id.lowercased(),
                            conversationId: row.conversationId.lowercased(),
                            senderUserId: row.senderUserId?.lowercased(),
                            senderEmail: row.senderEmail,
                            senderName: row.senderName,
                            kind: CommsMessageKind(rawValue: row.kind) ?? .message,
                            body: row.body,
                            shareSlug: row.shareSlug,
                            shareTitle: row.shareTitle,
                            createdAt: row.createdAtMs,
                            sendStatus: .sent,
                            sendError: nil
                        )
                    }
                )
            } catch {
                print("[Comms] Pull failed: \(error)")
                return
            }
        } while pullRequestedWhileBusy
    }

    private func fetchMessages(after cursor: Int64) async throws -> [MessageRow] {
        var all: [MessageRow] = []
        var cursor = cursor
        while true {
            let page: [MessageRow] = try await supabase.client
                .from("comms_messages")
                .select("id, conversation_id, sender_user_id, sender_email, sender_name, kind, body, share_slug, share_title, created_at_ms")
                .gt("created_at_ms", value: String(cursor))
                .order("created_at_ms", ascending: true)
                .limit(Self.pullPageSize)
                .execute()
                .value
            all.append(contentsOf: page)

            guard page.count == Self.pullPageSize, let last = page.last else { break }
            // Step back one millisecond so messages sharing the last timestamp
            // are not cut off at the page boundary; duplicates are harmless.
            let next = last.createdAtMs - 1
            guard next > cursor else { break }
            cursor = next
        }
        return all
    }

    // MARK: - Sending

    /// Queue a text message in an existing conversation and try to send it.
    func send(_ text: String, in conversationId: String) async throws {
        let body = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !body.isEmpty else { return }
        try await enqueue(kind: .message, body: body, shareSlug: nil, shareTitle: nil, in: conversationId)
    }

    /// Share a page into a conversation. Creates (or reuses) a live share link.
    func share(note: Note, title: String, sections: [Section], in conversationId: String) async throws {
        guard isAvailable else { throw CommsError.notAuthenticated }
        guard NetworkMonitor.shared.isConnected else { throw ShareError.noNetwork }

        let existing = try await ShareManager.shared.getShareLinks(noteId: note.id)
            .first { $0.shareType == .live && $0.isActive && !$0.isDeleted }
        let link: ShareLink
        if let existing {
            link = existing
        } else {
            link = try await ShareManager.shared.createLiveShare(noteId: note.id, note: note, sections: sections)
        }

        try await enqueue(kind: .share, body: "", shareSlug: link.slug, shareTitle: title, in: conversationId)
    }

    private func enqueue(
        kind: CommsMessageKind,
        body: String,
        shareSlug: String?,
        shareTitle: String?,
        in conversationId: String
    ) async throws {
        guard let repository, let userId = myUserId, let email = myEmail else {
            throw CommsError.notAuthenticated
        }

        let message = CommsMessage(
            id: CommsID.make(),
            conversationId: conversationId,
            senderUserId: userId,
            senderEmail: email,
            senderName: supabase.currentUser?.displayName,
            kind: kind,
            body: body,
            shareSlug: shareSlug,
            shareTitle: shareTitle,
            createdAt: Self.nowMs(),
            sendStatus: .pending,
            sendError: nil
        )
        try await repository.insertOutgoing(message)
        await flushOutbox()
    }

    /// Start a conversation with someone by email, or continue the existing
    /// one. Returns the conversation id.
    ///
    /// A brand-new conversation needs the server (it decides whether the
    /// address can be reached and which conversation the pair shares), so this
    /// is the one send that does not work offline.
    func startConversation(withEmail rawEmail: String, firstMessage: String) async throws -> String {
        guard let repository, isAvailable else { throw CommsError.notAuthenticated }

        let email = CommsEmail.normalize(rawEmail)
        let body = firstMessage.trimmingCharacters(in: .whitespacesAndNewlines)
        guard CommsEmail.isValid(email) else { throw CommsError.invalidEmail }
        guard email != myEmail else { throw CommsError.cannotMessageSelf }
        guard !body.isEmpty else { throw CommsError.rejected("Write a message to send.") }

        if let existing = try await repository.findDirectConversation(withEmail: email) {
            try await send(body, in: existing.id)
            return existing.id
        }

        guard NetworkMonitor.shared.isConnected else { throw CommsError.offline }

        let request = CommsSendRequest(
            messageId: CommsID.make(),
            conversationId: nil,
            recipientEmail: email,
            kind: CommsMessageKind.message.rawValue,
            body: body,
            shareSlug: nil,
            shareTitle: nil
        )

        let response: CommsSendResponse
        do {
            response = try await supabase.invokeFunction("comms-send", body: request)
        } catch {
            throw Self.userFacingError(for: error, recipientEmail: email)
        }

        // Bring down the new conversation and its people along with the message.
        await pull()
        return response.conversationId.lowercased()
    }

    /// Put a failed message back in the outbox and try again.
    func retry(messageId: String) async {
        guard let repository else { return }
        try? await repository.requeue(messageId: messageId)
        await flushOutbox()
    }

    /// Throw away a message that never reached the server.
    func discard(messageId: String) async {
        try? await repository?.deleteUnsent(messageId: messageId)
    }

    /// Hand the outbox to the server, oldest first.
    ///
    /// A message the server refuses is marked failed and skipped. Anything
    /// that looks temporary (no network, timeout, server error) stops the run
    /// with the message still pending, so order is kept for the next attempt.
    private func flushOutbox() async {
        guard let repository, isAvailable, !isFlushing else { return }
        isFlushing = true
        defer { isFlushing = false }

        guard let pending = try? await repository.pendingMessages(), !pending.isEmpty else { return }

        for message in pending {
            let request = CommsSendRequest(
                messageId: message.id,
                conversationId: message.conversationId,
                recipientEmail: nil,
                kind: message.kind.rawValue,
                body: message.body,
                shareSlug: message.shareSlug,
                shareTitle: message.shareTitle
            )

            do {
                let response: CommsSendResponse = try await supabase.invokeFunction("comms-send", body: request)
                try await repository.markSent(Self.message(from: response.message))
            } catch {
                switch EdgeFunctionError.classify(error) {
                case .httpError(let code, _) where code != 0:
                    let reason = Self.userFacingError(for: error, recipientEmail: nil).localizedDescription
                    try? await repository.markFailed(messageId: message.id, error: reason)
                case .forbidden:
                    try? await repository.markFailed(messageId: message.id, error: "You can't send to this conversation.")
                default:
                    // Temporary. Leave it pending and keep the order.
                    print("[Comms] Send deferred: \(error)")
                    return
                }
            }
        }
    }

    // MARK: - Read / resolved

    /// Mark everything in a conversation as seen.
    func markRead(conversationId: String) async {
        guard let repository, let userId = myUserId else { return }
        guard let summary = summaries.first(where: { $0.id == conversationId }), summary.isUnread else { return }
        let time = Self.nowMs()
        try? await repository.markRead(conversationId: conversationId, userId: userId, at: time)
        await pushMark("comms_mark_read", conversationId: conversationId, at: time)
    }

    /// Mark a conversation as needing nothing more from you. It leaves
    /// "Needs reply" / "Waiting" until a new message arrives.
    func markResolved(conversationId: String) async {
        guard let repository, let userId = myUserId else { return }
        let time = Self.nowMs()
        try? await repository.markResolved(conversationId: conversationId, userId: userId, at: time)
        try? await repository.markRead(conversationId: conversationId, userId: userId, at: time)
        await pushMark("comms_mark_resolved", conversationId: conversationId, at: time)
        await pushMark("comms_mark_read", conversationId: conversationId, at: time)
    }

    /// Best effort. The mark is already stored locally and only moves forward,
    /// so a missed call just means another device learns of it later.
    private func pushMark(_ function: String, conversationId: String, at time: Int64) async {
        guard isAvailable else { return }
        do {
            try await supabase.client
                .rpc(function, params: MarkParams(conv: conversationId, at_ms: time))
                .execute()
        } catch {
            print("[Comms] \(function) failed: \(error)")
        }
    }

    // MARK: - Realtime

    /// Listen for new messages while the app is in the foreground. The server
    /// only delivers rows from conversations this user is part of.
    func subscribeRealtime() async {
        guard realtimeChannel == nil, isAvailable else { return }

        let channel = supabase.client.realtimeV2.channel("comms_messages")
        let inserts = channel.postgresChange(
            AnyAction.self, schema: "public", table: "comms_messages"
        )

        realtimeTask = Task { [weak self] in
            for await _ in inserts {
                await self?.scheduleRealtimeRefresh()
            }
        }

        await channel.subscribe()
        realtimeChannel = channel
    }

    func unsubscribeRealtime() async {
        realtimeTask?.cancel()
        realtimeTask = nil
        if let channel = realtimeChannel {
            await supabase.client.realtimeV2.removeChannel(channel)
            realtimeChannel = nil
        }
    }

    /// Collapse a burst of realtime events into one pull.
    private func scheduleRealtimeRefresh() {
        realtimeRefreshTask?.cancel()
        realtimeRefreshTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 300_000_000)
            guard !Task.isCancelled else { return }
            await self?.pull()
        }
    }

    // MARK: - Helpers

    private static func nowMs() -> Int64 {
        Int64(Date().timeIntervalSince1970 * 1000)
    }

    private static func message(from wire: CommsSendResponse.Message) -> CommsMessage {
        CommsMessage(
            id: wire.id.lowercased(),
            conversationId: wire.conversationId.lowercased(),
            senderUserId: wire.senderUserId?.lowercased(),
            senderEmail: wire.senderEmail,
            senderName: wire.senderName,
            kind: CommsMessageKind(rawValue: wire.kind) ?? .message,
            body: wire.body,
            shareSlug: wire.shareSlug,
            shareTitle: wire.shareTitle,
            createdAt: wire.createdAtMs,
            sendStatus: .sent,
            sendError: nil
        )
    }

    /// Turn a failed `comms-send` call into something worth showing.
    private static func userFacingError(for error: Error, recipientEmail: String?) -> Error {
        if case let FunctionsError.httpError(_, data) = error,
           let envelope = try? JSONDecoder().decode(CommsErrorEnvelope.self, from: data) {
            switch envelope.error.code {
            case "RECIPIENT_NOT_FOUND":
                return CommsError.recipientNotOnObius(recipientEmail ?? "That address")
            case "INVALID_EMAIL":
                return CommsError.invalidEmail
            case "AUTH_ERROR":
                return CommsError.notAuthenticated
            default:
                return CommsError.rejected(envelope.error.message)
            }
        }
        return EdgeFunctionError.classify(error)
    }
}
