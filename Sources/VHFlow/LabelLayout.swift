import Foundation
import simd

/// Where the words go. Every name has a few places round its node, every figure a few beside its link, and each takes
/// the one that touches nothing: no node, no other words, no bright strand. What finds no such place gives up its second
/// line, then looks a little further out. A figure then goes (it is one hover away) rather than lie on something; a name
/// never does. Points from the top left; pure, no GPU.
struct LabelLayout: Sendable {
    /// A disc nothing may be written on: a node with its rings, a badge, a mark.
    struct Disc: Sendable { var center: SIMD2<Double>, radius: Double }

    /// A strand, sampled. A bright one may not be written on; a quiet one had better not be.
    struct Path: Sendable { var id: String, points: [SIMD2<Double>], half: Double, isBright: Bool }

    enum Side: Int, Sendable, Codable, CaseIterable { case below, right, left, belowRight, belowLeft, above, aboveRight, aboveLeft }

    /// One of the places words can take.
    enum Spot: Sendable, Codable, Hashable {
        case beside(Side)
        /// The same, some points further from the node: for what finds no room next to it.
        case further(Side, Double)
        /// Along the strand (0 to 1), above or below it, and further away in points.
        case along(Double, above: Bool, away: Double)
    }

    struct Item: Sendable {
        enum Subject: Sendable { case node(Disc), strand(String) }
        var id: String
        var subject: Subject
        /// With every line, and with the first only (`nil` when there is just one).
        var size: SIMD2<Double>
        var short: SIMD2<Double>?
        /// Lower goes first and gives way last.
        var rank: Int
        /// Shown even where it touches something, there as little as can be: every name.
        var isNeeded = false
        /// Where it stood in the realm as a whole, this time or the last time the app ran: it goes back there unless something
        /// lies there now.
        var usual: Spot?
    }

    struct Place: Sendable, Codable, Hashable { var spot: Spot, isShort = false }

    struct Box: Sendable {
        var center: SIMD2<Double>, half: SIMD2<Double>

        /// How deep a disc reaches into the box; zero or less when they are apart.
        func depth(_ disc: Disc) -> Double {
            disc.radius - distance(disc.center)
        }
        func overlap(_ other: Box) -> Double {
            let over = half + other.half - abs(center - other.center)
            return over.x > 0 && over.y > 0 ? over.x * over.y : 0
        }
        func distance(_ p: SIMD2<Double>) -> Double { simd_length(simd_max(abs(p - center) - half, .zero)) }
    }

    var discs: [Disc] = []
    var paths: [Path] = []
    var size = SIMD2<Double>(1440, 900)
    /// The upper left corner the host writes in: no words of ours there.
    var corner = SIMD2<Double>.zero
    /// What the host laid over the view: words under it can't be read.
    var cover: Box?

    /// Room kept round words, and between a node's rim and its name. The first also covers the camera's drift.
    static let clear = 4.0, gap = 5.0
    /// The least room, for what found none otherwise.
    static let tight = 0.5

    // MARK: Geometry, shared with the drawing

    /// The middle of the words from the middle of their node.
    static func offset(_ side: Side, radius: Double, size: SIMD2<Double>) -> SIMD2<Double> {
        let half: SIMD2<Double> = size / 2, slant: Double = radius * 0.72 + 6
        let beside: Double = radius + gap + 2 + half.x, under: Double = radius + gap + half.y
        let x: Double = slant + half.x, y: Double = slant + half.y
        switch side {
        case .below: return SIMD2(0, under)
        case .above: return SIMD2(0, -under)
        case .right: return SIMD2(beside, 0)
        case .left: return SIMD2(-beside, 0)
        case .belowRight: return SIMD2(x, y)
        case .belowLeft: return SIMD2(-x, y)
        case .aboveRight: return SIMD2(x, -y)
        case .aboveLeft: return SIMD2(-x, -y)
        }
    }

    /// The middle of the words from the strand's point, given the strand's direction there.
    static func offset(above: Bool, away: Double, along: SIMD2<Double>, half: Double, size: SIMD2<Double>) -> SIMD2<Double> {
        var across = SIMD2(-along.y, along.x)
        across = simd_length(across) > 1e-6 ? simd_normalize(across) : [0, 1]
        if (across.y > 0 || (across.y == 0 && across.x > 0)) == above { across = -across }
        let reach: Double = abs(across.x) * size.x / 2 + abs(across.y) * size.y / 2
        return across * (half + clear + 2 + away + reach)
    }

    static func at(_ t: Double, on points: [SIMD2<Double>]) -> (point: SIMD2<Double>, along: SIMD2<Double>) {
        guard points.count > 1 else { return (points.first ?? .zero, [1, 0]) }
        let x = min(max(t, 0), 1) * Double(points.count - 1), i = min(Int(x), points.count - 2)
        return (mix(points[i], points[i + 1], t: x - Double(i)), points[i + 1] - points[i])
    }

    func box(_ item: Item, _ place: Place) -> Box? {
        let size = place.isShort ? item.short ?? item.size : item.size
        switch (item.subject, place.spot) {
        case (.node(let disc), .beside(let side)):
            return Box(center: disc.center + Self.offset(side, radius: disc.radius, size: size), half: size / 2)
        case (.node(let disc), .further(let side, let away)):
            return Box(center: disc.center + Self.offset(side, radius: disc.radius + away, size: size), half: size / 2)
        case (.strand(let id), .along(let t, let above, let away)):
            guard let path = paths.first(where: { $0.id == id }) else { return nil }
            let (point, along) = Self.at(t, on: path.points)
            return Box(center: point + Self.offset(above: above, away: away, along: along, half: path.half, size: size), half: size / 2)
        default: return nil
        }
    }

