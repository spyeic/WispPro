import SwiftUI
import UIKit

/// Full-screen zoom for formulas, figures and code. Watch: Digital Crown zooms, drag pans.
/// iPhone: pinch to zoom, drag to pan, double-tap to toggle.
struct ZoomSheet: View {
    let content: ZoomContent
    @EnvironmentObject private var loader: AssetImageLoader
    @Environment(\.dismiss) private var dismiss
    @Environment(\.displayScale) private var displayScale

    var body: some View {
        #if os(iOS)
        NavigationStack {
            inner
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .topBarTrailing) { Button("Done") { dismiss() } }
                    if case .code(_, let code) = content {
                        ToolbarItem(placement: .topBarLeading) { CopyButton(text: code) }
                    }
                }
        }
        #else
        inner
        #endif
    }

    @ViewBuilder private var inner: some View {
        let k = AssetImageLoader.mathScale(bodySize: AssetImageLoader.bodySize)
        switch content {
        case .math(let list):
            let images: [(UIImage, String)] = list.compactMap { m in
                guard let a = m.asset, let img = loader.mathImage(a, k: k, displayScale: displayScale) else { return nil }
                return (img, m.plain)
            }
            if images.isEmpty {
                ScrollView([.horizontal, .vertical]) {
                    VStack(alignment: .leading, spacing: 12) {
                        ForEach(Array(list.enumerated()), id: \.offset) { _, m in
                            Text(verbatim: m.plain).font(.system(.title3, design: .monospaced)).fixedSize()
                        }
                    }.padding()
                }
            } else if images.count == 1 {
                ZoomableImage(image: images[0].0, template: true, label: images[0].1)
            } else {
                TabView {
                    ForEach(Array(images.enumerated()), id: \.offset) { _, pair in
                        ZoomableImage(image: pair.0, template: true, label: pair.1)
                    }
                }
                .tabViewStyle(.page)
            }
        case .figure(let f):
            if let img = loader.figureImage(f.asset) {
                ZoomableImage(image: img, template: false, label: f.alt ?? f.caption ?? "Figure")
            } else {
                Text("Figure not downloaded yet.").foregroundStyle(.secondary)
            }
        case .code(_, let code):
            ScrollView([.horizontal, .vertical]) {
                Text(verbatim: CodeBlockView.normalized(code))
                    .font(.system(.body, design: .monospaced))
                    .fixedSize()
                    .selectableText()
                    .padding()
            }
        }
    }
}

#if os(watchOS)

/// Crown zoom plus drag pan. Starts at "fit the screen", never below natural size for small
/// formulas, so the first view is always at least as large as in the answer.
struct ZoomableImage: View {
    let image: UIImage
    let template: Bool
    let label: String

    @State private var zoom: Double = 1
    @State private var offset: CGSize = .zero
    @State private var dragBase: CGSize = .zero
    @State private var configured = false
    @State private var showHint = true

    var body: some View {
        VStack(spacing: 0) {
            imageArea
            // Below the image area, not over it: the glass hint never covers the formula or
            // figure. Its strip collapses when it fades out, and the image re-centers.
            if showHint {
                Text("Crown: zoom · Drag: pan")
                    .font(.caption2)
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    // A transient control-layer hint: system glass, which also handles Reduce
                    // Transparency and Increase Contrast.
                    .glassEffect(.regular, in: .capsule)
                    .padding(.top, 2)
                    .padding(.bottom, 6)
                    .allowsHitTesting(false)
                    .transition(.opacity)
            }
        }
        .task {
            try? await Task.sleep(nanoseconds: 2_500_000_000)
            withAnimation { showHint = false }
        }
        .background(Color.black.ignoresSafeArea())
        .ignoresSafeArea(edges: .bottom)
        .accessibilityLabel(label)
    }

