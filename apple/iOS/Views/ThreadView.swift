import SwiftUI

/// One conversation: each submission with its status and answer, and a follow-up bar that
/// sends text (and optionally new photos) with the same conversation_id.
struct ThreadView: View {
    let conversationId: String
    @EnvironmentObject private var model: PhoneModel
    @EnvironmentObject private var store: TaskStore
    @State private var followUp = ""
    @State private var followUpClientId: String?
    @State private var showCompose = false
    @State private var composeImages: [Data] = []
    @State private var error: String?
    @State private var zoom: ZoomContent?
    @FocusState private var focused: Bool

    var body: some View {
        let entries = model.thread(conversationId)
        GeometryReader { geo in
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 22) {
                        ForEach(entries) { entry in
                            EntryView(entry: entry, zoom: $zoom, reupload: { images in
                                composeImages = images
                                showCompose = true
                            })
                            .id(entry.id)
                        }
                        if let error {
                            Text(error).font(.footnote).foregroundStyle(.red)
                        }
                    }
                    .padding()
                }
                // Explicit: with .automatic the custom bar below got no edge effect at all.
                .scrollEdgeEffectStyle(.soft, for: .bottom)
                .environment(\.readingWidth, geo.size.width - 64)
                .onAppear { if let last = entries.last { proxy.scrollTo(last.id, anchor: .top) } }
                .onChange(of: entries.count) { _, _ in
                    if let last = model.thread(conversationId).last { withAnimation { proxy.scrollTo(last.id, anchor: .top) } }
                }
            }
        }
        .navigationTitle("Conversation")
        .navigationBarTitleDisplayMode(.inline)
        .refreshable { await model.reconcile() }
        // A bar, not an inset: the thread scrolls underneath it and the system draws the
        // scroll-edge effect behind the glass controls.
        .safeAreaBar(edge: .bottom) { followUpBar }
        .sheet(item: $zoom) { z in ZoomSheet(content: z) }
        .sheet(isPresented: $showCompose) {
            ComposeView(conversationId: conversationId, initialImages: composeImages) { _ in
                showCompose = false
                composeImages = []
            }
        }
    }

    /// Floating glass controls over the thread: camera, the follow-up field and send, in one
    /// container so the three pieces of glass are rendered together.
    private var followUpBar: some View {
        GlassEffectContainer {
            HStack(alignment: .bottom, spacing: 10) {
                Button {
                    composeImages = []
                    showCompose = true
                } label: {
                    BarGlyph(systemName: "camera.fill")
                }
                .buttonStyle(.glass)
                .buttonBorderShape(.circle)
                .barControlTextSize()
                .accessibilityLabel("Add photos")
                TextField("Ask a follow-up…", text: $followUp, axis: .vertical)
                    .lineLimit(1...4)
                    .focused($focused)
                    .accessibilityIdentifier("followUpField")
                    .glassField()
                Button {
                    sendFollowUp()
                } label: {
                    BarGlyph(systemName: "arrow.up", weight: .semibold).onAccentForeground()
                }
                .buttonStyle(.glassProminent)
                .buttonBorderShape(.circle)
                .barControlTextSize()
                .disabled(followUp.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                .accessibilityLabel("Send follow-up")
                .accessibilityIdentifier("sendFollowUp")
            }
        }
        .padding(.horizontal)
        .padding(.vertical, 8)
    }

    private func sendFollowUp() {
        // One id per composed follow-up: a double tap reuses it and the phone ignores the repeat.
        let id = followUpClientId ?? UUID().uuidString.lowercased()
        followUpClientId = id
        do {
            try model.submit(clientTaskId: id, conversationId: conversationId, text: followUp, images: [])
            followUp = ""
            followUpClientId = nil
            focused = false
            error = nil
        } catch {
            followUpClientId = nil
            self.error = APIError.from(error).errorDescription
        }
    }
}

