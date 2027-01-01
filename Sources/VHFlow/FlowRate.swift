import Foundation
import VHCore

/// How a figure in bytes per second becomes motion. One place, tested, so the picture can be trusted: zero gives nothing,
/// more bytes always give more and faster particles, and every activity uses the same scale.
///
/// Rates span six orders of magnitude, so the scale is a power law, not linear: ten times the bytes give about 2.8 times
/// the particles.
public enum FlowRate {
    /// Particles leaving per second at 1 MB/s.
    static let particlesPerSecondAtOneMegabyte = 5.0
    static let exponent = 0.45
    /// The most one flow emits (reached near 2.6 GB/s), and with ``travelTime(_:)`` the most it has under way.
    static let maximumParticlesPerSecond = 170.0
    /// Below this nothing is drawn: keepalives are not traffic.
    static let floor = 1.0

    /// A figure that can be drawn: negative, infinite and NaN rates count as none.
    static func clean(_ bytesPerSecond: Double) -> Double {
        bytesPerSecond.isFinite && bytesPerSecond >= floor ? bytesPerSecond : 0
    }

    /// Particles leaving the source each second.
    public static func particlesPerSecond(_ bytesPerSecond: Double) -> Double {
        let rate = clean(bytesPerSecond)
        guard rate > 0 else { return 0 }
        return min(particlesPerSecondAtOneMegabyte * pow(rate / 1_000_000, exponent), maximumParticlesPerSecond)
    }

    /// Seconds a particle takes along a link of ordinary length (1.5 in the realm's units): 6.5 for a trickle, 2.4 at a
    /// gigabyte per second. It moves at the same pace on a longer or shorter one.
    public static func travelTime(_ bytesPerSecond: Double) -> Double { 6.5 - 4.1 * intensity(bytesPerSecond) }

    /// Particles on the link at any moment. A flow that moves at all shows at least one.
    public static func particlesUnderWay(_ bytesPerSecond: Double, travelTime: Double? = nil) -> Double {
        let rate = clean(bytesPerSecond)
        return rate > 0 ? max(particlesPerSecond(rate) * (travelTime ?? Self.travelTime(rate)), 1) : 0
    }

    /// The fine particles between the comets: body for a stream, not a figure of their own, so they only ever follow it.
    static let dustPerParticle = 22.0, maximumDust = 7_000.0
    static func dustUnderWay(_ particles: Double) -> Double { min(max(particles, 0) * dustPerParticle, maximumDust) }

    /// 0 to 1 for what a link carried, on a logarithmic scale from 1 MB to 1 TB.
    static func wear(_ bytes: Double) -> Double { bytes.isFinite && bytes > 1e6 ? min(log10(bytes / 1e6) / 6, 1) : 0 }

    /// 0 to 1 on a logarithmic scale from 1 KB/s to 1 GB/s: brightness, strand width and the light in a node's core.
    public static func intensity(_ bytesPerSecond: Double) -> Double {
        let rate = clean(bytesPerSecond)
        guard rate > 0 else { return 0 }
        return min(max(log10(rate / 1_000) / 6, 0), 1)
    }

    /// Beads queued before a stall: none when nothing is known to wait, then a few more for each tenfold.
    public static func queuedBeads(waiting: Int) -> Int {
        waiting <= 0 ? 0 : min(waiting, Int((3 + 4 * log10(Double(waiting))).rounded()), 14)
    }

    static func text(_ bytesPerSecond: Double) -> String {
        ByteSize.rate(clean(bytesPerSecond))
    }
}
