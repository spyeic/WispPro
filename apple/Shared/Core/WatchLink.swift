import Foundation

/// Keys of the WatchConnectivity payloads exchanged between the phone and the watch.
enum WatchLink {
    /// applicationContext: the latest pairing, replaced on every change.
    static let address = "address"
    static let pairingKey = "pairingKey"
    static let updatedAt = "updatedAt"

    /// transferUserInfo: one task, encoded with WispJSON.
    static let taskJSON = "taskJSON"

    /// transferFile metadata: the asset id of the PNG being transferred.
    static let assetId = "assetId"

    static func encode(task: WispTask) -> [String: Any]? {
        guard let data = try? WispJSON.encoder.encode(task) else { return nil }
        return [taskJSON: data]
    }

    static func decodeTask(_ info: [String: Any]) -> WispTask? {
        guard let data = info[taskJSON] as? Data else { return nil }
        return try? WispJSON.decoder.decode(WispTask.self, from: data)
    }
}
