import Foundation
import Testing
import VHCore

/// The servers' rows in the sidebar, which of them the app works on, and the switcher's list.
@Suite struct ServerNavigationTests {
    private let a = NodeID(rawValue: "a"), b = NodeID(rawValue: "b"), c = NodeID(rawValue: "c")
    private var all: [NodeID] { [a, b, c] }

    private func rows(_ navigation: ServerNavigation) -> [ServerRow] { navigation.rows(all) { _ in NodeSection.allCases } }

    // MARK: Current and browsed

    /// Worth: the whole point. Unfolding a server used to select it, so menus, requests and the page went to one nobody chose.
    @Test func lookingAtAServersPagesChangesNothingElse() {
        let navigation = ServerNavigation()
        navigation.enter(a, section: .vaults)
        navigation.leave()
        let before = navigation.selection
        navigation.browse(b)
        #expect(navigation.browsed == b)
        #expect(navigation.current == a)
        #expect(navigation.entered == nil)
        #expect(navigation.selection == before)
        // Nor does it count as having been there.
        navigation.browse(b, false)
        navigation.enter(b)
        #expect(navigation.section == .overview)
    }

    @Test func oneServerIsLookedAtAtATime() {
        let navigation = ServerNavigation()
        navigation.browse(a)
        navigation.browse(b)
        #expect(rows(navigation) == [.server(a), .server(b), .page(b, .overview), .page(b, .files), .page(b, .vaults), .more(b), .server(c)])
        // Folding one that is folded already leaves the other alone.
        navigation.browse(a, false)
        #expect(navigation.browsed == b)
        navigation.browse(b, false)
        #expect(rows(navigation) == [.server(a), .server(b), .server(c)])
    }

    /// Entering folds the others away and shows all it has; coming back finds the list as it was left.
    @Test func enteringAServerLeavesOnlyItAndItsPages() {
        let navigation = ServerNavigation()
        navigation.browse(c)
        navigation.enter(b)
        #expect(rows(navigation) == [.server(b)] + NodeSection.allCases.map { .page(b, $0) })
        navigation.leave()
        #expect(navigation.current == b)
        #expect(rows(navigation).contains(.more(c)))
        #expect(rows(navigation).filter(\.isServer) == [.server(a), .server(b), .server(c)])
    }

    @Test func whatAServerLacksIsNotOffered() {
        let navigation = ServerNavigation()
        navigation.browse(a)
        #expect(navigation.rows([a]) { _ in [.overview, .files] } == [.server(a), .page(a, .overview), .page(a, .files)])
        #expect(navigation.rows([a]) { _ in [.overview, .audit] } == [.server(a), .page(a, .overview), .more(a)])
    }

    // MARK: Where choices land

    @Test func aNamedPageWinsAndANameReturnsToWhereItWas() {
        let navigation = ServerNavigation()
        navigation.enter(a, section: .devices)
        navigation.enter(b)
        // Not the page the other server was on.
        #expect((navigation.entered, navigation.section) == (b, .overview))
        navigation.enter(b, section: .files)
        navigation.enter(a)
        #expect((navigation.entered, navigation.section) == (a, .devices))
        navigation.enter(b, section: .syncConflicts)
        #expect(navigation.section == .syncConflicts)
    }

    @Test func aWindowIsRestoredToTheServerItWasOn() throws {
        let saved = try #require(RestorableSelection(rawValue: #"{"allNodes":false,"node":"b","section":"cost"}"#))
        let navigation = ServerNavigation()
        #expect(navigation.restore(saved, among: all))
        #expect((navigation.entered, navigation.section) == (b, .cost))
        #expect(navigation.selection == saved)
        // Nothing moves in: the window was there.
        #expect(navigation.arrival == nil)
    }

    @Test func aWindowSavedElsewhereKeepsItsCurrentServer() {
        let navigation = ServerNavigation()
        #expect(!navigation.restore(.init(allNodes: true, node: "b", section: .cost), among: all))
        #expect(navigation.current == b)
        #expect(navigation.entered == nil)
        #expect(!navigation.restore(.init(allNodes: false, node: "gone", section: .cost), among: all))
        #expect(navigation.current == nil)
    }

    /// Worth: what is only looked at must not be written into the window's saved state.
    @Test func whatIsLookedAtIsNotSaved() {
        let navigation = ServerNavigation()
        navigation.enter(a)
        navigation.leave()
        navigation.browse(c)
        #expect(navigation.selection.node == "a")
        #expect(!navigation.selection.rawValue.contains("\"c\""))
    }

    /// Worth: removing a server used to open its neighbour, a server nobody chose.
    @Test func noServerTakesTheRemovedOnesPlace() {
        let navigation = ServerNavigation()
        navigation.enter(b, section: .vaults)
        navigation.browse(c)
        #expect(!navigation.keep(only: [a, b]))
        #expect(navigation.browsed == nil)
        #expect(navigation.entered == b)
        #expect(navigation.keep(only: [a]))
        #expect(navigation.current == nil)
        #expect(navigation.entered == nil)
        // Paired anew, it starts at its Overview.
        navigation.enter(b)
        #expect(navigation.section == .overview)
    }

    // MARK: How a page arrives

