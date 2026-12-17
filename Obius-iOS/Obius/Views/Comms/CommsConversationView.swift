import SwiftUI
import Combine

// MARK: - Thread model

/// Holds the live message list for one conversation.
@MainActor
final class CommsThreadModel: ObservableObject {
    @Published private(set) var messages: [CommsMessage] = []

    private var cancellable: AnyCancellable?
    private var observedConversationId: String?

    func start(repository: CommsRepository, conversationId: String) {
        guard observedConversationId != conversationId else { return }
        observedConversationId = conversationId
        cancellable = repository.observeMessages(conversationId: conversationId)
            .receive(on: DispatchQueue.main)
            .catch { error -> Just<[CommsMessage]> in
                print("[Comms] Error observing messages: \(error)")
                return Just([])
            }
            .sink { [weak self] messages in
                self?.messages = messages
            }
    }
}

// MARK: - Conversation

/// One conversation space: the running exchange, and everything shared in it.
struct CommsConversationView: View {
    let conversationId: String

    @EnvironmentObject var appState: AppState
    @ObservedObject private var comms = CommsManager.shared
    @StateObject private var thread = CommsThreadModel()

    @State private var pane: Pane = .conversation
    @State private var draft = ""
    @State private var showingPagePicker = false
    @State private var isSharing = false
    @State private var errorMessage: String?
    @FocusState private var isComposerFocused: Bool

    private enum Pane: String, CaseIterable, Identifiable {
        case conversation = "Conversation"
        case shared = "Shared"
        var id: String { rawValue }
    }

    private var summary: CommsConversationSummary? {
        comms.summaries.first { $0.id == conversationId }
    }

    private var sharedMessages: [CommsMessage] {
        thread.messages.filter { $0.kind == .share && $0.sendStatus != .failed }
    }

