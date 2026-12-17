import SwiftUI

// MARK: - Route

/// Navigation value for opening a conversation.
struct CommsRoute: Hashable, Identifiable {
    let conversationId: String
    var id: String { conversationId }
}

// MARK: - Filter

enum CommsFilter: String, CaseIterable, Identifiable {
    case all
    case needsReply
    case waiting

    var id: String { rawValue }

    var title: String {
        switch self {
        case .all: return "All"
        case .needsReply: return "Needs reply"
        case .waiting: return "Waiting"
        }
    }
}

// MARK: - Comms list

/// The Comms tab: conversations with people, organized by what they need
/// from you rather than by unread count.
struct CommsView: View {
    @EnvironmentObject var appState: AppState
    @EnvironmentObject var authManager: AuthManager
    @ObservedObject private var comms = CommsManager.shared
    @ObservedObject private var network = NetworkMonitor.shared

    @State private var filter: CommsFilter = .all
    @State private var searchText = ""
    @State private var messageMatches: Set<String> = []
    @State private var showingCompose = false
    @State private var openedConversation: CommsRoute?

    var body: some View {
        Group {
            if !authManager.isAuthenticated {
                signedOutState
            } else {
                content
            }
        }
        .navigationTitle("Comms")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button {
                    showingCompose = true
                } label: {
                    Image(systemName: "square.and.pencil")
                }
                .disabled(!authManager.isAuthenticated)
                .accessibilityLabel("New message")
            }
        }
        .navigationDestination(item: $openedConversation) { route in
            CommsConversationView(conversationId: route.conversationId)
        }
        .sheet(isPresented: $showingCompose) {
            CommsComposeSheet { conversationId in
                openedConversation = CommsRoute(conversationId: conversationId)
            }
        }
        .task {
            await comms.refresh()
            await comms.subscribeRealtime()
        }
        .task(id: searchText) {
            await updateMessageMatches()
        }
        .onChange(of: network.isConnected) { _, connected in
            if connected {
                Task { await comms.refresh() }
            }
        }
    }

    // MARK: - Content

    private var content: some View {
        VStack(spacing: 0) {
            searchField
                .padding(.horizontal, 16)
                .padding(.top, 8)

            filterBar
                .padding(.top, 12)

            if comms.summaries.isEmpty {
                emptyState
            } else if visible.isEmpty {
                noResultsState
            } else {
                conversationList
            }
        }
    }

    private var searchField: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)
            TextField("Search people or messages", text: $searchText)
                .textFieldStyle(.plain)
                .autocorrectionDisabled()
            if !searchText.isEmpty {
                Button {
                    searchText = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Clear search")
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(Color.secondarySystemBackground, in: Capsule())
    }

    private var filterBar: some View {
        HStack(spacing: 0) {
            ForEach(CommsFilter.allCases) { option in
                Button {
                    withAnimation(.easeInOut(duration: 0.15)) { filter = option }
                } label: {
                    VStack(spacing: 8) {
                        HStack(spacing: 5) {
                            Text(option.title)
                                .font(.subheadline.weight(filter == option ? .semibold : .regular))
                                .foregroundStyle(filter == option ? .primary : .secondary)
                            let count = self.count(for: option)
                            if option != .all, count > 0 {
                                Text("\(count)")
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(.secondary)
                            }
                        }
                        Rectangle()
                            .fill(filter == option ? Color.primary : Color.clear)
                            .frame(height: 2)
                    }
                    .frame(maxWidth: .infinity)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 16)
    }

    private var conversationList: some View {
        List {
            switch filter {
            case .all:
                let needsReply = visible.filter { $0.attention == .needsReply }
                let rest = visible.filter { $0.attention != .needsReply }
                if !needsReply.isEmpty {
                    section("Needs reply", needsReply)
                }
                if !rest.isEmpty {
                    section("Recent", rest)
                }
            case .needsReply, .waiting:
                rows(visible)
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .refreshable {
            await comms.refresh()
        }
    }

    private func section(_ title: String, _ summaries: [CommsConversationSummary]) -> some View {
        SwiftUI.Section {
            rows(summaries)
        } header: {
            Text(title.uppercased())
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
        }
    }

    private func rows(_ summaries: [CommsConversationSummary]) -> some View {
        ForEach(summaries) { summary in
            Button {
                openedConversation = CommsRoute(conversationId: summary.id)
            } label: {
                CommsConversationRow(summary: summary)
            }
            .buttonStyle(.plain)
            .listRowBackground(Color.clear)
            .listRowInsets(EdgeInsets(top: 10, leading: 16, bottom: 10, trailing: 16))
            .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                if summary.attention != .settled {
                    Button {
                        Task { await comms.markResolved(conversationId: summary.id) }
                    } label: {
                        Label("Done", systemImage: "checkmark")
                    }
                    .tint(.green)
                }
            }
            .contextMenu {
                if summary.attention != .settled {
                    Button {
                        Task { await comms.markResolved(conversationId: summary.id) }
                    } label: {
                        Label("Mark as done", systemImage: "checkmark")
                    }
                }
                if summary.isUnread {
                    Button {
                        Task { await comms.markRead(conversationId: summary.id) }
                    } label: {
                        Label("Mark as read", systemImage: "envelope.open")
                    }
                }
            }
        }
    }

    // MARK: - States

    private var signedOutState: some View {
        CommsPlaceholder(
            icon: "bubble.left",
            title: "Sign in to use Comms",
            message: "Comms connects you with other people, so it needs an account."
        )
    }

    private var emptyState: some View {
        VStack(spacing: 16) {
            CommsPlaceholder(
                icon: "bubble.left",
                title: comms.hasLoadedOnce || !network.isConnected ? "No conversations yet" : "Loading…",
                message: "Start one with anyone on Obius by their email address."
            )
            Button {
                showingCompose = true
            } label: {
                Text("New message")
                    .foregroundStyle(.black)
                    .padding(.horizontal, 8)
            }
            .buttonStyle(.borderedProminent)
            .tint(.white)
            Spacer()
        }
    }

    private var noResultsState: some View {
        CommsPlaceholder(
            icon: searchText.isEmpty ? "checkmark.circle" : "magnifyingglass",
            title: searchText.isEmpty ? emptyFilterTitle : "No matches",
            message: searchText.isEmpty ? emptyFilterMessage : "Nothing matches “\(searchText)”."
        )
    }

    private var emptyFilterTitle: String {
        switch filter {
        case .needsReply: return "Nothing needs a reply"
        case .waiting: return "Not waiting on anyone"
        case .all: return "No conversations"
        }
    }

    private var emptyFilterMessage: String {
        switch filter {
        case .needsReply: return "Conversations where someone else spoke last appear here."
        case .waiting: return "Conversations where you spoke last appear here."
        case .all: return ""
        }
    }

    // MARK: - Filtering

    private func matchesFilter(_ summary: CommsConversationSummary, _ option: CommsFilter) -> Bool {
        switch option {
        case .all: return true
        case .needsReply: return summary.attention == .needsReply
        case .waiting: return summary.attention == .waiting
        }
    }

    private func count(for option: CommsFilter) -> Int {
        comms.summaries.filter { matchesFilter($0, option) }.count
    }

    private var visible: [CommsConversationSummary] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return comms.summaries.filter { summary in
            guard matchesFilter(summary, filter) else { return false }
            guard !query.isEmpty else { return true }
            return summary.title.lowercased().contains(query)
                || summary.subtitle.lowercased().contains(query)
                || messageMatches.contains(summary.id)
        }
    }

    private func updateMessageMatches() async {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else {
            messageMatches = []
            return
        }
        // Let typing settle before searching message text.
        try? await Task.sleep(nanoseconds: 200_000_000)
        guard !Task.isCancelled else { return }
        let matches = (try? await appState.commsRepository.conversationIds(matchingMessageText: query)) ?? []
        guard !Task.isCancelled else { return }
        messageMatches = matches
    }
}

// MARK: - Row

struct CommsConversationRow: View {
    let summary: CommsConversationSummary

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            RoundedRectangle(cornerRadius: 1.5)
                .fill(summary.isUnread ? Color.blue : Color.clear)
                .frame(width: 3, height: 36)

            CommsAvatar(initials: summary.initials, size: 36)

            VStack(alignment: .leading, spacing: 3) {
                HStack(alignment: .firstTextBaseline) {
                    Text(summary.title)
                        .font(.body.weight(.semibold))
                        .lineLimit(1)
                    Spacer(minLength: 8)
                    Text(CommsFormat.listTime(summary.lastActivityAt))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                if let last = summary.lastMessage {
                    HStack(spacing: 5) {
                        if last.sendStatus == .pending {
                            Image(systemName: "clock")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        } else if last.kind == .share {
                            Image(systemName: "link")
                                .font(.caption2)
                                .foregroundStyle(.blue)
                        }
                        Text((summary.lastMessageIsMine ? "You: " : "") + last.preview)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    }
                } else {
                    Text("No messages yet")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityLabel(accessibilitySummary)
    }

    private var accessibilitySummary: String {
        var parts = [summary.title]
        if summary.isUnread { parts.append("unread") }
        if let last = summary.lastMessage { parts.append(last.preview) }
        return parts.joined(separator: ", ")
    }
}

// MARK: - Shared pieces

struct CommsAvatar: View {
    let initials: String
    var size: CGFloat = 36

    var body: some View {
        Text(initials)
            .font(.system(size: size * 0.38, weight: .semibold))
            .foregroundStyle(.primary)
            .frame(width: size, height: size)
            .background(Color.secondarySystemBackground, in: Circle())
            .accessibilityHidden(true)
    }
}

struct CommsPlaceholder: View {
    let icon: String
    let title: String
    let message: String

    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: icon)
                .font(.system(size: 32, weight: .light))
                .foregroundStyle(.secondary)
            Text(title)
                .font(.headline)
            if !message.isEmpty {
                Text(message)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
        }
        .padding(.horizontal, 32)
        .padding(.top, 64)
        .frame(maxWidth: .infinity)
    }
}

enum CommsFormat {
    private static let dayFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.setLocalizedDateFormatFromTemplate("MMMd")
        return formatter
    }()

    private static let timeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .none
        formatter.timeStyle = .short
        return formatter
    }()

    private static let fullDayFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .none
        return formatter
    }()

    static func date(_ ms: Int64) -> Date {
        Date(timeIntervalSince1970: TimeInterval(ms) / 1000)
    }

    /// Compact age for the conversation list: "now", "12m", "3h", "Yesterday", "Mar 4".
    static func listTime(_ ms: Int64, now: Date = Date()) -> String {
        let date = date(ms)
        let seconds = now.timeIntervalSince(date)
        if seconds < 60 { return "now" }
        if seconds < 3600 { return "\(Int(seconds / 60))m" }
        let calendar = Calendar.current
        if calendar.isDate(date, inSameDayAs: now) { return "\(Int(seconds / 3600))h" }
        if calendar.isDateInYesterday(date) { return "Yesterday" }
        return dayFormatter.string(from: date)
    }

    /// Time of day for a message: "1:54 PM".
    static func messageTime(_ ms: Int64) -> String {
        timeFormatter.string(from: date(ms))
    }

    /// Day separator in a conversation: "Today", "Yesterday", "Mar 4, 2026".
    static func dayLabel(_ ms: Int64) -> String {
        let date = date(ms)
        let calendar = Calendar.current
        if calendar.isDateInToday(date) { return "Today" }
        if calendar.isDateInYesterday(date) { return "Yesterday" }
        return fullDayFormatter.string(from: date)
    }
}

