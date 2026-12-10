import SwiftUI

/// One answer. The first screen is the notice, the question label and the start of its working;
/// each final answer follows its steps. Date, model and actions are at the very end.
/// Plain vertical ScrollView: Digital Crown scrolls.
struct AnswerDetailView: View {
    let taskId: String
    @EnvironmentObject private var store: TaskStore
    @EnvironmentObject private var model: WatchModel
    @State private var zoom: ZoomContent?
    @State private var expanded: Set<Int> = []
    @State private var showJump = false
    /// Anchor id to scroll to after the jump list closes.
    @State private var jumpTarget: String?
    @State private var didDebugScroll = false

    var body: some View {
        Group {
            if let task = store.task(taskId) {
                content(task)
            } else {
                Text("This answer is no longer stored on the watch.")
                    .foregroundStyle(.secondary)
            }
        }
        .onAppear {
            store.pinned.insert(taskId)
            store.markOpened(taskId)
        }
        .onDisappear { store.pinned.remove(taskId) }
        .sheet(item: $zoom) { z in
            ZoomSheet(content: z)
        }
    }

    @ViewBuilder private func content(_ task: WispTask) -> some View {
        GeometryReader { geo in
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        if let answer = task.answer {
                            AnswerItemsView(answer: answer, style: .watch, zoom: $zoom, expanded: $expanded)
                        } else if let error = task.error {
                            FailureView(error: error)
                        } else {
                            Label(DisplayState.of(task).label, systemImage: DisplayState.of(task).symbol)
                        }
                        Divider().padding(.top, 6)
                        AnswerFooter(task: task, style: .watch)
                            .id(AnswerAnchor.end)
                        RefreshButton()
                    }
                    .padding(.horizontal, 2)
                }
                .environment(\.readingWidth, max(geo.size.width - 4, 80))
                .onChange(of: jumpTarget) { _, target in
                    guard let target else { return }
                    withAnimation { proxy.scrollTo(target, anchor: .top) }
                    jumpTarget = nil
                }
                .onAppear { debugScroll(proxy, task: task) }
            }
        }
        .toolbar {
            if let answer = task.answer, answer.items.count > 1 {
                ToolbarItem(placement: .topBarTrailing) {
                    Button { showJump = true } label: { Image(systemName: "list.number") }
                        .accessibilityLabel("Jump to question")
                }
            }
        }
        .sheet(isPresented: $showJump) {
            if let answer = task.answer {
                JumpList(answer: answer) { anchor in
                    showJump = false
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { jumpTarget = anchor }
                }
            }
        }
    }

    /// Debug launch arguments `-WispScroll item.block|g<group>|end`, `-WispZoom item.block` and `-WispJump YES`.
    private func debugScroll(_ proxy: ScrollViewProxy, task: WispTask) {
        guard !didDebugScroll else { return }
        didDebugScroll = true
        if DemoMode.showsJumpList, let answer = task.answer, answer.items.count > 1 {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { showJump = true }
        }
        if let target = DemoMode.scrollTarget {
            if let i = Int(target), let answer = task.answer, i < answer.items.count {
                expanded.insert(i)
            } else if let first = target.split(separator: ".").first, let i = Int(first) {
                expanded.insert(i)
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                if target == "end" {
                    proxy.scrollTo(AnswerAnchor.end, anchor: .bottom)
                } else if target.hasPrefix("g"), let g = Int(target.dropFirst()) {
                    // Main question g's header in the middle: the boundary with the group before it.
                    proxy.scrollTo(AnswerAnchor.group(g), anchor: .center)
                } else if let i = Int(target) {
                    proxy.scrollTo(AnswerAnchor.item(i), anchor: .top)
                } else {
                    let parts = target.split(separator: ".").compactMap { Int($0) }
                    if parts.count == 2 { proxy.scrollTo(AnswerAnchor.block(parts[0], parts[1]), anchor: .top) }
                }
            }
        }
        if let z = DemoMode.zoomTarget, let answer = task.answer {
            let parts = z.split(separator: ".").compactMap { Int($0) }
            if parts.count == 2, parts[0] < answer.items.count, parts[1] < answer.items[parts[0]].blocks.count {
                switch answer.items[parts[0]].blocks[parts[1]] {
                case .math(let m): zoom = .math([m])
                case .figure(let f): zoom = .figure(f)
                case .paragraph(_, let inlines):
                    let ms = inlines.compactMap { i -> MathContent? in if case .math(let m) = i { return m }; return nil }
                    if !ms.isEmpty { zoom = .math(ms) }
                default: break
                }
            }
        }
    }
}

/// "Jump to question". A multi-part answer lists each main question as a section ("Q1") with its
/// subparts under it, each with a two-line preview of its answer, so a subpart's answer can be
/// found and reached directly. Choosing a first subpart scrolls to the main question's header.
struct JumpList: View {
    let answer: Answer
    /// The anchor id to scroll to.
    let onSelect: (String) -> Void

    var body: some View {
        List {
            if let groups = QuestionGrouping.groups(for: answer) {
                ForEach(Array(groups.enumerated()), id: \.offset) { g, group in
                    Section {
                        ForEach(Array(zip(group.items, group.subs).enumerated()), id: \.offset) { k, pair in
                            row(pair.0, title: pair.1 ?? ItemView.labelText(group.main, language: answer.language),
                                anchor: k == 0 ? AnswerAnchor.group(g) : AnswerAnchor.item(pair.0))
                        }
                    } header: {
                        HStack(spacing: 5) {
                            Capsule().fill(GroupTint(index: g).ink(.dark)).frame(width: 3, height: 14)
                            Text(verbatim: ItemView.labelText(group.main, language: answer.language))
                                .font(.headline)
                                .foregroundStyle(GroupTint(index: g).ink(.dark))
                        }
                        .textCase(nil)
                        .accessibilityElement(children: .combine)
                    }
                }
            } else {
                ForEach(Array(answer.items.enumerated()), id: \.offset) { i, item in
                    row(i, title: ItemView.labelText(item.label ?? "\(i + 1)", language: answer.language),
                        anchor: AnswerAnchor.item(i))
                }
            }
        }
        .navigationTitle("Questions")
    }

    private func row(_ i: Int, title: String, anchor: String) -> some View {
        let item = answer.items[i]
        return Button {
            onSelect(anchor)
        } label: {
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: title)
                    .font(.headline)
                Text(verbatim: item.conclusion.map(\.plainText).joined())
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
        }
        // The row title alone ("(a)") would not say which main question it belongs to.
        .accessibilityLabel(ItemView.labelText(item.label ?? "\(i + 1)", language: answer.language) + ": "
                            + item.conclusion.map(\.plainText).joined())
    }
}

struct FailureView: View {
    let error: TaskError

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label("Not solved", systemImage: "xmark.octagon.fill")
                .font(.headline)
                .foregroundStyle(.red)
            Text(verbatim: error.message)
                .fixedSize(horizontal: false, vertical: true)
            Text(verbatim: error.code == TaskError.attachmentsExpired
                 ? "The original photos expired on the Mac. Send them again from Wisp on your iPhone."
                 : "Retry from Wisp on your iPhone.")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

