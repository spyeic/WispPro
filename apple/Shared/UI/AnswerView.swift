import SwiftUI
import UIKit

/// Platform differences of the shared renderer.
struct AnswerStyle {
    var isWatch: Bool
    /// Collapse an item's explanation behind a tap when it is longer than this reading weight
    /// and the answer has several questions. nil: never collapse.
    var collapseThreshold: Int?
    var itemSpacing: CGFloat
    var blockSpacing: CGFloat
    var codeFont: Font
    var figureCornerRadius: CGFloat
    /// The phone shows a "full code" button with copy.
    var showsCodeActions: Bool
    /// Multi-part answers (1(a), 1(b), 2(a) …): space between main questions, between the subparts
    /// of one main question, and the leading rule that spans a main question. The watch's rule and
    /// gap cost 6 pt of formula width in all.
    var groupSpacing: CGFloat
    var subpartSpacing: CGFloat
    var groupBarWidth: CGFloat
    var groupBarGap: CGFloat
    var groupHeaderFont: Font

    static let watch = AnswerStyle(isWatch: true, collapseThreshold: 700, itemSpacing: 16, blockSpacing: 10,
                                   codeFont: .system(.footnote, design: .monospaced), figureCornerRadius: 6,
                                   showsCodeActions: false,
                                   groupSpacing: 26, subpartSpacing: 12, groupBarWidth: 2, groupBarGap: 4,
                                   groupHeaderFont: .headline)
    static let phone = AnswerStyle(isWatch: false, collapseThreshold: nil, itemSpacing: 28, blockSpacing: 14,
                                   codeFont: .system(.callout, design: .monospaced), figureCornerRadius: 10,
                                   showsCodeActions: true,
                                   groupSpacing: 40, subpartSpacing: 22, groupBarWidth: 3, groupBarGap: 10,
                                   groupHeaderFont: .title3.weight(.bold))
}

/// Colours that tell neighbouring main questions apart in a multi-part answer: group 0, 2, 4 … cyan
/// (the app accent), group 1, 3, 5 … amber. Colour only reinforces the header and spacing. It marks
/// the leading rule, the labels and the tint of the answer cards; the working is never tinted.
struct GroupTint: Equatable {
    let index: Int

    /// Rule and label colour. Light appearance uses deeper shades (4.9:1 or better on white and on the
    /// grouped card background); dark appearance and the watch's black use the bright ones.
    func ink(_ scheme: ColorScheme) -> Color {
        switch (index % 2, scheme) {
        case (0, .light): return Color(red: 0.00, green: 0.45, blue: 0.58)   // #00738F
        case (0, _): return Color.accentColor                                // #5EC8E6
        case (_, .light): return Color(red: 0.64, green: 0.33, blue: 0.00)   // #A35400
        default: return Color(red: 1.00, green: 0.71, blue: 0.29)           // #FFB54A
        }
    }

    /// Answer-card fill. Text on it stays the primary colour (black or white).
    func cardFill(_ scheme: ColorScheme) -> Color {
        index % 2 == 0
            ? Color.accentColor.opacity(0.18)
            : Color(red: 1.00, green: 0.66, blue: 0.20).opacity(scheme == .light ? 0.20 : 0.22)
    }
}

/// What the zoom view shows.
enum ZoomContent: Identifiable {
    case math([MathContent])
    case figure(Figure)
    case code(language: String?, code: String)

    var id: String {
        switch self {
        case .math(let ms): return "m:" + ms.map { $0.asset?.id ?? $0.plain }.joined(separator: ",")
        case .figure(let f): return "f:" + f.asset.id
        case .code(_, let c): return "c:\(c.hashValue)"
        }
    }
}

/// Stable anchor ids for scrolling to a question or a block.
enum AnswerAnchor {
    static func item(_ i: Int) -> String { "item-\(i)" }
    static func block(_ i: Int, _ b: Int) -> String { "block-\(i)-\(b)" }
    /// Header of main question `g` in a multi-part answer.
    static func group(_ g: Int) -> String { "group-\(g)" }
    static let end = "answer-end"
}

// MARK: - Whole answer

