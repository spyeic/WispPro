import Foundation
import WatchConnectivity

/// Receives pairing credentials, pushed tasks and pushed asset files from the iPhone.
final class WatchSession: NSObject, WCSessionDelegate {
    static let shared = WatchSession()
    weak var model: WatchModel?

    func activate(model: WatchModel) {
        self.model = model
        guard WCSession.isSupported(), WCSession.default.delegate == nil else { return }
        WCSession.default.delegate = self
        WCSession.default.activate()
    }

    /// Whether WatchConnectivity still has queued input; the background task waits for it.
    var hasPendingContent: Bool {
        WCSession.isSupported() && WCSession.default.hasContentPending
    }

    func session(_ session: WCSession, activationDidCompleteWith state: WCSessionActivationState, error: Error?) {
        let ctx = session.receivedApplicationContext
        if !ctx.isEmpty { applyContext(ctx) }
    }

    func session(_ session: WCSession, didReceiveApplicationContext applicationContext: [String: Any]) {
        applyContext(applicationContext)
    }

    func session(_ session: WCSession, didReceiveUserInfo userInfo: [String: Any] = [:]) {
        guard let task = WatchLink.decodeTask(userInfo) else { return }
        Task { @MainActor in self.model?.receivePushed(task: task) }
    }

    func session(_ session: WCSession, didReceive file: WCSessionFile) {
        // The file is deleted when this method returns, so move it synchronously.
        guard let id = file.metadata?[WatchLink.assetId] as? String else { return }
        try? AssetStore.shared.adopt(id, from: file.fileURL)
        Task { @MainActor in self.model?.receivedAsset() }
    }

    /// Clear History on the phone: purge now instead of at the next sync.
    func session(_ session: WCSession, didReceiveMessage message: [String: Any]) {
        guard let mark = message[WatchLink.historyMark] as? Int else { return }
        Task { @MainActor in self.model?.applyHistoryMark(mark) }
    }

    private func applyContext(_ ctx: [String: Any]) {
        let address = ctx[WatchLink.address] as? String ?? ""
        let key = ctx[WatchLink.pairingKey] as? String ?? ""
        let mark = ctx[WatchLink.historyMark] as? Int
        Task { @MainActor in
            if let mark { self.model?.applyHistoryMark(mark) }
            self.model?.applyCredentials(address: address, key: key)
        }
    }
}
