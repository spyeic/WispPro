import SwiftUI
import PhotosUI
import Photos
import UIKit

struct ComposeImage: Identifiable, Equatable {
    let id = UUID()
    let jpeg: Data
    let thumbnail: UIImage
    let full: UIImage

    static func == (a: ComposeImage, b: ComposeImage) -> Bool { a.id == b.id }

    init?(jpeg: Data) {
        guard let img = UIImage(data: jpeg) else { return nil }
        self.jpeg = jpeg
        self.full = img
        self.thumbnail = img.preparingThumbnail(of: CGSize(width: 160, height: 160 * img.size.height / max(img.size.width, 1))) ?? img
    }
}

@MainActor
final class ComposeState: ObservableObject {
    @Published var images: [ComposeImage] = []
    @Published var note = ""
    @Published var preparing = 0
    @Published var isSending = false
    @Published var error: String?
    /// Created on the first tap of Send and reused for any further tap of this compose.
    private(set) var clientTaskId: String?
    let conversationId: String

    init(conversationId: String?) {
        self.conversationId = conversationId ?? UUID().uuidString.lowercased()
    }

    var canSend: Bool {
        !isSending && preparing == 0 && (!images.isEmpty || !note.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
    }

    func add(rawData: [Data], limits: Limits) {
        let room = max(limits.maxImages - images.count, 0)
        let batch = Array(rawData.prefix(room))
        if rawData.count > room { error = "Up to \(limits.maxImages) photos per question." }
        guard !batch.isEmpty else { return }
        preparing += batch.count
        Task.detached(priority: .userInitiated) {
            // Convert in order; append in order so numbering matches selection.
            var converted: [Data?] = []
            for d in batch { converted.append(try? ImagePrep.jpeg(from: d, limits: limits)) }
            let results = converted
            await MainActor.run {
                for c in results {
                    if let c, let img = ComposeImage(jpeg: c) { self.images.append(img) } else { self.error = "One image could not be read." }
                }
                self.preparing -= batch.count
            }
        }
    }

    func move(from: IndexSet, to: Int) { images.move(fromOffsets: from, toOffset: to) }
    func delete(at offsets: IndexSet) { images.remove(atOffsets: offsets) }

    func send(model: PhoneModel) -> Bool {
        guard canSend || (isSending && clientTaskId != nil) else { return false }
        isSending = true
        let id = clientTaskId ?? UUID().uuidString.lowercased()
        clientTaskId = id
        do {
            try model.submit(clientTaskId: id, conversationId: conversationId, text: note, images: images.map(\.jpeg))
            return true
        } catch {
            isSending = false
            clientTaskId = nil // nothing reached the Mac or the book; a new tap is a new submission
            self.error = APIError.from(error).errorDescription
            return false
        }
    }
}

/// New Question: the selection of the inline system picker, sent as one task in selection order.
@MainActor
final class NewQuestionState: ObservableObject {
    /// Ordered selection of the inline picker; the order is the upload order.
    @Published var selection: [PhotosPickerItem]
    @Published private(set) var isSending = false
    @Published var error: String?
    let conversationId = UUID().uuidString.lowercased()
    /// Created on the first tap of Send and reused by any further tap of this sheet.
    private(set) var clientTaskId: String?

    init(preselectedAssetIds: [String] = []) {
        selection = preselectedAssetIds.map { PhotosPickerItem(itemIdentifier: $0) }
    }

    var canSend: Bool { !isSending && !selection.isEmpty }

    /// Registers the selection as one new task and returns at once: the photos are loaded,
    /// converted and uploaded afterwards by `PhoneModel` while the conversation shows the
    /// "Preparing…" state, so the sheet can close immediately. Repeated taps are ignored. Only
    /// what can be checked up front (not paired) fails here; the sheet then stays open with the
    /// selection intact and the error shown.
    func send(model: PhoneModel, onSent: (String) -> Void) {
        guard canSend else { return }
        isSending = true
        error = nil
        let id = clientTaskId ?? UUID().uuidString.lowercased()
        clientTaskId = id
        // The picker items stay loadable after the sheet is gone (checked in the simulator).
        let sources: [PhoneModel.PhotoSource] = selection.map { item in
            { try await Self.loadData(item) }
        }
        do {
            try model.submitNewQuestion(clientTaskId: id, conversationId: conversationId, sources: sources)
            onSent(conversationId) // isSending stays true: the sheet is going away
        } catch {
            isSending = false
            clientTaskId = nil // nothing was registered; a new tap is a new submission
            self.error = APIError.from(error).errorDescription
        }
    }