// MARK: - Compose

/// Start a conversation with someone by email address.
struct CommsComposeSheet: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var comms = CommsManager.shared

    /// Called with the conversation id once the first message is on its way.
    let onStarted: (String) -> Void

    @State private var email = ""
    @State private var message = ""
    @State private var isSending = false
    @State private var errorMessage: String?
    @FocusState private var focus: Field?

    private enum Field { case email, message }

    private var canSend: Bool {
        CommsEmail.isValid(email)
            && !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !isSending
    }

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 8) {
                    Text("To")
                        .foregroundStyle(.secondary)
                    TextField("name@example.com", text: $email)
                        .textFieldStyle(.plain)
                        .autocorrectionDisabled()
                        #if os(iOS)
                        .textInputAutocapitalization(.never)
                        .keyboardType(.emailAddress)
                        .textContentType(.emailAddress)
                        #endif
                        .focused($focus, equals: .email)
                        .onSubmit { focus = .message }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 14)

                Divider()

                TextField("Message", text: $message, axis: .vertical)
                    .textFieldStyle(.plain)
                    .lineLimit(4...12)
                    .focused($focus, equals: .message)
                    .padding(16)

                if let errorMessage {
                    Label(errorMessage, systemImage: "exclamationmark.circle")
                        .font(.footnote)
                        .foregroundStyle(.red)
                        .padding(.horizontal, 16)
                        .padding(.bottom, 12)
                }

                Spacer(minLength: 0)
            }
            .navigationTitle("New message")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    if isSending {
                        ProgressView()
                            .controlSize(.small)
                    } else {
                        Button("Send") { send() }
                            .disabled(!canSend)
                    }
                }
            }
            .onAppear { focus = .email }
        }
        #if os(macOS)
        .frame(minWidth: 420, minHeight: 300)
        #endif
    }

    private func send() {
        guard canSend else { return }
        isSending = true
        errorMessage = nil
        Task {
            do {
                let conversationId = try await comms.startConversation(withEmail: email, firstMessage: message)
                isSending = false
                dismiss()
                onStarted(conversationId)
            } catch {
                isSending = false
                errorMessage = error.localizedDescription
            }
        }
    }
}
