import Foundation
public import VHCore

/// The command palette's search: forgiving, over anything with a name, and the same rules as the web console's
/// (`web/src/components/shell/palette/search.ts`), with two more: what was chosen lately comes first among equals, and letters
/// that are merely somewhere in the name count only while nothing better is found.
///
/// Built once for what the app holds; a search then only reads what was prepared, so it is done long before the next frame.
public struct PaletteIndex: Sendable {
    /// Something that was found, and which characters of its title the typed letters are.
    public struct Hit: Sendable, Hashable, Identifiable {
        public var entry: PaletteEntry
        public var points: Double
        public var marks: [Range<Int>]
        public var id: String { entry.id }
    }

    /// What was found of one kind. The kind with the best hit comes first.
    public struct Section: Sendable, Hashable, Identifiable {
        public var heading: PaletteEntry.Heading
        public var hits: [Hit]
        public var id: PaletteEntry.Heading { heading }
    }

    private struct Row: Sendable {
        var entry: PaletteEntry
        var title: PaletteText
        /// What is said beside the title, and the words it is found by besides.
        var beside: PaletteText
        /// Weight, recency and whether it is of the server on screen.
        var lift: Double
        var mask: UInt64
    }

    private let rows: [Row]
    private let recents: PaletteRecents
    private let here: PaletteHere

    public init(_ entries: [PaletteEntry] = [], recents: PaletteRecents = PaletteRecents(), here: PaletteHere = PaletteHere()) {
        self.recents = recents
        self.here = here
        rows = entries.map { entry in
            let title = PaletteText(entry.title)
            let beside = PaletteText([entry.detail, entry.place, entry.words].compactMap(\.self).joined(separator: " "))
            return Row(entry: entry, title: title, beside: beside,
                       lift: entry.weight + (entry.id == here.place ? 0 : recents.lift(of: entry.id)) + (entry.node != nil && entry.node == here.node ? 6 : 0),
                       mask: title.mask | beside.mask)
        }
    }

    public var entries: [PaletteEntry] { rows.map(\.entry) }
    public var isEmpty: Bool { rows.isEmpty }

    // MARK: Typed

    /// What was found, each kind together, the kind with the best hit first. Weak hits don't stand beside strong ones.
    public func search(_ typed: String, most: Int = 6) -> [Section] {
        let tokens = typed.split(whereSeparator: \.isWhitespace).map { PaletteText(String($0)) }
        guard !tokens.isEmpty else { return idle() }
        let whole = PaletteText(tokens.map(\.string).joined(separator: " "))
        var found: [(order: Int, hit: Hit, isLoose: Bool)] = []
        for (order, row) in rows.enumerated() {
            guard let match = Self.match(row, tokens, whole) else { continue }
            found.append((order, Hit(entry: row.entry, points: match.points, marks: match.marks), match.isLoose))
        }
        if found.contains(where: { !$0.isLoose }) { found.removeAll(where: \.isLoose) }
        found.sort { $0.hit.points != $1.hit.points ? $0.hit.points > $1.hit.points : $0.order < $1.order }
        let best = found.first?.hit.points ?? 0
        var sections: [Section] = []
        for hit in found.map(\.hit) where hit.points >= best * 0.2 {
            let heading = PaletteEntry.Heading.kind(hit.entry.kind)
            if let at = sections.firstIndex(where: { $0.heading == heading }) {
                if sections[at].hits.count < most { sections[at].hits.append(hit) }
            } else {
                sections.append(Section(heading: heading, hits: [hit]))
            }
        }
        return sections
    }

    /// Every word that was typed has to be somewhere; the title counts most.
    private static func match(_ row: Row, _ tokens: [PaletteText], _ whole: PaletteText) -> (points: Double, marks: [Range<Int>], isLoose: Bool)? {
        var points = 0.0, marks: [Range<Int>] = [], isLoose = false
        for token in tokens {
            // A letter that is nowhere in it can only be a slip of the finger, and there is at most one of those.
            let missing = token.mask & ~row.mask
            guard missing == 0 || token.canSlip(missing) else { return nil }
            let inside = row.title.place(of: token)
            let beside = row.beside.nearness(of: token)
            let isGuess = beside <= PaletteText.guess
            // What is really written beside it says more than a guess at its title.
            if let inside, inside.points >= beside, !inside.isLoose || isGuess {
                points += inside.points
                marks += inside.marks
                if inside.isLoose { isLoose = true }
            } else if beside > 0 {
                points += beside
                if isGuess { isLoose = true }
            } else {
                return nil
            }
        }
        points /= Double(tokens.count)
        if row.title.letters == whole.letters { points += 80 } else if tokens.count > 1, row.title.letters.starts(with: whole.letters) { points += 40 }
        return (points + row.lift - Double(min(row.title.count, 60)) / 10, merged(marks), isLoose)
    }

