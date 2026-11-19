import Foundation
import Photos
import UIKit

/// Launch arguments for simulator testing and UI tests. None of them is needed in normal use.
///   -WispAddress http://127.0.0.1:8799 -WispKey <key>   set the pairing (stored as usual)
///   -WispReset YES                                       wipe local tasks and submissions first
///   -WispCompose YES                                     open New Question on launch
///   -WispComposeLibrary 3,1,2                            prefill it with the newest N library photos,
///                                                        in this order (1 = oldest of the N)
///   -WispOpen newest                                     open the newest conversation
///   -WispDemo YES                                        bundled fixtures, no Mac (shared with the watch)
enum DebugHooks {
    private static var d: UserDefaults { .standard }

    static func applyLaunchSettings() {
        if d.bool(forKey: "WispReset") {
            try? FileManager.default.removeItem(at: AppPaths.root)
            UserDefaults.standard.removeObject(forKey: "wisp.notifiedTaskIds")
        }
        if let address = d.string(forKey: "WispAddress"), let key = d.string(forKey: "WispKey") {
            PairingStore.shared.address = address
            PairingStore.shared.key = key
        }
    }

    @MainActor
    static func onRootAppear(nav: Navigation) {
        if d.bool(forKey: "WispCompose") || d.string(forKey: "WispComposeLibrary") != nil {
            nav.composing = true
        } else if d.string(forKey: "WispOpen") == "newest", let c = PhoneModel.shared.conversations.first {
            nav.path = [.conversation(c.id)]
        }
    }

    private static var filled = false

    @MainActor
    static func fillCompose(_ state: ComposeState, limits: Limits) {
        guard !filled, let spec = d.string(forKey: "WispComposeLibrary") else { return }
        filled = true
        let order = spec.split(separator: ",").compactMap { Int($0.trimmingCharacters(in: .whitespaces)) }
        guard !order.isEmpty else { return }
        PHPhotoLibrary.requestAuthorization(for: .readWrite) { status in
            guard status == .authorized || status == .limited else { return }
            let opts = PHFetchOptions()
            opts.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
            opts.fetchLimit = order.max() ?? order.count
            let result = PHAsset.fetchAssets(with: .image, options: opts)
            var newest: [PHAsset] = []
            result.enumerateObjects { a, _, _ in newest.append(a) }
            let oldestFirst = Array(newest.reversed())
            let picked = order.compactMap { $0 >= 1 && $0 <= oldestFirst.count ? oldestFirst[$0 - 1] : nil }
            var datas = [Data?](repeating: nil, count: picked.count)
            let group = DispatchGroup()
            let ro = PHImageRequestOptions()
            ro.isSynchronous = false
            ro.deliveryMode = .highQualityFormat
            ro.isNetworkAccessAllowed = true
            for (i, asset) in picked.enumerated() {
                group.enter()
                PHImageManager.default().requestImageDataAndOrientation(for: asset, options: ro) { data, _, _, _ in
                    datas[i] = data
                    group.leave()
                }
            }
            group.notify(queue: .main) {
                state.add(rawData: datas.compactMap { $0 }, limits: limits)
                if let note = d.string(forKey: "WispComposeNote") { state.note = note }
            }
        }
    }
}