/// Renders the items of one Answer. Each item reads like a written solution: the question label,
/// the blocks (steps) of that question, then its final answer.
struct AnswerItemsView: View {
    let answer: Answer
    let style: AnswerStyle
    @Binding var zoom: ZoomContent?
    /// Item indices whose collapsed explanation the user expanded.
    @Binding var expanded: Set<Int>

    var body: some View {
        if let groups = QuestionGrouping.groups(for: answer) {
            VStack(alignment: .leading, spacing: style.groupSpacing) {
                if let notice = answer.notice, !notice.isEmpty {
                    NoticeView(text: notice, style: style)
                        .padding(.bottom, style.itemSpacing - style.groupSpacing)
                }
                ForEach(Array(groups.enumerated()), id: \.offset) { g, group in
                    QuestionGroupView(group: group, index: g, language: answer.language,
                                      style: style) { i, sub, tint in
                        item(i, subLabel: sub, tint: tint)
                    }
                }
            }
        } else {
            VStack(alignment: .leading, spacing: style.itemSpacing) {
                if let notice = answer.notice, !notice.isEmpty {
                    NoticeView(text: notice, style: style)
                }
                ForEach(Array(answer.items.enumerated()), id: \.offset) { i, _ in
                    item(i, subLabel: nil, tint: nil)
                }
            }
        }
    }

    private func item(_ i: Int, subLabel: String?, tint: GroupTint?) -> some View {
        let item = answer.items[i]
        return ItemView(item: item, index: i, language: answer.language, style: style,
                        collapsible: isCollapsible(item), expanded: expandedBinding(i), zoom: $zoom,
                        subLabel: subLabel, tint: tint)
            .id(AnswerAnchor.item(i))
    }

    private func isCollapsible(_ item: AnswerItem) -> Bool {
        guard let t = style.collapseThreshold, answer.items.count > 1 else { return false }
        return item.blocks.reduce(0) { $0 + $1.readingWeight } > t
    }

    private func expandedBinding(_ i: Int) -> Binding<Bool> {
        Binding(get: { expanded.contains(i) },
                set: { if $0 { expanded.insert(i) } else { expanded.remove(i) } })
    }
}

/// One main question of a multi-part answer: its header ("Q1" / "第 1 题") and its subparts, with a
/// thin coloured rule down the leading edge that spans the whole group.
struct QuestionGroupView<Item: View>: View {
    let group: QuestionGroup
    /// Position among the main questions: picks the colour and the header's scroll anchor.
    let index: Int
    let language: String?
    let style: AnswerStyle
    @ViewBuilder let item: (_ index: Int, _ subLabel: String?, _ tint: GroupTint) -> Item
    @Environment(\.readingWidth) private var readingWidth
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let tint = GroupTint(index: index)
        let indent = style.groupBarWidth + style.groupBarGap
        VStack(alignment: .leading, spacing: style.subpartSpacing) {
            // The header sits as close to its first subpart as a label sits to its working.
            VStack(alignment: .leading, spacing: style.blockSpacing / 2) {
                Text(verbatim: ItemView.labelText(group.main, language: language))
                    .font(style.groupHeaderFont)
                    .foregroundStyle(tint.ink(colorScheme))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityAddTraits(.isHeader)
                    .id(AnswerAnchor.group(index))
                if let first = group.items.first { item(first, group.subs[0], tint) }
            }
            ForEach(Array(group.items.enumerated().dropFirst()), id: \.offset) { k, i in
                item(i, group.subs[k], tint)
            }
        }
        .environment(\.readingWidth, readingWidth - indent)
        .padding(.leading, indent)
        .background(alignment: .leading) {
            Capsule()
                .fill(tint.ink(colorScheme))
                .frame(width: style.groupBarWidth)
                .accessibilityHidden(true)
        }
    }
}

struct NoticeView: View {
    let text: String
    let style: AnswerStyle
    /// On the watch the notice starts as two lines so the first screen still reaches Q1.
    @State private var expanded = false

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 5) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.yellow)
            Text(verbatim: text)
                .font(.footnote)
                .lineLimit(style.isWatch && !expanded ? 2 : nil)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 5)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.yellow.opacity(0.15)))
        .contentShape(Rectangle())
        .onTapGesture { withAnimation { expanded.toggle() } }
        .accessibilityElement(children: .combine)
        .accessibilityHint(style.isWatch && !expanded ? "Tap to read the whole notice" : "")
    }
}

