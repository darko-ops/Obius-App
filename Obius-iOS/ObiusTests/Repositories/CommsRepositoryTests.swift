import XCTest
@testable import Obius

final class CommsRepositoryTests: XCTestCase {
    var database: DatabaseManager!
    var repository: CommsRepository!

    private let me = "user-me"
    private let them = "user-them"
    private let conversationId = "conv-1"

    override func setUp() async throws {
        try await super.setUp()
        database = try DatabaseManager(inMemory: true)
        repository = await CommsRepository(database: database)
    }

    override func tearDown() async throws {
        repository = nil
        database = nil
        try await super.tearDown()
    }

    // MARK: - Fixtures

    private func conversation(updatedAt: Int64 = 1_000) -> CommsConversation {
        CommsConversation(id: conversationId, title: nil, createdAt: 1_000, updatedAt: updatedAt)
    }

    private func participants(myReadAt: Int64 = 0, myResolvedAt: Int64 = 0) -> [CommsParticipant] {
        [
            CommsParticipant(
                id: "p-me", conversationId: conversationId, userId: me,
                email: "me@example.com", displayName: "Me",
                lastReadAt: myReadAt, resolvedAt: myResolvedAt
            ),
            CommsParticipant(
                id: "p-them", conversationId: conversationId, userId: them,
                email: "george@example.com", displayName: "George",
                lastReadAt: 0, resolvedAt: 0
            ),
        ]
    }

    private func message(
        _ id: String,
        from sender: String,
        at time: Int64,
        kind: CommsMessageKind = .message,
        status: CommsSendStatus = .sent
    ) -> CommsMessage {
        CommsMessage(
            id: id, conversationId: conversationId, senderUserId: sender,
            senderEmail: sender == me ? "me@example.com" : "george@example.com",
            senderName: nil, kind: kind, body: "body \(id)",
            shareSlug: kind == .share ? "AbC1xYzZ" : nil,
            shareTitle: kind == .share ? "Proposal v2" : nil,
            createdAt: time, sendStatus: status, sendError: nil
        )
    }

    private func seed(_ messages: [CommsMessage], myReadAt: Int64 = 0, myResolvedAt: Int64 = 0) async throws {
        try await repository.applyServerState(
            conversations: [conversation()],
            participants: participants(myReadAt: myReadAt, myResolvedAt: myResolvedAt),
            messages: messages
        )
    }

    private func summary() async throws -> CommsConversationSummary {
        let summaries = try await repository.getSummaries(myUserId: me)
        return try XCTUnwrap(summaries.first)
    }

    // MARK: - Attention

    func testAttention_needsReplyWhenTheySpokeLast() async throws {
        try await seed([message("m1", from: me, at: 2_000), message("m2", from: them, at: 3_000)])
        let summary = try await summary()

        XCTAssertEqual(summary.attention, .needsReply)
        XCTAssertTrue(summary.isUnread)
        XCTAssertEqual(summary.title, "George")
        XCTAssertEqual(summary.subtitle, "george@example.com")
    }

    func testAttention_waitingWhenISpokeLast() async throws {
        try await seed([message("m1", from: them, at: 2_000), message("m2", from: me, at: 3_000)])
        let summary = try await summary()

        XCTAssertEqual(summary.attention, .waiting)
        XCTAssertFalse(summary.isUnread)
    }

    func testAttention_settledWhenResolved_andReopensOnNewMessage() async throws {
        try await seed([message("m1", from: them, at: 2_000)])
        try await repository.markResolved(conversationId: conversationId, userId: me, at: 2_500)
        var summary = try await summary()
        XCTAssertEqual(summary.attention, .settled)

        try await seed([message("m2", from: them, at: 3_000)])
        summary = try await self.summary()
        XCTAssertEqual(summary.attention, .needsReply)
    }

    func testFailedMessageNeverCountsAsLast() async throws {
        try await seed([
            message("m1", from: them, at: 2_000),
            message("m2", from: me, at: 3_000, status: .failed),
        ])
        let summary = try await summary()

        XCTAssertEqual(summary.lastMessage?.id, "m1")
        XCTAssertEqual(summary.attention, .needsReply)
    }

    // MARK: - Read state

    func testMarkRead_clearsUnread() async throws {
        try await seed([message("m1", from: them, at: 2_000)])
        try await repository.markRead(conversationId: conversationId, userId: me, at: 2_000)
        let summary = try await summary()

        XCTAssertFalse(summary.isUnread)
        XCTAssertEqual(summary.attention, .needsReply, "Reading is not the same as replying")
    }

