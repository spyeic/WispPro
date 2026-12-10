import Foundation

/// A question label ("1", "3(b)(ii)", "第2题(1)") split into its main question and the subpart.
///
/// Accepted grammar (whitespace around the label is ignored):
///
///     label   := main [sep] [sub {[subsep] sub}]
///     main    := digits | "第" (digits | cjknum) ["题" | "題"] | cjknum
///     sep     := one or two of  .  -  、  ．  space
///     subsep  := .  -  space
///     sub     := "(" token ")" | token [")" | "."]          ASCII or full-width parentheses
///     token   := one letter | a roman numeral i…xxxix (≤ 6 letters) | 1–2 digits
///     cjknum  := 一 … 九十九 (also 〇 零 两)
///
/// A bare digit token needs a separator before it ("1.2"), since "12" is question twelve.
/// Anything else ("Q1", "1 (see figure)", "abc") does not parse.
struct QuestionLabel: Equatable {
    /// Main question number in Arabic digits ("二" and "第二题" become "2").
    var main: String
    /// The subpart without separators, parentheses kept as printed: "(a)", "a", "(b)(ii)", "(1)".
    /// nil: the label is the main question itself.
    var sub: String?

    static func parse(_ raw: String) -> QuestionLabel? {
        var s = LabelScanner(Array(raw.trimmingCharacters(in: .whitespacesAndNewlines)))
        guard !s.atEnd, let main = s.main() else { return nil }
        s.skip(LabelScanner.mainSeparators, max: 2)
        var parts: [String] = []
        var lastWasBare = false
        while !s.atEnd {
            if !parts.isEmpty { s.skip(LabelScanner.subSeparators, max: 1) }
            let afterSeparator = s.i > 0 && LabelScanner.anySeparator.contains(s.c[s.i - 1])
            if let t = s.parenthesized() {
                parts.append("(\(t))")
                lastWasBare = false
            } else if let t = s.bare(allowDigits: afterSeparator) {
                parts.append(lastWasBare ? ".\(t)" : t)
                lastWasBare = true
            } else {
                return nil
            }
        }
        return QuestionLabel(main: main, sub: parts.isEmpty ? nil : parts.joined())
    }

    private struct LabelScanner {
        let c: [Character]
        var i = 0
        init(_ c: [Character]) { self.c = c }

        static let mainSeparators: Set<Character> = [".", "-", "、", "．", " ", "\u{3000}"]
        static let subSeparators: Set<Character> = [".", "-", " "]
        static let anySeparator = mainSeparators.union(subSeparators)
        static let open: Set<Character> = ["(", "（"]
        static let close: Set<Character> = [")", "）"]
        static let cjkDigits: [Character: Int] = ["〇": 0, "零": 0, "一": 1, "二": 2, "两": 2, "三": 3, "四": 4,
                                                  "五": 5, "六": 6, "七": 7, "八": 8, "九": 9]

        var atEnd: Bool { i >= c.count }
        var peek: Character? { atEnd ? nil : c[i] }

        mutating func skip(_ set: Set<Character>, max: Int) {
            var n = 0
            while n < max, let ch = peek, set.contains(ch) { i += 1; n += 1 }
        }

        mutating func digits(max: Int) -> String? {
            var out = ""
            while let ch = peek, ch.isASCII, ch.isNumber { out.append(ch); i += 1 }
            return out.isEmpty || out.count > max ? nil : out
        }

        mutating func main() -> String? {
            let start = i
            if peek == "第" {
                i += 1
                guard let n = digits(max: 3).map(normalized) ?? chineseNumber() else { i = start; return nil }
                if peek == "题" || peek == "題" { i += 1 }
                return n
            }
            if let ch = peek, ch.isASCII, ch.isNumber { return digits(max: 3).map(normalized) }
            return chineseNumber()
        }

        /// "07" → "7", so "07(a)" and "7(b)" fall in one group.
        private func normalized(_ d: String) -> String { String(Int(d) ?? 0) }