struct ItemView: View {
    let item: AnswerItem
    let index: Int
    let language: String?
    let style: AnswerStyle
    let collapsible: Bool
    @Binding var expanded: Bool
    @Binding var zoom: ZoomContent?
    /// In a multi-part answer: the subpart label shown instead of the full label ("(a)"; nil for an
    /// item that answers the main question itself), and the group's colour.
    var subLabel: String? = nil
    var tint: GroupTint? = nil
    @Environment(\.colorScheme) private var colorScheme

    /// Written-solution order: the question label, the steps, then the final answer.
    var body: some View {
        // The header sits closer to its own working than the steps sit to each other.
        VStack(alignment: .leading, spacing: style.blockSpacing / 2) {
            if let tint {
                if let subLabel {
                    ItemLabelView(text: subLabel, color: tint.ink(colorScheme))
                        .accessibilityLabel(Self.labelText(item.label ?? subLabel, language: language))
                }
            } else if let label = item.label, !label.isEmpty {
                ItemLabelView(text: Self.labelText(label, language: language))
            }
            VStack(alignment: .leading, spacing: style.blockSpacing) {
                let blocks = item.blocks.enumerated().filter { $0.element.isKnown }
                if !blocks.isEmpty {
                    if collapsible && !expanded {
                        Button {
                            withAnimation { expanded = true }
                        } label: {
                            Label(Self.expandText(stepCount: blocks.count, language: language),
                                  systemImage: "chevron.down")
                                .font(.footnote)
                        }
                        .buttonStyle(.bordered)
                    } else {
                        ForEach(blocks, id: \.offset) { b, block in
                            BlockView(block: block, style: style, zoom: $zoom)
                                .id(AnswerAnchor.block(index, b))
                        }
                    }
                }
                if hasConclusion {
                    ConclusionView(inlines: item.conclusion, zoom: $zoom,
                                   fill: tint?.cardFill(colorScheme) ?? Color.accentColor.opacity(0.18))
                }
            }
        }
    }

    /// An empty conclusion would leave an empty card now that the label is no longer in it.
    private var hasConclusion: Bool {
        item.conclusion.contains { inline in
            switch inline {
            case .text(let t): return !t.isEmpty
            case .math: return true
            case .unknown: return false
            }
        }
    }

    static func isChinese(_ language: String?) -> Bool { language?.lowercased().hasPrefix("zh") == true }

    static func labelText(_ label: String, language: String?) -> String {
        isChinese(language) ? "第 \(label) 题" : "Q\(label)"
    }

    static func expandText(stepCount: Int, language: String?) -> String {
        isChinese(language) ? "展开解释（\(stepCount) 段）" : "Show explanation (\(stepCount))"
    }
}

/// The question label ("Q1"): a small header line at the start of the item.
struct ItemLabelView: View {
    let text: String
    var color: Color = .accentColor

    var body: some View {
        Text(verbatim: text)
            .font(.footnote.weight(.bold))
            .foregroundStyle(color)
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityAddTraits(.isHeader)
    }
}

/// The final answer, after the working: always visible, emphasised, in a tinted card.
struct ConclusionView: View {
    let inlines: [Inline]
    @Binding var zoom: ZoomContent?
    var fill: Color = Color.accentColor.opacity(0.18)
    @Environment(\.readingWidth) private var readingWidth

    var body: some View {
        InlineFlowView(inlines: inlines, weight: .semibold, zoom: $zoom)
            .environment(\.readingWidth, readingWidth - 16)
            .padding(.vertical, 6)
            .padding(.horizontal, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 8).fill(fill))
    }
}

// MARK: - Blocks

struct BlockView: View {
    let block: Block
    let style: AnswerStyle
    @Binding var zoom: ZoomContent?
    @Environment(\.readingWidth) private var readingWidth
    /// Width taken by a hanging step number ("2." plus spacing).
    /// Width of the hanging step-number column, from the same body size the math uses, so the
    /// space left for inline formulas is known exactly (a formula wider than it gets its own line).
    private var stepIndent: CGFloat { (AssetImageLoader.bodySize * 1.6).rounded() }

