import Foundation
import Photos
import UIKit

/// Launch arguments for simulator testing and UI tests. None of them is needed in normal use.
///   -WispAddress http://127.0.0.1:8799 -WispKey <key>   set the pairing (stored as usual)
///   -WispReset YES                                       wipe local tasks and submissions first
///   -WispCompose YES                                     open New Question on launch
///   -WispComposeLibrary 3,1,2                            open New Question with the N photos most recently
///                                                        added to the library already selected in the
///                                                        picker, in this order (1 = earliest added of the
///                                                        N); Send uploads them in that order
///   -WispPrepareDelay 4                                  (Debug builds only) New Question waits this many
///                                                        seconds before preparing its photos, so the
///                                                        "Preparing…" state can be seen and tested
///   -WispOpen newest                                     open the newest conversation
///   -WispOpen <task_id>                                  open that task's full answer
///   -WispDemo YES                                        bundled fixtures, no Mac (shared with the watch)
enum DebugHooks {
    private static var d: UserDefaults { .standard }

    /// Artificially slow New Question preparation. Always 0 outside Debug builds and by default.
    static var prepareDelay: TimeInterval {
        #if DEBUG
        return max(d.double(forKey: "WispPrepareDelay"), 0)
        #else
        return 0
        #endif
    }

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
        if let spec = d.string(forKey: "WispComposeLibrary") {
            openComposeWithLibrary(spec, nav: nav)
        } else if d.bool(forKey: "WispCompose") {
            nav.composing = true
        } else if d.string(forKey: "WispOpen") == "newest", let c = PhoneModel.shared.conversations.first {
            nav.path = [.conversation(c.id)]
        } else if let id = d.string(forKey: "WispOpen"), let t = PhoneModel.shared.store.task(id) {
            nav.path = [.conversation(t.conversationId), .answer(t.taskId)]
        }
    }

    private static var libraryRequested = false
    private static var preselectedLibrary: [String] = []

    /// Asset identifiers for the next New Question sheet to start with; consumed once.
    @MainActor
    static func takePreselectedLibrary() -> [String] {
        defer { preselectedLibrary = [] }
        return preselectedLibrary
    }

    /// Looks up the requested library photos, then opens New Question with them already selected
    /// in the inline picker, in this order. Sending goes through the sheet's own Send button.
    @MainActor
    private static func openComposeWithLibrary(_ spec: String, nav: Navigation) {
        guard !libraryRequested else { return }
        libraryRequested = true
        let order = spec.split(separator: ",").compactMap { Int($0.trimmingCharacters(in: .whitespaces)) }
        PHPhotoLibrary.requestAuthorization(for: .readWrite) { status in
            var ids: [String] = []
            if status == .authorized || status == .limited, !order.isEmpty {
                let opts = PHFetchOptions()
                // Added date, not creation date: `simctl addmedia` gives the sample pages one
                // shared creation date (from the files), so only the import order tells them apart.
                opts.sortDescriptors = [NSSortDescriptor(key: "addedDate", ascending: false)]
                opts.fetchLimit = order.max() ?? order.count
                let result = PHAsset.fetchAssets(with: .image, options: opts)
                var newest: [String] = []
                result.enumerateObjects { a, _, _ in newest.append(a.localIdentifier) }
                let oldestFirst = Array(newest.reversed())
                ids = order.compactMap { $0 >= 1 && $0 <= oldestFirst.count ? oldestFirst[$0 - 1] : nil }
            }
            let picked = ids
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    preselectedLibrary = picked
                    nav.composing = true
                }
            }
        }
    }
}