    /// Picker items load through `loadTransferable`. Items made from a bare asset identifier
    /// (preselected by the UI-test hook) carry no content types and cannot, so those are read
    /// through PhotoKit, which needs library access.
    private static func loadData(_ item: PhotosPickerItem) async throws -> Data {
        if !item.supportedContentTypes.isEmpty {
            guard let d = try await item.loadTransferable(type: Data.self) else { throw ImagePrep.PrepError.unreadable }
            return d
        }
        guard let id = item.itemIdentifier,
              let asset = PHAsset.fetchAssets(withLocalIdentifiers: [id], options: nil).firstObject else {
            throw ImagePrep.PrepError.unreadable
        }
        let opts = PHImageRequestOptions()
        opts.deliveryMode = .highQualityFormat
        opts.isNetworkAccessAllowed = true
        return try await withCheckedThrowingContinuation { cont in
            PHImageManager.default().requestImageDataAndOrientation(for: asset, options: opts) { data, _, _, info in
                if let data { cont.resume(returning: data) } else {
                    cont.resume(throwing: (info?[PHImageErrorKey] as? Error) ?? ImagePrep.PrepError.unreadable)
                }
            }
        }
    }
}

/// New Question: the system photo library picker inline in the sheet, with Wisp's own Cancel and
/// Send. Selection is ordered (the picker numbers it); Send closes the sheet at once and the
/// photos are prepared in the conversation.
struct NewQuestionView: View {
    let onSent: (String) -> Void
    @EnvironmentObject private var model: PhoneModel
    @StateObject private var state: NewQuestionState
    @Environment(\.dismiss) private var dismiss

    init(onSent: @escaping (String) -> Void) {
        self.onSent = onSent
        _state = StateObject(wrappedValue: NewQuestionState(preselectedAssetIds: DebugHooks.takePreselectedLibrary()))
    }

    var body: some View {
        NavigationStack {
            // `photoLibrary: .shared()` so preselected items (the UI-test hook) can be shown;
            // the picker itself needs no library permission.
            PhotosPicker(selection: $state.selection, maxSelectionCount: model.limits.maxImages,
                         selectionBehavior: .continuousAndOrdered, matching: .images,
                         photoLibrary: .shared()) {
                Text("Photos")
            }
            .photosPickerStyle(.inline)
            // Wisp's toolbar has the only Cancel and Send.
            .photosPickerDisabledCapabilities(.selectionActions)
            .ignoresSafeArea(edges: .bottom)
            .disabled(state.isSending)
            // Top: the picker's own bar (filter, Show Selected, search) is at the bottom.
            .safeAreaBar(edge: .top) {
                if let e = state.error {
                    Label(e, systemImage: "exclamationmark.triangle.fill")
                        .font(.footnote)
                        .foregroundStyle(.red)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .glassEffect(.regular, in: .rect(cornerRadius: 16))
                        .padding(.horizontal)
                        .padding(.vertical, 8)
                        .accessibilityIdentifier("newQuestionError")
                }
            }
            .navigationTitle("New Question")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }.disabled(state.isSending)
                }
                ToolbarItem(placement: .confirmationAction) {
                    // Confirm role: the toolbar draws Send as the sheet's prominent (tinted) glass button.
                    Button(role: .confirm) {
                        state.send(model: model, onSent: onSent)
                    } label: {
                        if state.isSending { ProgressView() } else { Text("Send").bold().onAccentForeground() }
                    }
                    .disabled(!state.canSend)
                    .accessibilityIdentifier("send")
                }
            }
            .interactiveDismissDisabled(state.isSending)
        }
    }
}

/// Camera / library picking, numbered thumbnails, preview, delete, drag to reorder,
/// one optional note, one Send for the whole batch.
struct ComposeView: View {
    let onSent: (String) -> Void
    @EnvironmentObject private var model: PhoneModel
    @StateObject private var state: ComposeState
    @State private var pickerItems: [PhotosPickerItem] = []
    @State private var showCamera = false
    @State private var preview: ComposeImage?
    @Environment(\.dismiss) private var dismiss
    private let isFollowUp: Bool

    init(conversationId: String?, initialImages: [Data] = [], onSent: @escaping (String) -> Void) {
        self.onSent = onSent
        self.isFollowUp = conversationId != nil
        let s = ComposeState(conversationId: conversationId)
        for d in initialImages { if let img = ComposeImage(jpeg: d) { s.images.append(img) } }
        _state = StateObject(wrappedValue: s)
    }