        /// 一 … 九十九.
        mutating func chineseNumber() -> String? {
            var run: [Character] = []
            while let ch = peek, ch == "十" || Self.cjkDigits[ch] != nil { run.append(ch); i += 1 }
            guard !run.isEmpty, run.count <= 3 else { return nil }
            if let ten = run.firstIndex(of: "十") {
                guard run.filter({ $0 == "十" }).count == 1 else { return nil }
                let before = run[..<ten], after = run[(ten + 1)...]
                guard before.count <= 1, after.count <= 1 else { return nil }
                let tens = before.first.map { Self.cjkDigits[$0] ?? 0 } ?? 1
                let ones = after.first.map { Self.cjkDigits[$0] ?? 0 } ?? 0
                guard tens > 0 else { return nil }
                return String(tens * 10 + ones)
            }
            guard run.count == 1, let n = Self.cjkDigits[run[0]], n > 0 else { return nil }
            return String(n)
        }

        /// "(b)", "（1）".
        mutating func parenthesized() -> String? {
            guard let ch = peek, Self.open.contains(ch) else { return nil }
            let start = i
            i += 1
            guard let t = token(allowDigits: true), let end = peek, Self.close.contains(end) else { i = start; return nil }
            i += 1
            return t
        }

        /// "a", "a)", "a.", "ii", "2" (digits only after a separator).
        mutating func bare(allowDigits: Bool) -> String? {
            let start = i
            guard let t = token(allowDigits: allowDigits) else { i = start; return nil }
            if let ch = peek, ch == "." || Self.close.contains(ch) { i += 1 }  // "a)" / "a."
            return t
        }

        mutating func token(allowDigits: Bool) -> String? {
            let start = i
            if let ch = peek, ch.isASCII, ch.isNumber {
                guard allowDigits, let d = digits(max: 2) else { i = start; return nil }
                return d
            }
            var run = ""
            while let ch = peek, ch.isASCII, ch.isLetter { run.append(ch); i += 1 }
            if run.count == 1 || Self.isRoman(run) { return run }
            i = start
            return nil
        }

        static func isRoman(_ s: String) -> Bool {
            guard (1...6).contains(s.count) else { return false }
            let lower = s.lowercased()
            guard s == lower || s == s.uppercased() else { return false }
            return romanValues.contains(lower)
        }

        /// i … xxxix: enough for any subpart list.
        static let romanValues: Set<String> = {
            let ones = ["", "i", "ii", "iii", "iv", "v", "vi", "vii", "viii", "ix"]
            let tens = ["", "x", "xx", "xxx"]
            var out = Set<String>()
            for t in tens { for o in ones where !(t + o).isEmpty { out.insert(t + o) } }
            return out
        }()
    }
}

/// One main question and the consecutive items (its subparts) under it.
struct QuestionGroup: Equatable {
    /// Main question number ("1").
    var main: String
    /// Indices into `Answer.items`, in order.
    var items: [Int]
    /// Sub label of each item, same order: "(a)". nil for an item that answers the main question itself.
    var subs: [String?]
}

enum QuestionGrouping {
    /// Groups items by main question, or nil to render them flat, exactly as before. Grouping applies
    /// only when every label parses, each main question's items are consecutive, and at least one main
    /// question has more than one subpart. Within a group only the first item may lack a sub label.
    static func groups(labels: [String?]) -> [QuestionGroup]? {
        guard labels.count > 1 else { return nil }
        var groups: [QuestionGroup] = []
        for (i, raw) in labels.enumerated() {
            guard let raw, let label = QuestionLabel.parse(raw) else { return nil }
            if let last = groups.last, last.main == label.main {
                guard label.sub != nil else { return nil }
                groups[groups.count - 1].items.append(i)
                groups[groups.count - 1].subs.append(label.sub)
            } else {
                guard !groups.contains(where: { $0.main == label.main }) else { return nil }
                groups.append(QuestionGroup(main: label.main, items: [i], subs: [label.sub]))
            }
        }
        guard groups.contains(where: { $0.subs.compactMap { $0 }.count > 1 }) else { return nil }
        return groups
    }

    static func groups(for answer: Answer) -> [QuestionGroup]? {
        groups(labels: answer.items.map(\.label))
    }
}