    var body: some View {
        switch block {
        case .paragraph(let step, let inlines):
            if let step {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(verbatim: "\(step).")
                        .font(.body.weight(.bold))
                        .frame(width: stepIndent - 6, alignment: .leading)
                        .lineLimit(1)
                        .minimumScaleFactor(0.6)
                        .monospacedDigit()
                        .foregroundStyle(Color.accentColor)
                        .accessibilityLabel("Step \(step)")
                    InlineFlowView(inlines: inlines, weight: .regular, zoom: $zoom)
                        .environment(\.readingWidth, readingWidth - stepIndent)
                }
            } else {
                InlineFlowView(inlines: inlines, weight: .regular, zoom: $zoom)
            }
        case .math(let m):
            DisplayMathView(math: m, zoom: $zoom)
        case .code(let language, let code):
            CodeBlockView(language: language, code: code, style: style, zoom: $zoom)
        case .figure(let f):
            FigureView(figure: f, style: style, zoom: $zoom)
        case .unknown:
            EmptyView()
        }
    }
}

/// Text with inline math. Math that fits flows inside the line (aligned on the asset's
/// baseline); math wider than the reading width breaks out onto its own scrollable line.
/// Tapping a paragraph that contains rendered math opens those formulas in the zoom view.
struct InlineFlowView: View {
    let inlines: [Inline]
    let weight: Font.Weight
    @Binding var zoom: ZoomContent?
    @EnvironmentObject private var loader: AssetImageLoader
    @Environment(\.readingWidth) private var readingWidth
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.displayScale) private var displayScale

    private enum Run {
        case text([Inline])
        /// A formula too wide for the line, with short punctuation that followed it (", " / ":").
        case wide(MathContent, trailing: String?)
    }

    var body: some View {
        let k = AssetImageLoader.mathScale(bodySize: AssetImageLoader.bodySize)
        let runs = makeRuns(k: k)
        let formulas = inlines.compactMap { i -> MathContent? in
            if case .math(let m) = i, m.asset != nil { return m } else { return nil }
        }
        VStack(alignment: .leading, spacing: 6) {
            ForEach(Array(runs.enumerated()), id: \.offset) { _, run in
                switch run {
                case .text(let part):
                    text(for: part, k: k)
                        .font(.body.weight(weight))
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                case .wide(let m, let trailing):
                    DisplayMathView(math: m, zoom: $zoom, trailing: trailing, centered: false)
                }
            }
        }
        .contentShape(Rectangle())
        .onTapGesture {
            if !formulas.isEmpty { zoom = .math(formulas) }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(inlines.map(\.plainText).joined())
        .id(dynamicTypeSize)
    }

    private func makeRuns(k: CGFloat) -> [Run] {
        var runs: [Run] = []
        var current: [Inline] = []
        var i = 0
        while i < inlines.count {
            let inline = inlines[i]
            if case .math(let m) = inline, let a = m.asset, CGFloat(a.width) * k > readingWidth - 6,
               loader.mathImage(a, k: k, displayScale: displayScale) != nil {
                if !current.isEmpty { runs.append(.text(current)); current = [] }
                // Keep "," ":" "." right after the formula instead of alone on the next line.
                var trailing: String?
                if i + 1 < inlines.count, case .text(let t) = inlines[i + 1] {
                    let punct = String(t.prefix { $0.isPunctuation }.prefix(2))
                    if !punct.isEmpty {
                        trailing = punct
                        let rest = String(String(t.dropFirst(punct.count)).drop { $0 == " " })
                        i += 1
                        runs.append(.wide(m, trailing: trailing))
                        if !rest.isEmpty { current.append(.text(rest)) }
                        i += 1
                        continue
                    }
                }
                runs.append(.wide(m, trailing: trailing))
            } else {
                current.append(inline)
            }
            i += 1
        }
        if !current.isEmpty { runs.append(.text(current)) }
        return runs
    }

    private func text(for part: [Inline], k: CGFloat) -> Text {
        var t = Text(verbatim: "")
        for inline in part {
            switch inline {
            case .text(let s):
                t = Text("\(t)\(Text(verbatim: s))")
            case .math(let m):
                let formula: Text
                if let a = m.asset, let img = loader.mathImage(a, k: k, displayScale: displayScale) {
                    formula = Text(Image(uiImage: img).renderingMode(a.template ? .template : .original))
                        .baselineOffset(-CGFloat(a.baseline) * k)
                } else {
                    formula = Text(verbatim: m.plain).font(.system(.body, design: .monospaced))
                }
                t = Text("\(t)\(formula)")
            case .unknown:
                break
            }
        }
        return t
    }
}

