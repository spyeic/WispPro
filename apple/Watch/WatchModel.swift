import Foundation
import SwiftUI
import WatchConnectivity

/// The watch's state: its own offline store, direct pull from the Mac (primary path),
/// and WatchConnectivity input from the phone (credentials, pushed answers and assets).
@MainActor
final class WatchModel: ObservableObject {
    let pairing = PairingStore.shared
    let store: TaskStore
    let loader: AssetImageLoader
    private(set) var syncer: FeedSyncer!
    @Published var isPaired = false
    @Published var lastError: String?

    init() {
        let assets = AssetStore.shared
        store = TaskStore(fileURL: AppPaths.root.appendingPathComponent("tasks.json"), assets: assets,
                          maxTasks: 60, maxBytes: 80 * 1024 * 1024)
        loader = AssetImageLoader(store: assets)
        syncer = FeedSyncer(store: store, device: .watch) { [weak self] in self?.client() }
        loader.fetcher = { [weak self] asset in
            guard let client = self?.client() else { return nil }
            return try? await client.asset(asset)
        }
        if DemoMode.isOn {
            FixtureLoader.loadDemo(into: store)
            isPaired = true
        } else {
            // Debug: `-WispAddress <url> -WispKey <key>` pairs without the phone (simulator tests).
            let d = UserDefaults.standard
            if let a = d.string(forKey: "WispAddress"), let k = d.string(forKey: "WispKey") {
                pairing.address = a
                pairing.key = k
            }
            isPaired = pairing.config != nil
        }
    }

    func client() -> APIClient? {
        guard !DemoMode.isOn, let config = pairing.config else { return nil }
        return APIClient(config: config)
    }

    // MARK: Sync (primary delivery path)

    /// Called when the app becomes active, on pull-to-refresh and on the Refresh button.
    func refresh(full: Bool = false) async {
        guard !DemoMode.isOn else { store.recordSync(error: nil); return }
        guard client() != nil else {
            isPaired = false
            store.recordSync(error: APIError.notConfigured.errorDescription)
            return
        }
        isPaired = true
        loader.resetFailures()
        do {
            try await syncer.sync(full: full)
            lastError = nil
        } catch {
            lastError = APIError.from(error).errorDescription
        }
    }

    // MARK: WatchConnectivity input (secondary path)

    func applyCredentials(address: String, key: String) {
        guard !DemoMode.isOn, !address.isEmpty, !key.isEmpty else { return }
        let changed = pairing.address != address || pairing.key != key
        pairing.address = address
        pairing.key = key
        isPaired = pairing.config != nil
        if changed { Task { await refresh(full: true) } }
    }

    /// The phone cleared the history (or saw a clear): delete every answer the mark covers. The
    /// feed's own `history_mark` does the same at the next sync, so a missed message is harmless.
    func applyHistoryMark(_ mark: Int) {
        guard !DemoMode.isOn else { return }
        store.applyHistoryMark(mark)
    }

    /// A task pushed by the phone. Deduped by task_id with whatever the feed delivered.
    func receivePushed(task: WispTask) {
        store.upsert(task)
        Task { await completeLocalDeliveries() }
    }

    func receivedAsset() {
        loader.objectWillChange.send()
        Task { await completeLocalDeliveries() }
    }

    /// Marks pushed tasks complete when every asset is on disk, fetches what is missing if the
    /// Mac is reachable, then acks. Without a network the ack waits for the next sync.
    func completeLocalDeliveries() async {
        for t in store.collection.all where t.status == .completed && !store.isComplete(t.taskId) {
            if store.hasAllAssets(t) { store.markComplete(t.taskId) }
        }
        guard let client = client() else { return }
        var report = FeedSyncer.Report()
        try? await syncer.completeDeliveries(client: client, report: &report)
    }
}
