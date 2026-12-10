import SwiftUI

/// Root screen: recent answers, newest first. The newest answer is the first row, one tap away.
struct AnswerListView: View {
    @EnvironmentObject private var model: WatchModel
    @EnvironmentObject private var store: TaskStore
    @State private var path: [String] = []
    @State private var didAutoOpen = false

    var body: some View {
        NavigationStack(path: $path) {
            content
                .navigationTitle("Wisp")
                .navigationDestination(for: String.self) { id in
                    AnswerDetailView(taskId: id)
                }
                .toolbar {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button {
                            Task { await model.refresh(full: true) }
                        } label: {
                            Image(systemName: "arrow.clockwise")
                        }
                        .accessibilityLabel("Refresh")
                        .disabled(store.isSyncing)
                    }
                }
        }
        .onAppear(perform: autoOpen)
        // History cleared: the open answer is gone, back to the (now empty) list.
        .onChange(of: store.purges) { _, _ in
            if path.contains(where: { store.task($0) == nil }) { path = [] }
        }
    }

    @ViewBuilder private var content: some View {
        let tasks = store.newestFirst
        if tasks.isEmpty {
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    if !model.isPaired {
                        NotPairedView()
                    } else {
                        Text("No answers yet.")
                            .font(.headline)
                        Text("Send a question from Wisp on your iPhone. Answers appear here when your Mac has solved them.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    SyncStatusLine()
                    RefreshButton()
                }
            }
        } else {
            List {
                Section {
                    ForEach(tasks) { task in
                        AnswerRow(task: task)
                    }
                } header: {
                    SyncStatusLine()
                } footer: {
                    VStack(alignment: .leading, spacing: 8) {
                        if !model.isPaired { NotPairedView() }
                        RefreshButton()
                    }
                    .padding(.top, 8)
                }
            }
            .refreshable { await model.refresh(full: true) }
        }
    }

    /// Debug launch argument `-WispOpen newest|<task_id>` for screenshots.
    private func autoOpen() {
        guard !didAutoOpen, let target = DemoMode.openTask else { return }
        didAutoOpen = true
        if target == "newest", let first = store.newestFirst.first(where: { $0.answer != nil }) {
            path = [first.taskId]
        } else if store.task(target) != nil {
            path = [target]
        }
    }
}

struct AnswerRow: View {
    let task: WispTask
    @EnvironmentObject private var store: TaskStore

    var body: some View {
        let state = DisplayState.of(task)
        let unread = task.status == .completed && !store.isOpened(task.taskId)
        let row = VStack(alignment: .leading, spacing: 3) {
            HStack(alignment: .firstTextBaseline, spacing: 5) {
                if unread {
                    Circle().fill(Color.accentColor).frame(width: 7, height: 7)
                        .accessibilityLabel("New")
                }
                Text(verbatim: title)
                    .font(.headline)
                    .lineLimit(3)
            }
            Label(state.label, systemImage: state.symbol)
                .font(.footnote)
                .foregroundStyle(stateColor(state))
                .lineLimit(1)
            Text(verbatim: meta)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .padding(.vertical, 2)

        if task.answer != nil || task.status == .failed {
            NavigationLink(value: task.taskId) { row }
        } else {
            row
        }
    }

    private var title: String {
        if let t = task.answer?.title, !t.isEmpty { return t }
        if let text = task.request?.text, !text.isEmpty { return text }
        let n = task.request?.imageCount ?? 0
        return n == 1 ? "1 photo" : "\(n) photos"
    }

    /// "3 questions · 5 min. ago"
    private var meta: String {
        var parts: [String] = []
        let n = task.questionCount
        if n > 0 { parts.append(n == 1 ? "1 question" : "\(n) questions") }
        if let date = task.finishedAt ?? task.createdAt {
            parts.append(date.formatted(.relative(presentation: .numeric, unitsStyle: .abbreviated)))
        }
        return parts.joined(separator: " · ")
    }

    private func stateColor(_ s: DisplayState) -> Color {
        switch s {
        case .failed: return .red
        case .queued, .running, .preparing, .uploading: return .orange
        case .receivedByWatch, .completedOnMac: return .green
        default: return .secondary
        }
    }
}

/// The last-sync or error line: the visible recovery path when delivery is late.
struct SyncStatusLine: View {
    @EnvironmentObject private var store: TaskStore
    @EnvironmentObject private var model: WatchModel

    var body: some View {
        HStack(spacing: 4) {
            if store.isSyncing {
                ProgressView().frame(width: 14, height: 14)
                Text("Syncing…")
            } else if let err = store.flags.lastSyncError {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                Text(verbatim: err).lineLimit(2)
            } else if DemoMode.isOn {
                Text("Demo answers (no Mac)")
            } else if let last = store.flags.lastSync {
                Text("Synced \(last.formatted(date: .omitted, time: .shortened))")
            } else {
                Text("Not synced yet")
            }
        }
        .font(.footnote)
        .foregroundStyle(.secondary)
        .textCase(nil)
    }
}

struct RefreshButton: View {
    @EnvironmentObject private var model: WatchModel
    @EnvironmentObject private var store: TaskStore

    var body: some View {
        Button {
            Task { await model.refresh(full: true) }
        } label: {
            Label("Refresh", systemImage: "arrow.clockwise")
        }
        .disabled(store.isSyncing)
    }
}

struct NotPairedView: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label("Not paired yet", systemImage: "link.badge.plus")
                .font(.headline)
            Text("Open Wisp on your iPhone and enter your Mac's address and pairing key. The watch receives them automatically.")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}