/// A display formula on its own line at natural (scaled) size. Wider than the screen: it
/// scrolls horizontally, never shrinks. Missing asset: `plain` in monospace.
struct DisplayMathView: View {
    let math: MathContent
    @Binding var zoom: ZoomContent?
    var trailing: String? = nil
    var centered = true
    @EnvironmentObject private var loader: AssetImageLoader
    @Environment(\.readingWidth) private var readingWidth
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.displayScale) private var displayScale

    var body: some View {
        let k = AssetImageLoader.mathScale(bodySize: AssetImageLoader.bodySize)
        Group {
            if let a = math.asset, let img = loader.mathImage(a, k: k, displayScale: displayScale) {
                let size = img.size
                let line = HStack(alignment: .firstTextBaseline, spacing: 1) {
                    Image(uiImage: img)
                        .renderingMode(a.template ? .template : .original)
                        .resizable()
                        .interpolation(.high)
                        .frame(width: size.width, height: size.height)
                        .alignmentGuide(.firstTextBaseline) { d in d.height - CGFloat(a.baseline) * k }
                    if let trailing { Text(verbatim: trailing).font(.body) }
                }
                // Measured, not estimated: if it does not fit the actual width it scrolls
                // sideways with a visible "more" badge; it is never scaled down.
                OverflowHScroll(centered: centered) { line }
                    .accessibilityHint(size.width > readingWidth ? "Scrolls sideways" : "")
            } else {
                OverflowHScroll {
                    Text(verbatim: math.plain + (trailing ?? ""))
                        .font(.system(.body, design: .monospaced))
                        .fixedSize()
                }
            }
        }
        .padding(.vertical, 2)
        .contentShape(Rectangle())
        .onTapGesture { zoom = .math([math]) }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(math.plain)
        .accessibilityAddTraits(.isButton)
        .id(dynamicTypeSize)
    }
}

/// Horizontal scroll for content wider than the screen, with visible "more" chevrons on the
/// side(s) that still hide content, so a clipped formula or code line is never mistaken for
/// the whole thing.
struct OverflowHScroll<Content: View>: View {
    /// Center content that turns out to fit (display formulas).
    var centered = false
    @ViewBuilder var content: Content
    @State private var minX: CGFloat = 0
    @State private var contentWidth: CGFloat = 0
    @State private var viewWidth: CGFloat = 0
    @State private var space = "hs-" + UUID().uuidString

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            content
                .fixedSize(horizontal: true, vertical: true)
                .background(GeometryReader { g in
                    // State tracking was added because preferences did not propagate out of this scroll view on watchOS 10.
                    Color.clear
                        .onAppear { contentWidth = g.size.width; minX = g.frame(in: .named(space)).minX }
                        .onChange(of: g.size.width) { _, w in contentWidth = w }
                        .onChange(of: g.frame(in: .named(space)).minX) { _, x in minX = x }
                })
                .frame(minWidth: viewWidth, alignment: centered ? .center : .leading)
        }
        .coordinateSpace(name: space)
        .background(GeometryReader { g in
            Color.clear.onAppear { viewWidth = g.size.width }.onChange(of: g.size.width) { _, w in viewWidth = w }
        })
        // Fade the clipped content out completely under the badges so a badge never reads as a
        // math symbol. A mask rather than a painted gradient: whatever surface the scroller sits
        // on (page, answer card, code block) shows through unchanged.
        .mask {
            HStack(spacing: 0) {
                if hidesLeading { MoreFade(leading: true) }
                Rectangle()
                if hidesTrailing { MoreFade(leading: false) }
            }
        }
        .overlay(alignment: .trailing) {
            if hidesTrailing { MoreChevron(systemName: "chevron.right") }
        }
        .overlay(alignment: .leading) {
            if hidesLeading { MoreChevron(systemName: "chevron.left") }
        }
    }

    private var hidesTrailing: Bool { contentWidth + minX > viewWidth + 2 }
    private var hidesLeading: Bool { minX < -2 }
}