    func testServerStateNeverMovesReadMarkBackwards() async throws {
        try await seed([message("m1", from: them, at: 2_000)])
        try await repository.markRead(conversationId: conversationId, userId: me, at: 5_000)

        // A pull that still carries the old server value.
        try await seed([], myReadAt: 0)
        let summary = try await summary()

        XCTAssertEqual(summary.me?.lastReadAt, 5_000)
    }

    // MARK: - Applying server state

    func testReapplyingConversationKeepsItsMessages() async throws {
        try await seed([message("m1", from: them, at: 2_000)])
        try await repository.applyServerState(
            conversations: [conversation(updatedAt: 9_000)],
            participants: [],
            messages: []
        )

        let messages = try await repository.getMessages(conversationId: conversationId)
        XCTAssertEqual(messages.map(\.id), ["m1"])
    }

    func testMessageForUnknownConversationIsSkipped() async throws {
        var orphan = message("m9", from: them, at: 2_000)
        orphan.conversationId = "conv-unknown"

        try await repository.applyServerState(conversations: [], participants: [], messages: [orphan])

        let messages = try await repository.getMessages(conversationId: "conv-unknown")
        XCTAssertTrue(messages.isEmpty)
    }

    // MARK: - Outbox

    func testOutbox_pendingThenSent() async throws {
        try await seed([])
        try await repository.insertOutgoing(message("m1", from: me, at: 2_000, status: .pending))
        try await repository.insertOutgoing(message("m2", from: me, at: 2_100, status: .pending))

        var pending = try await repository.pendingMessages()
        XCTAssertEqual(pending.map(\.id), ["m1", "m2"], "Oldest first")
        let cursorBeforeSend = try await repository.latestServerMessageTime()
        XCTAssertEqual(cursorBeforeSend, 0, "Pending messages carry device time and must not move the cursor")

        try await repository.markSent(message("m1", from: me, at: 7_000))
        pending = try await repository.pendingMessages()
        XCTAssertEqual(pending.map(\.id), ["m2"])
        let cursorAfterSend = try await repository.latestServerMessageTime()
        XCTAssertEqual(cursorAfterSend, 7_000)
    }

    func testOutbox_failedCanBeRequeuedOrDiscarded() async throws {
        try await seed([])
        try await repository.insertOutgoing(message("m1", from: me, at: 2_000, status: .pending))
        try await repository.markFailed(messageId: "m1", error: "Refused")

        var pending = try await repository.pendingMessages()
        XCTAssertTrue(pending.isEmpty)

        try await repository.requeue(messageId: "m1")
        pending = try await repository.pendingMessages()
        XCTAssertEqual(pending.map(\.id), ["m1"])

        try await repository.deleteUnsent(messageId: "m1")
        let messages = try await repository.getMessages(conversationId: conversationId)
        XCTAssertTrue(messages.isEmpty)
    }

    func testDeleteUnsent_leavesSentMessagesAlone() async throws {
        try await seed([message("m1", from: me, at: 2_000)])
        try await repository.deleteUnsent(messageId: "m1")

        let messages = try await repository.getMessages(conversationId: conversationId)
        XCTAssertEqual(messages.count, 1)
    }

    // MARK: - Lookup

    func testFindDirectConversation_byEmailIgnoringCase() async throws {
        try await seed([])
        let found = try await repository.findDirectConversation(withEmail: " George@Example.com ")
        XCTAssertEqual(found?.id, conversationId)

        let missing = try await repository.findDirectConversation(withEmail: "nobody@example.com")
        XCTAssertNil(missing)
    }

    func testSharedCount_andMessageSearch() async throws {
        try await seed([
            message("m1", from: them, at: 2_000, kind: .share),
            message("m2", from: me, at: 3_000),
        ])
        let summary = try await summary()
        XCTAssertEqual(summary.sharedCount, 1)

        let byTitle = try await repository.conversationIds(matchingMessageText: "proposal")
        XCTAssertEqual(byTitle, [conversationId])
        let wildcard = try await repository.conversationIds(matchingMessageText: "%")
        XCTAssertTrue(wildcard.isEmpty, "% is searched literally")
    }

    // MARK: - Email

    func testEmailValidation() {
        XCTAssertTrue(CommsEmail.isValid("george@example.com"))
        XCTAssertTrue(CommsEmail.isValid("  George@Example.com "))
        XCTAssertFalse(CommsEmail.isValid("george"))
        XCTAssertFalse(CommsEmail.isValid("george@example"))
        XCTAssertFalse(CommsEmail.isValid("@example.com"))
        XCTAssertFalse(CommsEmail.isValid("a@b@example.com"))
        XCTAssertFalse(CommsEmail.isValid("george smith@example.com"))
    }
}