private struct EntryView: View {
    let entry: PhoneModel.ThreadEntry
    @Binding var zoom: ZoomContent?
    let reupload: ([Data]) -> Void
    @EnvironmentObject private var model: PhoneModel

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            switch entry {
            case .pending(let r):
                RequestBubble(text: r.text, clientTaskId: r.clientTaskId, imageCount: r.imageCount)
                if let s = r.displayState { StateBadge(state: s) }
                if case .notSent(let message, _) = r.phase {
                    Text(message).font(.footnote).foregroundStyle(.secondary)
                    HStack {
                        // Retry re-sends the prepared body; without one (preparation never
                        // finished) only Discard can work.
                        if model.canRetryUpload(r.clientTaskId) {
                            Button { model.retryUpload(r.clientTaskId) } label: { Text("Retry").onAccentForeground() }
                                .buttonStyle(.borderedProminent)
                                .accessibilityIdentifier("retryUpload")
                        }
                        Button("Discard", role: .destructive) { model.discard(r.clientTaskId) }
                            .buttonStyle(.bordered)
                            .accessibilityIdentifier("discardUpload")
                    }
                }
            case .task(let t, let r):
                RequestBubble(text: t.request?.text ?? r?.text, clientTaskId: r?.clientTaskId,
                              imageCount: t.request?.imageCount ?? r?.imageCount ?? 0)
                StateBadge(state: DisplayState.of(t))
                if let answer = t.answer {
                    VStack(alignment: .leading, spacing: 12) {
                        AnswerItemsView(answer: answer, style: .phone, zoom: $zoom, expanded: .constant([]))
                        NavigationLink(value: Navigation.Route.answer(t.taskId)) {
                            Label("Open answer", systemImage: "arrow.up.left.and.arrow.down.right")
                                .font(.subheadline)
                        }
                        .accessibilityIdentifier("openAnswer")
                    }
                    .padding(WispLayout.cardPadding)
                    .background(WispLayout.cardShape.fill(Color(uiColor: .secondarySystemBackground)))
                } else if let e = t.error {
                    FailureCard(task: t, error: e, record: r, reupload: reupload)
                }
            }
        }
    }
}

private struct FailureCard: View {
    let task: WispTask
    let error: TaskError
    let record: SubmissionRecord?
    let reupload: ([Data]) -> Void
    @EnvironmentObject private var model: PhoneModel
    @State private var message: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(error.message).font(.subheadline)
            if error.code == TaskError.attachmentsExpired {
                Text("The Mac no longer has the original photos of this conversation. Send them again to continue.")
                    .font(.footnote).foregroundStyle(.secondary)
                Button {
                    reupload(record.map { model.localImages($0.clientTaskId) } ?? [])
                } label: {
                    Label("Upload photos again", systemImage: "arrow.up.doc").onAccentForeground()
                }
                .buttonStyle(.borderedProminent)
            } else {
                Button {
                    do { try model.retryFailedTask(task) } catch { message = APIError.from(error).errorDescription }
                } label: {
                    Label("Retry", systemImage: "arrow.clockwise").onAccentForeground()
                }
                .buttonStyle(.borderedProminent)
                .accessibilityIdentifier("retryTask")
            }
            if let message { Text(message).font(.footnote).foregroundStyle(.red) }
        }
        .padding(WispLayout.cardPadding)
        .background(WispLayout.cardShape.fill(Color.red.opacity(0.08)))
    }
}

private struct RequestBubble: View {
    let text: String?
    let clientTaskId: String?
    let imageCount: Int
    @EnvironmentObject private var model: PhoneModel

    var body: some View {
        VStack(alignment: .trailing, spacing: 6) {
            let urls = clientTaskId.map { model.localImageURLs($0) } ?? []
            if !urls.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(Array(urls.enumerated()), id: \.offset) { i, url in
                            LocalThumb(url: url, number: i + 1)
                        }
                    }
                }
                .frame(height: 64)
            } else if imageCount > 0 {
                Label(imageCount == 1 ? "1 photo" : "\(imageCount) photos", systemImage: "photo")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            if let text, !text.isEmpty {
                Text(text)
                    .padding(.horizontal, 14).padding(.vertical, 9)
                    .background(RoundedRectangle(cornerRadius: 19).fill(Color.accentColor.opacity(0.2)))
            }
        }
        .frame(maxWidth: .infinity, alignment: .trailing)
    }
}

private struct LocalThumb: View {
    let url: URL
    let number: Int

    var body: some View {
        ZStack(alignment: .topLeading) {
            if let img = UIImage(contentsOfFile: url.path)?.preparingThumbnail(of: CGSize(width: 128, height: 128)) {
                Image(uiImage: img).resizable().aspectRatio(contentMode: .fill)
                    .frame(width: 64, height: 64).clipShape(RoundedRectangle(cornerRadius: 8))
            }
            Text("\(number)").font(.caption2.bold()).padding(4)
                .background(Circle().fill(Color.accentColor)).foregroundStyle(.white).padding(3)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Photo \(number)")
        .accessibilityIdentifier("localPhoto-\(number)")
    }
}

/// Full answer: the same renderer with larger figures, pinch zoom and full code view.
struct PhoneAnswerView: View {
    let taskId: String
    @EnvironmentObject private var store: TaskStore
    @State private var zoom: ZoomContent?
    @State private var expanded: Set<Int> = []