    private static func merged(_ marks: [Range<Int>]) -> [Range<Int>] {
        marks.sorted { $0.lowerBound < $1.lowerBound }.reduce(into: []) { out, mark in
            if let last = out.last, mark.lowerBound <= last.upperBound {
                out[out.count - 1] = last.lowerBound..<max(last.upperBound, mark.upperBound)
            } else {
                out.append(mark)
            }
        }
    }

    // MARK: Nothing typed

    /// Before anything is typed: what needs attention now, where the person was, what can be done here and where to go.
    public func idle() -> [Section] {
        func section(_ heading: PaletteEntry.Heading, _ entries: some Sequence<PaletteEntry>, most: Int) -> Section? {
            let hits = entries.prefix(most).map { Hit(entry: $0, points: 0, marks: []) }
            return hits.isEmpty ? nil : Section(heading: heading, hits: hits)
        }
        let all = rows.map(\.entry)
        let byID = Dictionary(all.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let places = Array(recents.ids.filter { $0 != here.place }.compactMap { byID[$0] }.filter(\.isPlace).prefix(5))
        // Each once: a row is known by its entry.
        let shown = Set(places.map(\.id))
        // Of the server on screen; on Home and the like, of the first that has any.
        let node = here.node ?? all.lazy.filter { $0.kind == .page }.compactMap(\.node).first
        return [
            section(.attention, all.filter(\.needsAttention), most: 4),
            section(.recent, places, most: 5),
            section(.kind(.action), rows.filter { $0.entry.kind == .action && ($0.entry.node == nil || $0.entry.node == node) }
                .enumerated().sorted { ($1.element.lift, $0.offset) < ($0.element.lift, $1.offset) }.map(\.element.entry), most: 5),
            section(.kind(.page), all.filter { $0.kind == .page && $0.id != here.place && !shown.contains($0.id) && ($0.node == nil || $0.node == node) }, most: 12),
        ].compactMap(\.self)
    }
}

/// A text prepared for the search: a folded letter for each of its characters, so a place in it is a place in the text.
struct PaletteText: Sendable {
    let string: String
    let letters: [UInt32]
    /// Whether a word starts there.
    let starts: [Bool]
    /// The Latin letters and digits in it, a bit each (and one for everything else): what has none of a token's letters is
    /// passed over without a look.
    let mask: UInt64
    private let words: [Range<Int>]

    var count: Int { letters.count }

    init(_ string: String) {
        self.string = string
        var letters: [UInt32] = [], starts: [Bool] = [], mask: UInt64 = 0, words: [Range<Int>] = [], begun = 0
        letters.reserveCapacity(string.utf8.count)
        starts.reserveCapacity(string.utf8.count)
        var inWord = false
        for character in string {
            let (letter, isWord) = Self.fold(character)
            if isWord, !inWord { begun = letters.count }
            if inWord, !isWord { words.append(begun..<letters.count) }
            letters.append(letter)
            starts.append(!inWord)
            inWord = isWord
            mask |= Self.bit(letter)
        }
        if inWord { words.append(begun..<letters.count) }
        (self.letters, self.starts, self.mask, self.words) = (letters, starts, mask, words)
    }

    /// Whether letters found nowhere can be one slip of the finger: one letter, typed once.
    func canSlip(_ missing: UInt64) -> Bool {
        count >= 4 && missing.nonzeroBitCount == 1 && letters.count { Self.bit($0) == missing } == 1
    }

    private static func bit(_ letter: UInt32) -> UInt64 {
        switch letter {
        case 97...122: 1 << UInt64(letter - 97)
        case 48...57: 1 << UInt64(letter - 48 + 26)
        // Places and punctuation hold nothing back, other scripts share a bit.
        case ..<128: 0
        default: 1 << 40
        }
    }

    /// Without its case and its accents.
    private static func fold(_ character: Character) -> (UInt32, Bool) {
        if let ascii = character.asciiValue {
            let lower = ascii >= 65 && ascii <= 90 ? ascii + 32 : ascii
            return (UInt32(lower), (97...122).contains(lower) || (48...57).contains(lower))
        }
        let plain = String(character).folding(options: [.diacriticInsensitive, .caseInsensitive, .widthInsensitive], locale: nil)
        return (plain.unicodeScalars.first?.value ?? 0, character.isLetter || character.isNumber)
    }

    struct Place {
        var points: Double
        var marks: [Range<Int>]
        /// The letters are all there in order, or all but one: a guess, for when nothing better is found.
        var isLoose = false
    }