    var body: some View {
        VStack(spacing: 0) {
            tabBar
                .padding(.top, 8)

            switch pane {
            case .conversation:
                conversationTab
            case .shared:
                sharedTab
            }
        }
        .safeAreaInset(edge: .bottom) {
            if pane == .conversation {
                composer
            }
        }
        .navigationTitle(summary?.title ?? "Conversation")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar {
            ToolbarItem(placement: .principal) {
                VStack(spacing: 1) {
                    Text(summary?.title ?? "Conversation")
                        .font(.headline)
                        .lineLimit(1)
                    if let subtitle = summary?.subtitle, !subtitle.isEmpty {
                        Text(subtitle)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
            }
            ToolbarItem(placement: .primaryAction) {
                Menu {
                    Button {
                        Task { await comms.markResolved(conversationId: conversationId) }
                    } label: {
                        Label("Mark as done", systemImage: "checkmark")
                    }
                    .disabled(summary?.attention == .settled)
                } label: {
                    Image(systemName: "ellipsis")
                }
                .accessibilityLabel("More")
            }
        }
        .sheet(isPresented: $showingPagePicker) {
            CommsPagePicker { note in
                share(note)
            }
            .environmentObject(appState)
        }
        .alert("Couldn't do that", isPresented: errorBinding) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(errorMessage ?? "")
        }
        .onAppear {
            thread.start(repository: appState.commsRepository, conversationId: conversationId)
        }
        .task {
            await comms.markRead(conversationId: conversationId)
        }
        .onChange(of: thread.messages.count) { _, _ in
            Task { await comms.markRead(conversationId: conversationId) }
        }
    }

    private var errorBinding: Binding<Bool> {
        Binding(
            get: { errorMessage != nil },
            set: { if !$0 { errorMessage = nil } }
        )
    }

    // MARK: - Tabs

    private var tabBar: some View {
        HStack(spacing: 0) {
            ForEach(Pane.allCases) { option in
                Button {
                    withAnimation(.easeInOut(duration: 0.15)) { pane = option }
                } label: {
                    VStack(spacing: 8) {
                        HStack(spacing: 5) {
                            Text(option.rawValue)
                                .font(.subheadline.weight(pane == option ? .semibold : .regular))
                                .foregroundStyle(pane == option ? .primary : .secondary)
                            if option == .shared, !sharedMessages.isEmpty {
                                Text("\(sharedMessages.count)")
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(.secondary)
                            }
                        }
                        Rectangle()
                            .fill(pane == option ? Color.primary : Color.clear)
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

    // MARK: - Conversation tab

    private var conversationTab: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    if thread.messages.isEmpty {
                        CommsPlaceholder(
                            icon: "bubble.left",
                            title: "No messages yet",
                            message: "Write the first one below."
                        )
                    }

                    ForEach(Array(thread.messages.enumerated()), id: \.element.id) { index, message in
                        if startsNewDay(at: index) {
                            daySeparator(CommsFormat.dayLabel(message.createdAt))
                        } else {
                            Divider()
                                .padding(.horizontal, 16)
                        }
                        CommsMessageView(
                            message: message,
                            isMine: message.senderUserId == comms.myUserId,
                            onOpenShare: openShare,
                            onRetry: { Task { await comms.retry(messageId: message.id) } },
                            onDiscard: { Task { await comms.discard(messageId: message.id) } }
                        )
                        .id(message.id)
                    }
                }
                .padding(.bottom, 12)
            }
            .scrollDismissesKeyboard(.interactively)
            .onAppear {
                scrollToEnd(proxy, animated: false)
            }
            .onChange(of: thread.messages.last?.id) { _, _ in
                scrollToEnd(proxy, animated: true)
            }
        }
    }

    private func startsNewDay(at index: Int) -> Bool {
        guard index > 0 else { return true }
        let current = CommsFormat.date(thread.messages[index].createdAt)
        let previous = CommsFormat.date(thread.messages[index - 1].createdAt)
        return !Calendar.current.isDate(current, inSameDayAs: previous)
    }

    private func daySeparator(_ label: String) -> some View {
        HStack(spacing: 12) {
            Rectangle().fill(Color.secondary.opacity(0.3)).frame(height: 1)
            Text(label)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize()
            Rectangle().fill(Color.secondary.opacity(0.3)).frame(height: 1)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
    }

    private func scrollToEnd(_ proxy: ScrollViewProxy, animated: Bool) {
        guard let lastId = thread.messages.last?.id else { return }
        if animated {
            withAnimation(.easeOut(duration: 0.2)) { proxy.scrollTo(lastId, anchor: .bottom) }
        } else {
            proxy.scrollTo(lastId, anchor: .bottom)
        }
    }

    // MARK: - Shared tab

    private var sharedTab: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 12) {
                if sharedMessages.isEmpty {
                    CommsPlaceholder(
                        icon: "link",
                        title: "Nothing shared yet",
                        message: "Pages shared in this conversation collect here."
                    )
                }

                ForEach(sharedMessages.reversed()) { message in
                    VStack(alignment: .leading, spacing: 6) {
                        CommsShareChip(title: message.shareTitle, isPending: message.sendStatus == .pending) {
                            openShare(message)
                        }
                        Text("\(message.senderUserId == comms.myUserId ? "You" : message.senderDisplayName) · \(CommsFormat.dayLabel(message.createdAt))")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .padding(16)
        }
    }

    // MARK: - Composer

    private var composer: some View {
        HStack(alignment: .bottom, spacing: 10) {
            Button {
                isComposerFocused = false
                showingPagePicker = true
            } label: {
                if isSharing {
                    ProgressView()
                        .controlSize(.small)
                        .frame(width: 24, height: 24)
                } else {
                    Image(systemName: "plus")
                        .font(.system(size: 17, weight: .medium))
                        .foregroundStyle(.secondary)
                        .frame(width: 24, height: 24)
                }
            }
            .buttonStyle(.plain)
            .disabled(isSharing)
            .accessibilityLabel("Share a page")

            Rectangle()
                .fill(Color.secondary.opacity(0.3))
                .frame(width: 1, height: 22)

            TextField(composerPlaceholder, text: $draft, axis: .vertical)
                .textFieldStyle(.plain)
                .lineLimit(1...6)
                .focused($isComposerFocused)

            Button {
                sendDraft()
            } label: {
                Image(systemName: "arrow.up")
                    .font(.system(size: 14, weight: .bold))
                    .foregroundStyle(.white)
                    .frame(width: 28, height: 28)
                    .background(canSendDraft ? Color.blue : Color.secondary.opacity(0.4), in: Circle())
            }
            .buttonStyle(.plain)
            .disabled(!canSendDraft)
            .accessibilityLabel("Send")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(Color.secondarySystemBackground, in: RoundedRectangle(cornerRadius: 22))
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .background(.bar)
    }

    private var composerPlaceholder: String {
        if let first = summary?.others.first, summary?.others.count == 1 {
            return "Reply to \(first.name)…"
        }
        return "Reply…"
    }

    private var canSendDraft: Bool {
        !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    // MARK: - Actions

    private func sendDraft() {
        let text = draft
        guard canSendDraft else { return }
        draft = ""
        Task {
            do {
                try await comms.send(text, in: conversationId)
            } catch {
                // Nothing was queued; give the text back.
                if draft.isEmpty { draft = text }
                errorMessage = error.localizedDescription
            }
        }
    }

    private func share(_ note: Note) {
        // Sharing uses share links, which are a paid feature. Show the paywall
        // rather than an error if this account doesn't have them.
        guard TierManager.shared.limits.shareLinks else {
            TierManager.shared.paywallFeature = .shareLinks
            TierManager.shared.showPaywall = true
            return
        }

        isSharing = true
        Task {
            defer { isSharing = false }
            do {
                let sections = try await appState.sectionRepository.getSections(noteId: note.id)
                try await comms.share(
                    note: note,
                    title: appState.noteRepository.resolvedTitle(for: note),
                    sections: sections,
                    in: conversationId
                )
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    private func openShare(_ message: CommsMessage) {
        guard let slug = message.shareSlug else { return }
        // ContentView presents the shared page for any pending slug.
        DeepLinkRouter.shared.pendingShareSlug = slug
    }
}

// MARK: - Message

/// A message laid out as a line in a running document, not a chat bubble.
struct CommsMessageView: View {
    let message: CommsMessage
    let isMine: Bool
    let onOpenShare: (CommsMessage) -> Void
    let onRetry: () -> Void
    let onDiscard: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(isMine ? "You" : message.senderDisplayName)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.secondary)
                Text(CommsFormat.messageTime(message.createdAt))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer(minLength: 8)
                statusIndicator
            }

            if !message.body.isEmpty {
                Text(message.body)
                    .font(.body)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }

            if message.kind == .share {
                CommsShareChip(title: message.shareTitle, isPending: message.sendStatus == .pending) {
                    onOpenShare(message)
                }
            }

            if message.sendStatus == .failed {
                failedFooter
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
        .opacity(message.sendStatus == .sent ? 1 : 0.75)
    }

    @ViewBuilder
    private var statusIndicator: some View {
        switch message.sendStatus {
        case .sent:
            if isMine {
                Image(systemName: "checkmark")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.blue)
                    .accessibilityLabel("Sent")
            }
        case .pending:
            Image(systemName: "clock")
                .font(.caption)
                .foregroundStyle(.secondary)
                .accessibilityLabel("Waiting to send")
        case .failed:
            Image(systemName: "exclamationmark.circle.fill")
                .font(.caption)
                .foregroundStyle(.red)
                .accessibilityLabel("Not sent")
        }
    }

    private var failedFooter: some View {
        HStack(spacing: 12) {
            Text(message.sendError ?? "Not sent")
                .font(.caption)
                .foregroundStyle(.red)
            Spacer(minLength: 8)
            Button("Retry", action: onRetry)
                .font(.caption.weight(.semibold))
            Button("Delete", role: .destructive, action: onDiscard)
                .font(.caption.weight(.semibold))
        }
        .buttonStyle(.plain)
    }
}

// MARK: - Share chip

/// A shared page, shown as a tappable row inside a message.
struct CommsShareChip: View {
    let title: String?
    var isPending = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: "link")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.blue)
                Text(title?.isEmpty == false ? title! : "Shared page")
                    .font(.subheadline)
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Spacer(minLength: 8)
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.blue)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 11)
            .background(Color.blue.opacity(0.18), in: RoundedRectangle(cornerRadius: 10))
            .contentShape(RoundedRectangle(cornerRadius: 10))
        }
        .buttonStyle(.plain)
        .disabled(isPending)
        .accessibilityLabel("Open shared page: \(title ?? "untitled")")
    }
}

// MARK: - Page picker

/// Choose one of your pages to share into the conversation.
struct CommsPagePicker: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject var appState: AppState

    let onPick: (Note) -> Void

    @State private var searchText = ""

    private var notes: [Note] {
        let all = appState.noteRepository.notes
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !query.isEmpty else { return all }
        return all.filter {
            appState.noteRepository.resolvedTitle(for: $0).lowercased().contains(query)
        }
    }

    var body: some View {
        NavigationStack {
            List(notes) { note in
                Button {
                    dismiss()
                    onPick(note)
                } label: {
                    HStack(spacing: 10) {
                        RoundedRectangle(cornerRadius: 1.5)
                            .fill(note.intent.color)
                            .frame(width: 3, height: 18)
                        Text(appState.noteRepository.resolvedTitle(for: note))
                            .lineLimit(1)
                        Spacer()
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            .overlay {
                if notes.isEmpty {
                    CommsPlaceholder(
                        icon: "note.text",
                        title: "No pages",
                        message: searchText.isEmpty ? "Create a page to share it here." : "Nothing matches “\(searchText)”."
                    )
                }
            }
            .searchable(text: $searchText, prompt: "Search pages")
            .navigationTitle("Share a page")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 420, minHeight: 420)
        #endif
    }
}
