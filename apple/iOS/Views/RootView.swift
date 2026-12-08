import SwiftUI

struct RootView: View {
    @EnvironmentObject private var model: PhoneModel
    @EnvironmentObject private var store: TaskStore
    @StateObject private var nav = Navigation.shared

    var body: some View {
        NavigationStack(path: $nav.path) {
            ConversationListView()
                .navigationTitle("Wisp")
                .toolbar {
                    ToolbarItem(placement: .topBarTrailing) {
                        NavigationLink(value: Navigation.Route.settings) {
                            Image(systemName: "gearshape")
                        }
                        .accessibilityLabel("Settings")
                    }
                }
                // The primary action floats over the list as tinted glass; the list scrolls under it.
                .safeAreaBar(edge: .bottom) {
                    Button {
                        nav.composing = true
                    } label: {
                        Label("New Question", systemImage: "camera.viewfinder")
                            .font(.headline)
                            .onAccentForeground()
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.glassProminent)
                    .controlSize(.large)
                    .padding(.horizontal)
                    .padding(.vertical, 8)
                    .accessibilityIdentifier("newQuestion")
                }
                .navigationDestination(for: Navigation.Route.self) { route in
                    switch route {
                    case .conversation(let id): ThreadView(conversationId: id)
                    case .answer(let id): PhoneAnswerView(taskId: id)
                    case .settings: SettingsView()
                    }
                }
        }
        .sheet(isPresented: $nav.composing) {
            ComposeView(conversationId: nil) { convo in
                nav.composing = false
                nav.path = [.conversation(convo)]
            }
        }
        .onAppear { DebugHooks.onRootAppear(nav: nav) }
    }
}

struct ConversationListView: View {
    @EnvironmentObject private var model: PhoneModel
    @EnvironmentObject private var store: TaskStore

    var body: some View {
        let items = model.conversations
        List {
            if !model.isPaired && !DemoMode.isOn {
                Section {
                    NavigationLink(value: Navigation.Route.settings) {
                        Label("Connect to your Mac", systemImage: "desktopcomputer")
                    }
                } footer: {
                    Text("Enter the Mac's address and pairing key to start sending questions.")
                }
            }
            if let err = model.lastError {
                Section {
                    Label(err, systemImage: "wifi.exclamationmark")
                        .font(.footnote)
                        .foregroundStyle(.orange)
                }
            }
            if items.isEmpty {
                Section {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("No questions yet").font(.headline)
                        Text("Photograph one or more pages, tap Send, lock your phone, and read the answer on your Apple Watch.")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 6)
                }
            } else {
                Section("Conversations") {
                    ForEach(items) { c in
                        NavigationLink(value: Navigation.Route.conversation(c.id)) {
                            ConversationRow(summary: c)
                        }
                    }
                }
            }
        }
        .refreshable { await model.reconcile(full: true) }
        // Explicit: with .automatic the custom "New Question" bar got no edge effect at all.
        .scrollEdgeEffectStyle(.soft, for: .bottom)
    }
}

struct ConversationRow: View {
    let summary: PhoneModel.ConversationSummary

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(verbatim: summary.title).font(.headline).lineLimit(2)
            HStack(spacing: 6) {
                if let s = summary.state {
                    StateBadge(state: s)
                }
                if summary.count > 1 {
                    Text("\(summary.count) messages").font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Text(summary.updatedAt, format: .relative(presentation: .named))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 2)
    }
}

struct StateBadge: View {
    let state: DisplayState

    var body: some View {
        HStack(spacing: 4) {
            if state.isInProgress {
                ProgressView().controlSize(.mini)
            } else {
                Image(systemName: state.symbol)
            }
            Text(state.label)
        }
        .font(.caption.weight(.medium))
        .padding(.horizontal, 7)
        .padding(.vertical, 3)
        .background(Capsule().fill(color.opacity(0.15)))
        .foregroundStyle(color)
        .accessibilityIdentifier("state-\(state.label)")
    }

    private var color: Color {
        switch state {
        case .failed, .uploadFailed: return .red
        case .uploading, .queued, .running: return .orange
        case .completedOnMac: return .green
        case .receivedByWatch: return .blue
        case .unknown: return .gray
        }
    }
}