    /// Where `token` is in this title and how good a place that is.
    func place(of token: PaletteText) -> Place? {
        let size = token.count
        if let found = find(token.letters) {
            if found.isWord { return Place(points: found.at == 0 ? 120 : 100, marks: [found.at..<found.at + size]) }
            if size > 1 { return Place(points: 55, marks: [found.at..<found.at + size]) }
        }
        guard size > 1 else { return nil }
        if let spread = initials(token.letters) { return Place(points: 45, marks: spread.map { $0..<$0 + 1 }) }
        if size >= 4, let near = words.first(where: { isNearly($0, token.letters) }) { return Place(points: 40, marks: [near], isLoose: true) }
        if size >= 3, let loose = scattered(token.letters) { return Place(points: 25, marks: loose.map { $0..<$0 + 1 }, isLoose: true) }
        return nil
    }

    /// What a typo is worth beside a title.
    static let guess = 8.0
    /// The same as ``place(of:)`` for what stands beside a title.
    func nearness(of token: PaletteText) -> Double {
        if let found = find(token.letters) {
            if found.isWord { return 30 }
            if token.count > 2 { return 12 }
        }
        return token.count >= 4 && words.contains { isNearly($0, token.letters) } ? Self.guess : 0
    }

    /// At the start of a word if there is such a place, else the first.
    private func find(_ token: [UInt32]) -> (at: Int, isWord: Bool)? {
        guard let first = token.first, token.count <= letters.count else { return nil }
        var any: Int?
        outer: for at in 0...(letters.count - token.count) where letters[at] == first {
            for i in 1..<max(token.count, 1) where letters[at + i] != token[i] { continue outer }
            if starts[at] { return (at, true) }
            if any == nil { any = at }
        }
        return any.map { ($0, false) }
    }

    /// The letters in their order, each at the start of a word or right after the one before: "sgw" finds "S3 gateway".
    private func initials(_ token: [UInt32]) -> [Int]? {
        func walk(_ i: Int, _ from: Int) -> [Int]? {
            if i == token.count { return [] }
            guard from < letters.count else { return nil }
            for at in from..<letters.count where letters[at] == token[i] && (starts[at] || (i > 0 && at == from)) {
                if let rest = walk(i + 1, at + 1) { return [at] + rest }
            }
            return nil
        }
        return walk(0, 0)
    }

    /// The letters in their order, wherever they are, from the start of a word on: "dcmnts" finds "Documents".
    private func scattered(_ token: [UInt32]) -> [Int]? {
        start: for begin in letters.indices where starts[begin] && letters[begin] == token[0] {
            var out = [begin], at = begin + 1
            for letter in token.dropFirst() {
                while at < letters.count, letters[at] != letter { at += 1 }
                guard at < letters.count else { continue start }
                out.append(at)
                at += 1
            }
            return out
        }
        return nil
    }

    /// One slip of the finger: a letter too many, too few, wrong, or two swapped.
    private func isNearly(_ word: Range<Int>, _ token: [UInt32]) -> Bool {
        let begin = word.lowerBound, size = token.count
        var a = 0
        while a < min(word.count, size), letters[begin + a] == token[a] { a += 1 }
        for length in [size, size + 1, size - 1] where length <= word.count {
            let same = min(a, length)
            var z = 0
            while z < min(length, size) - same, letters[begin + length - 1 - z] == token[size - 1 - z] { z += 1 }
            let left = length - same - z, right = size - same - z
            if left <= 1, right <= 1 { return true }
            if left == 2, right == 2, letters[begin + same] == token[same + 1], letters[begin + same + 1] == token[same] { return true }
        }
        return false
    }
}

/// Where the window is: its server and its place.
public struct PaletteHere: Sendable, Hashable {
    public var node: NodeID?
    public var place: String?

    public init(node: NodeID? = nil, place: String? = nil) {
        (self.node, self.place) = (node, place)
    }
}

/// What was chosen and visited lately, the newest first: ids only, never a name. What the viewer may no longer see isn't
/// found among the entries any more, so it doesn't show.
public struct PaletteRecents: Sendable, Hashable {
    public static let most = 24
    public private(set) var ids: [String]

    public init(_ ids: [String] = []) { self.ids = Array(ids.prefix(Self.most)) }

    public mutating func note(_ id: String) {
        ids = Array(([id] + ids.filter { $0 != id }).prefix(Self.most))
    }

    /// Puts it before others that match as well: the newest by more than one step of a match, the oldest by next to nothing.
    func lift(of id: String) -> Double {
        ids.firstIndex(of: id).map { 25 * Double(Self.most - $0) / Double(Self.most) } ?? 0
    }
}
