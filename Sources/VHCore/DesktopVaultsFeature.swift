public import Foundation

/// Desktop-held vaults are unfinished: nothing here has run in a signed app, so the whole feature (the This Mac section
/// and its vaults, starting each vault's backing link and engine, the Finder domains, and AI apps' tools for them) stays
/// behind this one switch, off unless `defaults write sh.vaulthalla.app cloud.desktopVaults.enabled -bool YES`.
public enum DesktopVaultsFeature {
    public static let defaultsKey = "cloud.desktopVaults.enabled"
    /// The app's own preferences domain, which other Vaulthalla processes (the MCP bridge) read the switch from.
    public static let appDomain = "sh.vaulthalla.app"

    public static func isEnabled(_ defaults: UserDefaults = .standard) -> Bool { defaults.bool(forKey: defaultsKey) }

    /// The switch as the app sees it, read from another Vaulthalla process (the bridge): the app's domain, not this
    /// process's own. Off when the domain can't be read.
    public static func isEnabledForApp() -> Bool {
        guard let defaults = UserDefaults(suiteName: appDomain) else { return false }
        return isEnabled(defaults)
    }
}