    @Test func aPageArrivesFromItsServersSideOfTheList() {
        let navigation = ServerNavigation(), now = Date(timeIntervalSince1970: 1_800_000_000)
        navigation.enter(b, order: all, now: now)
        #expect(navigation.arrival?.server == b)
        #expect((navigation.arrival?.isSwitch, navigation.arrival?.side) == (false, 1))
        navigation.enter(c, order: all, now: now)
        #expect((navigation.arrival?.isSwitch, navigation.arrival?.side) == (true, 1))
        navigation.enter(a, order: all, now: now)
        #expect(navigation.arrival?.side == -1)
        #expect(navigation.arrival?.isUnderWay(now: now + 0.1) == true)
        #expect(navigation.arrival?.isUnderWay(now: now + 1) == false)
        // Another page of the same server is no arrival.
        navigation.enter(a, section: .files, order: all, now: now + 5)
        #expect(navigation.arrival?.at == now)
    }

    // MARK: Keys

    @Test func theArrowKeysWalkTheListAndOpenNothing() {
        let navigation = ServerNavigation()
        navigation.browse(a)
        for row in rows(navigation) { #expect(!navigation.opensOnArrival(row)) }
        #expect(navigation.step(.right, at: .server(b)) == .browse(b, true))
        #expect(navigation.step(.left, at: .server(a)) == .browse(a, false))
        #expect(navigation.step(.left, at: .server(b)) == nil)
        #expect(navigation.step(.left, at: .page(a, .files)) == .stand(.server(a)))
        #expect(navigation.step(.go, at: .server(b)) == .enter(b, nil))
        #expect(navigation.step(.go, at: .page(a, .files)) == .enter(a, .files))
        #expect(navigation.step(.go, at: .more(a)) == .enter(a, nil))
    }

    @Test func insideAServerTheKeysWalkItsPagesAndOpenTheSwitcher() {
        let navigation = ServerNavigation()
        navigation.browse(a)
        navigation.enter(a)
        #expect(navigation.opensOnArrival(.page(a, .files)))
        #expect(!navigation.opensOnArrival(.server(a)))
        #expect(navigation.step(.go, at: .server(a)) == .openSwitcher)
        #expect(navigation.step(.right, at: .server(a)) == .openSwitcher)
        #expect(navigation.step(.left, at: .page(a, .files)) == .stand(.server(a)))
        #expect(navigation.step(.go, at: .page(a, .files)) == nil)
    }

    // MARK: Reordering

    @Test func aMoveCountsServersAndNotThePagesBetweenThem() throws {
        let navigation = ServerNavigation()
        navigation.browse(a)
        let rows = rows(navigation)
        // a, its four rows, b, c: c to the top, then b below c.
        let top = try #require(ServerRow.move(from: [6], to: 0, in: rows))
        #expect((top.from, top.to) == ([2], 0))
        let last = try #require(ServerRow.move(from: [5], to: 7, in: rows))
        #expect((last.from, last.to) == ([1], 3))
        // Dropped among a's pages: after a.
        #expect(ServerRow.move(from: [6], to: 3, in: rows)?.to == 1)
        #expect(ServerRow.move(from: [2], to: 0, in: rows) == nil)
        #expect(ServerRow.move(from: [9], to: 0, in: rows) == nil)
    }

    // MARK: The switcher

    private var servers: [ServerChoices.Server] {
        [.init(id: a, name: "Northstar", address: "north.example:36972"), .init(id: b, name: "Studio", address: "10.0.0.4:36972"),
         .init(id: c, name: "Studio", address: "attic.example:36972")]
    }

    @Test func theSwitcherOpensOnTheCurrentServer() {
        var choices = ServerChoices(servers, current: b)
        #expect(choices.chosen == .server(b))
        choices.move(by: 1)
        #expect(choices.chosen == .server(c))
        choices.move(by: 1)
        #expect(choices.chosen == .server(c))
        choices.move(by: -8)
        #expect(choices.chosen == .server(a))
        #expect(choices.step(.go) == .enter(a, nil))
    }

    /// Two servers with one name are told apart by their address.
    @Test func typingFindsNamesAndAddresses() {
        var choices = ServerChoices(servers, current: a)
        choices.typed = "studio att"
        #expect(choices.rows == [.server(c)])
        #expect(choices.chosen == .server(c))
        choices.typed = "nowhere"
        #expect(choices.rows.isEmpty)
        #expect(choices.step(.go) == nil)
        choices.typed = ""
        #expect(choices.rows == [.server(a), .server(b), .server(c)])
        #expect(choices.chosen != nil)
    }

    @Test func theSwitcherLooksAtAnotherServersPages() {
        var choices = ServerChoices(servers, current: a)
        choices.move(by: 1)
        #expect(choices.step(.right) == .browse(b, true))
        choices.move(by: 2)
        #expect(choices.chosen == .page(b, .files))
        #expect(choices.step(.go) == .enter(b, .files))
        // Folding takes the keys back to the server.
        choices.browse(b, false)
        #expect(choices.chosen == .server(b))
        #expect(choices.rows.count == 3)
    }

    /// Worth: Return pressed just as a server leaves the list opening the one that slid under it.
    @Test func aServerThatLeavesTheOpenListIsNotReplaced() {
        var choices = ServerChoices(servers, current: b)
        choices.take([servers[0], servers[2]])
        #expect(choices.chosen == nil)
        #expect(choices.step(.go) == nil)
        choices.move(by: 1)
        #expect(choices.chosen == .server(a))
    }
}
