import Foundation
import WatchConnectivity

/// Phone side of WatchConnectivity: sends the pairing to the watch (applicationContext) and
/// pushes finished tasks (transferUserInfo) and their PNGs (transferFile). The watch dedupes
/// by task_id, so a push racing the watch's own pull is harmless.
final class PhoneWatchLink: NSObject, WCSessionDelegate {
    static let shared = PhoneWatchLink()

    private let defaults = UserDefaults.standard
    private let forwardedKey = "wisp.forwardedTasks"
    private let forwardedAssetsKey = "wisp.forwardedAssets"
    private let lock = NSLock()

    func activate() {
        guard WCSession.isSupported(), WCSession.default.delegate == nil else { return }
        WCSession.default.delegate = self
        WCSession.default.activate()
    }

    private var ready: Bool {
        guard WCSession.isSupported() else { return false }
        let s = WCSession.default
        return s.activationState == .activated && s.isPaired && s.isWatchAppInstalled
    }

    var watchStatus: String {
        guard WCSession.isSupported() else { return "This iPhone does not support Apple Watch." }
        let s = WCSession.default
        if s.activationState != .activated { return "Connecting to Apple Watch…" }
        if !s.isPaired { return "No Apple Watch is paired with this iPhone." }
        if !s.isWatchAppInstalled { return "Wisp is not installed on your Apple Watch." }
        return "Wisp on Apple Watch receives the pairing automatically."
    }

    /// Sends the current Mac address and pairing key. The latest context replaces older ones.
    func pushCredentials() {
        guard ready else { return }
        let p = PairingStore.shared
        let ctx: [String: Any] = [WatchLink.address: p.address, WatchLink.pairingKey: p.key,
                                  WatchLink.updatedAt: Date().timeIntervalSince1970]
        try? WCSession.default.updateApplicationContext(ctx)
    }

    /// Pushes a terminal task once.
    func forward(task: WispTask) {
        guard task.status.isTerminal, ready else { return }
        let token = "\(task.taskId):\(task.status.raw)"
        guard markOnce(token, key: forwardedKey) else { return }
        if let info = WatchLink.encode(task: task) {
            WCSession.default.transferUserInfo(info)
        }
    }

    /// Pushes a cached asset file once.
    func forward(assetId: String) {
        guard ready else { return }
        let url = AssetStore.shared.fileURL(assetId)
        guard FileManager.default.fileExists(atPath: url.path), markOnce(assetId, key: forwardedAssetsKey) else { return }
        WCSession.default.transferFile(url, metadata: [WatchLink.assetId: assetId])
    }

    private func markOnce(_ token: String, key: String) -> Bool {
        lock.withLock {
            var list = defaults.stringArray(forKey: key) ?? []
            if list.contains(token) { return false }
            list.append(token)
            if list.count > 1000 { list.removeFirst(list.count - 1000) }
            defaults.set(list, forKey: key)
            return true
        }
    }

    // MARK: WCSessionDelegate

    func session(_ session: WCSession, activationDidCompleteWith activationState: WCSessionActivationState, error: Error?) {
        if activationState == .activated { pushCredentials() }
    }

    func sessionDidBecomeInactive(_ session: WCSession) {}

    func sessionDidDeactivate(_ session: WCSession) {
        // Switching to another watch: activate again for the new one.
        WCSession.default.activate()
    }

    func sessionWatchStateDidChange(_ session: WCSession) {
        pushCredentials()
    }
}