    var body: some View {
        GeometryReader { geo in
            ScrollView {
                if let t = store.task(taskId) {
                    VStack(alignment: .leading, spacing: 20) {
                        if let a = t.answer {
                            AnswerItemsView(answer: a, style: .phone, zoom: $zoom, expanded: $expanded)
                        }
                        Divider()
                        AnswerFooter(task: t, style: .phone)
                    }
                    .padding()
                }
            }
            .environment(\.readingWidth, geo.size.width - 32)
        }
        .navigationTitle(store.task(taskId)?.answer?.title ?? "Answer")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if let a = store.task(taskId)?.answer {
                ToolbarItem(placement: .topBarTrailing) {
                    ShareLink(item: AnswerText.plain(a)) { Image(systemName: "square.and.arrow.up") }
                }
            }
        }
        .sheet(item: $zoom) { z in ZoomSheet(content: z) }
        .onAppear { store.markOpened(taskId) }
    }
}

enum AnswerText {
    /// Plain-text rendering used for sharing / copying. A multi-part answer mirrors the screen: a
    /// line "1." for the main question, then each subpart starting with its label, "(a) …".
    static func plain(_ a: Answer) -> String {
        if let groups = QuestionGrouping.groups(for: a) {
            return groups.map { group in
                var parts = ["\(group.main)."]
                for (i, sub) in zip(group.items, group.subs) {
                    var lines = itemLines(a.items[i])
                    if let sub {
                        if lines.isEmpty {
                            lines = [sub]
                        } else {
                            lines[0] = "\(sub) " + lines[0].drop { $0 == " " }
                        }
                    }
                    parts.append(lines.joined(separator: "\n"))
                }
                return parts.joined(separator: "\n")
            }.joined(separator: "\n\n")
        }
        var out: [String] = []
        for item in a.items {
            // Written-solution order, as on screen: label, steps, then the final answer.
            var lines: [String] = []
            if let label = item.label, !label.isEmpty { lines.append("Q\(label)") }
            lines += itemLines(item)
            out.append(lines.joined(separator: "\n"))
        }
        return out.joined(separator: "\n\n")
    }

    /// An item's steps, then its final answer.
    private static func itemLines(_ item: AnswerItem) -> [String] {
        var lines: [String] = []
        for b in item.blocks {
            switch b {
            case .paragraph(let step, let inlines):
                lines.append((step.map { "\($0). " } ?? "") + inlines.map(\.plainText).joined())
            case .math(let m): lines.append("    " + m.plain)
            case .code(_, let code): lines.append(code)
            case .figure(let f): lines.append("[Figure: \(f.caption ?? f.alt ?? "")]")
            case .unknown: break
            }
        }
        let conclusion = item.conclusion.map(\.plainText).joined()
        if !conclusion.isEmpty { lines.append(conclusion) }
        return lines
    }
}

/// Shared metrics of the floating glass controls and of the content cards that scroll under them.
enum WispLayout {
    /// Height of a one-line glass control (round buttons, the text field) in the bottom bars.
    static let controlHeight: CGFloat = 44
    /// Content cards. Inner 8 pt cards (final answer, notice) at this inset are concentric with them.
    static let cardPadding: CGFloat = 12
    static let cardShape = RoundedRectangle(cornerRadius: 20)
}

/// Glyph of a round glass button in a bottom bar, in a square box that grows with Dynamic Type.
private struct BarGlyph: View {
    let systemName: String
    var weight: Font.Weight = .regular
    @ScaledMetric(relativeTo: .title3) private var box: CGFloat = WispLayout.controlHeight - 16

    var body: some View {
        Image(systemName: systemName)
            .font(.title3.weight(weight))
            .frame(width: box, height: box)
    }
}

/// Labels on accent-filled buttons (tinted glass, bordered prominent). The accent is a light cyan
/// and white on it is about 1.9:1, so these labels are dark, like the overflow chevron in the
/// answer renderer. Disabled, they take the system's dimmed style.
private struct OnAccentForeground: ViewModifier {
    @Environment(\.isEnabled) private var isEnabled

    func body(content: Content) -> some View {
        content.foregroundStyle(isEnabled ? AnyShapeStyle(Color.black) : AnyShapeStyle(.tertiary))
    }
}

extension View {
    func onAccentForeground() -> some View { modifier(OnAccentForeground()) }

    /// Round bar buttons stop growing at the largest standard text size (beyond it they would
    /// squeeze the text field); a long press shows them in the Large Content Viewer instead.
    func barControlTextSize() -> some View {
        dynamicTypeSize(...DynamicTypeSize.xxxLarge).accessibilityShowsLargeContentViewer()
    }

    /// A text field drawn as a floating glass control. One line is a capsule; more lines keep the
    /// same corner radius.
    func glassField() -> some View {
        self
            .padding(.horizontal, 16)
            .padding(.vertical, 11)
            .frame(minHeight: WispLayout.controlHeight)
            .glassEffect(.regular.interactive(), in: .rect(cornerRadius: WispLayout.controlHeight / 2))
    }
}