/// Mask strip at a clipped edge: opaque toward the content, fully transparent under the badge.
private struct MoreFade: View {
    let leading: Bool

    var body: some View {
        LinearGradient(stops: [.init(color: .black, location: 0),
                               .init(color: .clear, location: 0.55),
                               .init(color: .clear, location: 1)],
                       startPoint: leading ? .trailing : .leading, endPoint: leading ? .leading : .trailing)
            .frame(width: 34)
    }
}

private struct MoreChevron: View {
    let systemName: String

    var body: some View {
        Image(systemName: systemName)
            .font(.system(size: 9, weight: .black))
            .foregroundStyle(Color.black)
            .frame(width: 17, height: 17)
            .background(Circle().fill(Color.accentColor))
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}

/// Monospaced code with indentation and line breaks preserved; long lines scroll sideways.
struct CodeBlockView: View {
    let language: String?
    let code: String
    let style: AnswerStyle
    @Binding var zoom: ZoomContent?

    static func normalized(_ code: String) -> String {
        var s = code.replacingOccurrences(of: "\t", with: "    ").replacingOccurrences(of: "\r\n", with: "\n")
        while s.hasSuffix("\n") { s.removeLast() }
        return s
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                if let language, !language.isEmpty {
                    Text(verbatim: language).font(.caption2).foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
                if style.showsCodeActions {
                    CopyButton(text: code)
                    Button { zoom = .code(language: language, code: code) } label: {
                        Image(systemName: "arrow.up.left.and.arrow.down.right")
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel("Full code")
                }
            }
            OverflowHScroll {
                Text(verbatim: Self.normalized(code))
                    .font(style.codeFont)
                    .fixedSize(horizontal: true, vertical: true)
                    .selectableText()
                    .padding(8)
            }
            .background(RoundedRectangle(cornerRadius: 6).fill(Color.gray.opacity(0.22)))
            .clipShape(RoundedRectangle(cornerRadius: 6))
        }
    }
}

struct CopyButton: View {
    let text: String
    @State private var copied = false

    var body: some View {
        #if os(iOS)
        Button {
            UIPasteboard.general.string = text
            copied = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { copied = false }
        } label: {
            Label(copied ? "Copied" : "Copy", systemImage: copied ? "checkmark" : "doc.on.doc")
                .font(.footnote)
        }
        .buttonStyle(.borderless)
        #else
        EmptyView()
        #endif
    }
}

struct FigureView: View {
    let figure: Figure
    let style: AnswerStyle
    @Binding var zoom: ZoomContent?
    @EnvironmentObject private var loader: AssetImageLoader
    @Environment(\.readingWidth) private var readingWidth

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let img = loader.figureImage(figure.asset) {
                let w = min(readingWidth, style.isWatch ? readingWidth : max(img.size.width, readingWidth * 0.8))
                Image(uiImage: img)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .frame(maxWidth: w)
                    .clipShape(RoundedRectangle(cornerRadius: style.figureCornerRadius))
                    .frame(maxWidth: .infinity, alignment: .center)
                    .accessibilityLabel(figure.alt ?? figure.caption ?? "Figure")
            } else {
                HStack(spacing: 6) {
                    Image(systemName: "photo")
                    Text(verbatim: figure.alt ?? "Figure not downloaded yet.")
                        .font(.footnote)
                }
                .foregroundStyle(.secondary)
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 6).strokeBorder(Color.gray.opacity(0.4)))
            }
            if let caption = figure.caption, !caption.isEmpty {
                Text(verbatim: caption)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .contentShape(Rectangle())
        .onTapGesture { zoom = .figure(figure) }
        .accessibilityAddTraits(.isButton)
    }
}

extension View {
    /// Text selection where the platform has it (not on watchOS).
    @ViewBuilder func selectableText() -> some View {
        #if os(iOS)
        self.textSelection(.enabled)
        #else
        self
        #endif
    }
}
