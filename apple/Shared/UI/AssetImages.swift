import SwiftUI
import UIKit
#if os(watchOS)
import WatchKit
#endif

/// Loads asset PNGs from the on-disk cache, scales math masks for the current body size,
/// and (optionally) fetches missing assets from the Mac.
@MainActor
final class AssetImageLoader: ObservableObject {
    let store: AssetStore
    /// Fetches an asset's bytes; nil when offline / unpaired.
    var fetcher: ((Asset) async -> Data?)?

    private let cache = NSCache<NSString, UIImage>()
    private var inFlight = Set<String>()
    private var failed = Set<String>()

    init(store: AssetStore, fetcher: ((Asset) async -> Data?)? = nil) {
        self.store = store
        self.fetcher = fetcher
    }

    /// The point size math assets were rendered for.
    nonisolated static let referenceBodySize: CGFloat = 17

    /// Current body font size including Dynamic Type.
    nonisolated static var bodySize: CGFloat { UIFont.preferredFont(forTextStyle: .body).pointSize }

    nonisolated static func mathScale(bodySize: CGFloat) -> CGFloat { bodySize / referenceBodySize }

    /// A template image whose point size is the asset size scaled by `k` (body size / 17).
    /// The bitmap is resampled to exactly that size at the screen's integer scale: SwiftUI does
    /// not honour fractional UIImage scales (it drew such images up to 1.3x too large), and an
    /// image inside Text cannot be resized any other way.
    func mathImage(_ asset: Asset, k: CGFloat) -> UIImage? {
        let key = "\(asset.id)@\(k)" as NSString
        if let img = cache.object(forKey: key) { return img }
        guard let base = baseImage(asset), let cg = base.cgImage else { return nil }
        let screen = Self.screenScale
        let pw = max(1, Int((CGFloat(asset.width) * k * screen).rounded()))
        let ph = max(1, Int((CGFloat(asset.height) * k * screen).rounded()))
        guard let ctx = CGContext(data: nil, width: pw, height: ph, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.interpolationQuality = .high
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: pw, height: ph))
        guard let scaled = ctx.makeImage() else { return nil }
        var img = UIImage(cgImage: scaled, scale: screen, orientation: .up)
        if asset.template { img = img.withRenderingMode(.alwaysTemplate) }
        cache.setObject(img, forKey: key)
        return img
    }

    static var screenScale: CGFloat {
        #if os(watchOS)
        WKInterfaceDevice.current().screenScale
        #else
        UIScreen.main.scale
        #endif
    }

    /// A figure at its natural point size.
    func figureImage(_ asset: Asset) -> UIImage? {
        let key = "\(asset.id)@fig" as NSString
        if let img = cache.object(forKey: key) { return img }
        guard let base = baseImage(asset), let cg = base.cgImage else { return nil }
        let scale = asset.width > 0 ? CGFloat(cg.width) / CGFloat(asset.width) : CGFloat(max(asset.scale, 1))
        let img = UIImage(cgImage: cg, scale: scale, orientation: .up)
        cache.setObject(img, forKey: key)
        return img
    }

    private func baseImage(_ asset: Asset) -> UIImage? {
        if let data = store.data(asset.id), let img = UIImage(data: data) { return img }
        requestFetch(asset)
        return nil
    }

    private func requestFetch(_ asset: Asset) {
        guard let fetcher, !inFlight.contains(asset.id), !failed.contains(asset.id) else { return }
        inFlight.insert(asset.id)
        Task { @MainActor in
            let data = await fetcher(asset)
            inFlight.remove(asset.id)
            if let data, UIImage(data: data) != nil {
                try? store.write(asset.id, data: data)
                objectWillChange.send()
            } else {
                failed.insert(asset.id)
            }
        }
    }

    /// Lets a later refresh retry assets that failed to download.
    func resetFailures() { failed.removeAll() }
}

// MARK: - Environment

private struct ReadingWidthKey: EnvironmentKey { static let defaultValue: CGFloat = 160 }

extension EnvironmentValues {
    /// Width available to answer content, used to decide inline versus own-line math.
    var readingWidth: CGFloat {
        get { self[ReadingWidthKey.self] }
        set { self[ReadingWidthKey.self] = newValue }
    }
}