    /// Floating glass controls over the photo list, grouped in one container.
    private var bottomBar: some View {
        GlassEffectContainer {
            VStack(alignment: .leading, spacing: 10) {
                if let e = state.error {
                    Label(e, systemImage: "exclamationmark.triangle.fill")
                        .font(.footnote)
                        .foregroundStyle(.red)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .glassEffect(.regular, in: .rect(cornerRadius: 16))
                }
                HStack(spacing: 10) {
                    if UIImagePickerController.isSourceTypeAvailable(.camera) {
                        Button { showCamera = true } label: { Label("Camera", systemImage: "camera") }
                            .buttonStyle(.glass)
                    }
                    PhotosPicker(selection: $pickerItems, maxSelectionCount: max(model.limits.maxImages - state.images.count, 1),
                                 selectionBehavior: .ordered, matching: .images) {
                        Label("Photos", systemImage: "photo.on.rectangle")
                    }
                    .buttonStyle(.glass)
                    .accessibilityIdentifier("pickPhotos")
                }
                .controlSize(.large)
                TextField(isFollowUp ? "Follow-up question" : "Add a note (optional)", text: $state.note, axis: .vertical)
                    .lineLimit(1...4)
                    .accessibilityIdentifier("note")
                    .glassField()
            }
        }
        .padding(.horizontal)
        .padding(.vertical, 8)
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    if state.images.isEmpty && state.preparing == 0 {
                        Text("Add photos of the question. Several pages are solved together, in this order.")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    ForEach(Array(state.images.enumerated()), id: \.element.id) { index, img in
                        HStack(spacing: 12) {
                            Text("\(index + 1)")
                                .font(.headline.monospacedDigit())
                                .frame(width: 26, height: 26)
                                .background(Circle().fill(Color.accentColor))
                                .foregroundStyle(.white)
                            Button { preview = img } label: {
                                Image(uiImage: img.thumbnail)
                                    .resizable()
                                    .aspectRatio(contentMode: .fill)
                                    .frame(width: 64, height: 64)
                                    .clipShape(RoundedRectangle(cornerRadius: 8))
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Photo \(index + 1), preview")
                            Text(ByteCountFormatter.string(fromByteCount: Int64(img.jpeg.count), countStyle: .file))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .accessibilityIdentifier("photo-\(index + 1)")
                    }
                    .onMove { state.move(from: $0, to: $1) }
                    .onDelete { state.delete(at: $0) }
                    if state.preparing > 0 {
                        HStack { ProgressView(); Text("Preparing \(state.preparing)…").foregroundStyle(.secondary) }
                    }
                } header: {
                    Text(state.images.isEmpty ? "Photos" : "Photos · \(state.images.count) of \(model.limits.maxImages)")
                } footer: {
                    if !state.images.isEmpty { Text("Drag ≡ to reorder. Tap a photo to preview.") }
                }

            }
            .environment(\.editMode, .constant(state.images.isEmpty ? .inactive : .active))
            // Explicit: with .automatic the custom bar below got no edge effect at all.
            .scrollEdgeEffectStyle(.soft, for: .bottom)
            // Outside the List: rows in edit mode (needed for drag-to-reorder) cannot take focus.
            // A bar, so the list scrolls under the glass with the system scroll-edge effect.
            .safeAreaBar(edge: .bottom) { bottomBar }
            .navigationTitle(isFollowUp ? "Follow-up" : "New Question")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    // Confirm role: the toolbar draws Send as the sheet's prominent (tinted) glass button.
                    Button(role: .confirm) {
                        if state.send(model: model) { onSent(state.conversationId) }
                    } label: {
                        if state.isSending { ProgressView() } else { Text("Send").bold().onAccentForeground() }
                    }
                    .disabled(!state.canSend)
                    .accessibilityIdentifier("send")
                }
            }
            .onChange(of: pickerItems) { _, items in
                guard !items.isEmpty else { return }
                let selected = items
                pickerItems = []
                Task {
                    var datas: [Data] = []
                    for item in selected {
                        if let d = try? await item.loadTransferable(type: Data.self) { datas.append(d) }
                    }
                    state.add(rawData: datas, limits: model.limits)
                }
            }
            .sheet(item: $preview) { img in
                NavigationStack {
                    ZoomableImage(image: img.full, template: false, label: "Photo preview")
                        .ignoresSafeArea(edges: .bottom)
                        .toolbar { ToolbarItem(placement: .topBarTrailing) { Button("Done") { preview = nil } } }
                        .navigationBarTitleDisplayMode(.inline)
                }
            }
            .fullScreenCover(isPresented: $showCamera) {
                CameraPicker { image in
                    showCamera = false
                    if let image, let d = image.jpegData(compressionQuality: 0.95) {
                        state.add(rawData: [d], limits: model.limits)
                    }
                }
                .ignoresSafeArea()
            }
        }
    }
}

struct CameraPicker: UIViewControllerRepresentable {
    let onDone: (UIImage?) -> Void

    func makeUIViewController(context: Context) -> UIImagePickerController {
        let p = UIImagePickerController()
        p.sourceType = .camera
        p.delegate = context.coordinator
        return p
    }

    func updateUIViewController(_ vc: UIImagePickerController, context: Context) {}

    func makeCoordinator() -> Coordinator { Coordinator(onDone: onDone) }

    final class Coordinator: NSObject, UIImagePickerControllerDelegate, UINavigationControllerDelegate {
        let onDone: (UIImage?) -> Void
        init(onDone: @escaping (UIImage?) -> Void) { self.onDone = onDone }

        func imagePickerController(_ picker: UIImagePickerController, didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]) {
            onDone(info[.originalImage] as? UIImage)
        }

        func imagePickerControllerDidCancel(_ picker: UIImagePickerController) { onDone(nil) }
    }
}
