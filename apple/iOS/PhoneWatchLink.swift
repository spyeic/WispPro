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

    private let historyMarkKey = "wisp.watchHistoryMark"

    /// Sends the current Mac address, pairing key and history mark. The latest context replaces
    /// older ones, so a watch that was off or out of range still gets the newest mark.
    func pushCredentials() {
        guard ready else { return }
        let p = PairingStore.shared
        let ctx: [String: Any] = [WatchLink.address: p.address, WatchLink.pairingKey: p.key,
                                  WatchLink.historyMark: defaults.integer(forKey: historyMarkKey),
                                  WatchLink.updatedAt: Date().timeIntervalSince1970]
        try? WCSession.default.updateApplicationContext(ctx)
    }

    /// Tells the watch to purge now: a message when Wisp on the watch is reachable, and the
    /// application context (delivered later, also in the background) in any case.
    func pushHistoryMark(_ mark: Int) {
        noteHistoryMark(mark)
        guard ready else { return }
        pushCredentials()
        if WCSession.default.isReachable {
            WCSession.default.sendMessage([WatchLink.historyMark: mark], replyHandler: nil, errorHandler: nil)
        }
    }

    /// Records the phone's current history mark for the next context (also when a reset Mac
    /// lowered it), without sending anything.
    func noteHistoryMark(_ mark: Int) {
        defaults.set(mark, forKey: historyMarkKey)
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
