import SwiftUI
import VHCore
import VHNodes

/// "This account belongs to <server>": the mark next to a remote account's name (another server's person, kept on a
/// mirror node for attribution; it never signs in there). Nothing for a local account. In a menu item, where a
/// capsule doesn't render, use `.badge(Text(server))` with `AppModel.homeServer(of:)` instead.
///
/// It is handed the model instead of reading the environment: when a row leaves a `Table` (a filter, a deleted account), SwiftUI
/// builds its cells once more without the window's environment, and a cell that asks it for an object ends the app.
struct AccountHomePill: View {
    var home: AccountHome
    var model: AppModel
    /// The node the account is listed on; the selected node when nil.
    var nodeName: String?
    /// In a narrow place (a table column), the server's name truncates rather than the pill pushing past its cell.
    var truncates = false

    var body: some View {
        if let server = model.homeServer(of: home) {
            let here = nodeName ?? model.selectedNode?.displayName ?? "this server"
            HStack(spacing: 3) {
                Image(systemName: "server.rack")
                    .font(.system(size: 8, weight: .semibold))
                Text(server)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .font(.eyebrowText)
            .foregroundStyle(StatusTone.info.color)
            .padding(.horizontal, 6)
            .frame(height: 16)
            .background(StatusTone.info.soft, in: Capsule())
            .overlay { Capsule().strokeBorder(StatusTone.info.line, lineWidth: 1) }
            .fixedSize(horizontal: !truncates, vertical: true)
            .help(Self.help(server: server, node: here))
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Account of \(server)")
            .accessibilityHint(Self.help(server: server, node: here))
        }
    }

    static func help(server: String, node: String) -> String {
        "An account of \(server). It can't sign in on \(node)."
    }
}

extension AppModel {
    /// The home server's name for a remote account, nil for a local one (`AccountHome.serverName`, with the nodes
    /// this Mac has saved as the second source).
    func homeServer(of home: AccountHome) -> String? {
        home.serverName(savedNodes: nodes)
    }
}