    // MARK: Choosing

    private struct Choice { var place: Place, box: Box, taste: Double, blocked: Double }

    /// What a place costs by itself: `blocked` counts what may never be, `taste` what had better not.
    private func judge(_ item: Item, _ place: Place, kept: Place?, clear: Double) -> Choice? {
        guard let box = box(item, place) else { return nil }
        let roomy = Box(center: box.center, half: box.half + clear)
        var blocked = 0.0
        var taste: Double = switch place.spot {
        case .beside(let side): [0, 9, 9, 11, 11, 13, 15, 15][side.rawValue]
        case .further(let side, let away): [0, 9, 9, 11, 11, 13, 15, 15][side.rawValue] + away
        case .along(let t, let above, let away): abs(t - 0.5) * 42 + (above ? 0 : 3) + away * 0.5
        }
        if let usual = item.usual { taste = place.spot == usual ? 0 : taste + 24 } else if let kept, kept.spot != place.spot { taste += 10 }
        for disc in discs { blocked += max(roomy.depth(disc), 0) * 4 }
        for path in paths {
            // Its own strand curves towards the words; touching the edge of its glow is no crossing.
            let isOwn = if case .strand(let id) = item.subject { id == path.id } else { false }
            let need = isOwn ? path.half : path.half + 1
            var touched = 0
            for p in path.points where (isOwn ? box : roomy).distance(p) < need { touched += 1 }
            guard touched > 0 else { continue }
            if path.isBright { blocked += 20 + Double(touched) * 4 } else { taste += 5 + Double(touched) * 2.5 }
        }
        let out = simd_max(abs(box.center - size / 2) + box.half + (clear < Self.clear ? 4 : 14) - size / 2, .zero)
        blocked += (out.x + out.y) * 3
        if corner.x > 0, corner.y > 0 {
            let over = roomy.overlap(Box(center: corner / 2, half: corner / 2))
            if over > 0 { blocked += 20 + over * 0.05 }
        }
        if let cover {
            let over = roomy.overlap(cover)
            if over > 0 { blocked += 20 + over * 0.05 }
        }
        return Choice(place: place, box: box, taste: taste, blocked: blocked)
    }

    private static let besides = Side.allCases.map(Spot.beside)
    private static let furthers = [7.0, 15, 24].flatMap { away in Side.allCases.map { Spot.further($0, away) } }
    private static let alongs: [Spot] = [0.5, 0.42, 0.58, 0.34, 0.66, 0.26, 0.74].flatMap { t in
        [true, false].flatMap { above in [0.0, 9, 20].map { .along(t, above: above, away: $0) } }
    }

    /// The place of each item that has one. `keeping` is where they are now: words move only for a reason.
    func places(for items: [Item], keeping: [String: Place] = [:]) -> [String: Place] {
        let items = items.sorted { ($0.rank, $0.id) < ($1.rank, $1.id) }
        func choices(_ item: Item, short: Bool, clear: Double = Self.clear, isLast: Bool = false) -> [Choice] {
            var spots = if case .node = item.subject { isLast ? Self.besides + Self.furthers : Self.besides } else { Self.alongs }
            if let usual = item.usual, !spots.contains(usual) { spots.append(usual) }
            return spots.compactMap { judge(item, Place(spot: $0, isShort: short), kept: keeping[item.id], clear: clear) }
        }
        var options = items.map { choices($0, short: false) }
        var chosen: [Choice?] = Array(repeating: nil, count: items.count)

        func blocked(_ choice: Choice, _ i: Int, clear: Double = Self.clear) -> Double {
            let roomy = Box(center: choice.box.center, half: choice.box.half + clear)
            var sum = choice.blocked
            for (j, other) in chosen.enumerated() where j != i {
                if let other { let over = roomy.overlap(other.box); if over > 0 { sum += 15 + over * 0.1 } }
            }
            return sum
        }
        func best(_ i: Int, clear: Double = Self.clear) -> (choice: Choice, blocked: Double)? {
            options[i].map { ($0, blocked($0, i, clear: clear)) }.min { $0.1 * 10 + $0.0.taste < $1.1 * 10 + $1.0.taste }
        }
        /// Everybody looks again, now that all the others stand, until nobody moves.
        func settle() {
            for _ in 0..<6 {
                var moved = false
                for i in items.indices where chosen[i] != nil || options[i].isEmpty == false {
                    guard !hidden.contains(i), let next = best(i)?.choice, next.place != chosen[i]?.place else { continue }
                    chosen[i] = next
                    moved = true
                }
                if !moved { return }
            }
        }
        var hidden: Set<Int> = []
        settle()
        // Whoever still lies on something gives way, the least telling first.
        for i in items.indices.reversed() {
            guard let now = chosen[i], blocked(now, i) > 0 else { continue }
            if items[i].short != nil {
                options[i] = choices(items[i], short: true)
                if let short = best(i), short.blocked == 0 { chosen[i] = short.choice; continue }
            }
            chosen[i] = nil
            hidden.insert(i)
        }
        // Room may have opened since, and close is better than gone: the most telling first, with less room round them.
        for i in items.indices where hidden.contains(i) {
            options[i] = choices(items[i], short: false, clear: Self.tight, isLast: true)
                + (items[i].short == nil ? [] : choices(items[i], short: true, clear: Self.tight, isLast: true))
            if let again = best(i, clear: Self.tight), again.blocked == 0 || items[i].isNeeded { chosen[i] = again.choice }
        }
        return Dictionary(uniqueKeysWithValues: zip(items, chosen).compactMap { item, choice in choice.map { (item.id, $0.place) } })
    }
}
