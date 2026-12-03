import Foundation

/// Opt-in switch for the few tests whose whole worth is a real boundary (set VH_INTEGRATION_TESTS=1).
enum Integration {
    static let enabled = ProcessInfo.processInfo.environment["VH_INTEGRATION_TESTS"] == "1"
}
