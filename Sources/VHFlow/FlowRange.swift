import Foundation

/// How the realm uses a display that goes above SDR white. Only light that stands for something goes there: the heads of
/// particles and the hearts of nodes. Names, rings and the canvas keep their place below white, and with no headroom
/// every pixel is what it is on an SDR display.
enum FlowRange {
    /// The brightest a highlight gets, in SDR whites. More would dazzle beside a page of text.
    static let brightest = 3.0

    /// The top of the tone curve for the headroom a display reports now (1 when it has none).
    static func top(_ headroom: Double) -> Double { headroom.isFinite ? min(max(headroom, 1), brightest) : 1 }

    /// How much brighter heads and hearts are made for that top: 1 without headroom.
    static func glow(_ top: Double) -> Double { 1 + 0.9 * log2(max(top, 1)) }

    /// Whether a view should ask for headroom at all: it costs power, so not in Low Power Mode or on a hot Mac.
    static func isWanted(potential: Double, lowPowerMode: Bool, isHot: Bool) -> Bool { potential > 1.05 && !lowPowerMode && !isHot }

    /// The shader's tone curve on one channel (`finish`), here so its shape is tested: straight up to the knee, then a
    /// shoulder that starts at the same slope and never passes `top`.
    static func shown(_ value: Double, top: Double) -> Double {
        let knee = 0.55
        return value <= knee ? value : knee + (top - knee) * (1 - exp(-(value - knee) / (top - knee)))
    }
}