    private var imageArea: some View {
        GeometryReader { geo in
            let box = CGSize(width: max(geo.size.width - 8, 1), height: max(geo.size.height - 8, 1))
            let fit = min(box.width / image.size.width, box.height / image.size.height)
            // Formulas never start below natural size; figures start fully visible.
            let start = template ? max(fit, 1) : fit
            let w = image.size.width * zoom, h = image.size.height * zoom
            Image(uiImage: image)
                .renderingMode(template ? .template : .original)
                .resizable()
                .interpolation(.high)
                .frame(width: w, height: h)
                .foregroundStyle(.white)
                .offset(offset)
                .frame(width: geo.size.width, height: geo.size.height)
                .clipped()
                .contentShape(Rectangle())
                .gesture(DragGesture()
                    .onChanged { v in
                        offset = clamp(CGSize(width: dragBase.width + v.translation.width,
                                              height: dragBase.height + v.translation.height), w: w, h: h, box: geo.size)
                    }
                    .onEnded { _ in dragBase = offset })
                .focusable()
                .digitalCrownRotation($zoom, from: min(fit, 1), through: max(start * 4, 6, 1), by: 0.02,
                                      sensitivity: .low, isContinuous: false, isHapticFeedbackEnabled: true)
                .onChange(of: zoom) { _, _ in
                    offset = clamp(offset, w: image.size.width * zoom, h: image.size.height * zoom, box: geo.size)
                    dragBase = offset
                }
                // Configure from the first real size: in a watchOS 27 sheet the first layout pass
                // is zero-sized, which made figures start as a dot and shifted formulas right.
                .onChange(of: geo.size, initial: true) { _, size in configure(for: size) }
        }
    }

    private func configure(for size: CGSize) {
        guard !configured, size.width > 8, size.height > 8 else { return }
        configured = true
        let fit = min((size.width - 8) / image.size.width, (size.height - 8) / image.size.height)
        let start = template ? max(fit, 1) : fit
        zoom = start
        // Wide formulas start at their leading edge.
        let sw = image.size.width * start
        if sw > size.width { offset = CGSize(width: (sw - size.width) / 2, height: 0); dragBase = offset }
    }

    private func clamp(_ o: CGSize, w: CGFloat, h: CGFloat, box: CGSize) -> CGSize {
        let mx = max((w - box.width) / 2 + 8, 0), my = max((h - box.height) / 2 + 8, 0)
        return CGSize(width: min(max(o.width, -mx), mx), height: min(max(o.height, -my), my))
    }
}

#else

/// UIScrollView-backed pinch zoom.
struct ZoomableImage: UIViewRepresentable {
    let image: UIImage
    let template: Bool
    let label: String

    func makeUIView(context: Context) -> ZoomingScrollView {
        let v = ZoomingScrollView()
        v.configure(image: image, template: template)
        v.accessibilityLabel = label
        return v
    }

    func updateUIView(_ uiView: ZoomingScrollView, context: Context) {}
}

final class ZoomingScrollView: UIScrollView, UIScrollViewDelegate {
    private let imageView = UIImageView()
    private var lastBounds: CGSize = .zero
    private var isTemplate = false

    func configure(image: UIImage, template: Bool) {
        isTemplate = template
        delegate = self
        showsHorizontalScrollIndicator = true
        showsVerticalScrollIndicator = true
        bouncesZoom = true
        imageView.image = template ? image.withRenderingMode(.alwaysTemplate) : image
        imageView.tintColor = .label
        imageView.contentMode = .scaleAspectFit
        imageView.frame = CGRect(origin: .zero, size: image.size)
        addSubview(imageView)
        contentSize = image.size
        let tap = UITapGestureRecognizer(target: self, action: #selector(doubleTap(_:)))
        tap.numberOfTapsRequired = 2
        addGestureRecognizer(tap)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard bounds.size != lastBounds, let img = imageView.image, img.size.width > 0 else { center(); return }
        lastBounds = bounds.size
        let fit = min(bounds.width / img.size.width, bounds.height / img.size.height)
        minimumZoomScale = min(fit, 1)
        maximumZoomScale = max(fit * 6, 6)
        // Formulas never start below natural size; figures start fully visible.
        zoomScale = (fit < 1 && isTemplate) ? 1 : fit
        center()
    }

    func viewForZooming(in scrollView: UIScrollView) -> UIView? { imageView }

    func scrollViewDidZoom(_ scrollView: UIScrollView) { center() }

    private func center() {
        let dx = max((bounds.width - contentSize.width) / 2, 0)
        let dy = max((bounds.height - contentSize.height) / 2, 0)
        contentInset = UIEdgeInsets(top: dy, left: dx, bottom: dy, right: dx)
    }

    @objc private func doubleTap(_ g: UITapGestureRecognizer) {
        if zoomScale > minimumZoomScale * 1.5 {
            setZoomScale(minimumZoomScale, animated: true)
        } else {
            let p = g.location(in: imageView)
            let s = min(maximumZoomScale, zoomScale * 2.5)
            let size = CGSize(width: bounds.width / s, height: bounds.height / s)
            zoom(to: CGRect(x: p.x - size.width / 2, y: p.y - size.height / 2, width: size.width, height: size.height), animated: true)
        }
    }
}

#endif
