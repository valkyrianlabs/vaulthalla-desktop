import Testing
import VHCore

@Suite struct WindowNavigationTests {
    @Test func missingNodeFallsBackToAllNodes() {
        let saved = RestorableSelection(allNodes: false, node: "removed", section: .files)
        #expect(saved.nodePage(availableSections: nil) == .allNodes)
    }

    @Test func capabilityChangesWhileSwitchingNodes() {
        let saved = RestorableSelection(allNodes: false, node: "node", section: .lockboxes)
        #expect(saved.nodePage(availableSections: [.overview, .lockboxes]) == .section(.lockboxes))
        #expect(saved.nodePage(availableSections: [.overview, .files]) == .unavailable(.lockboxes))
        #expect(saved.nodePage(availableSections: [.overview, .lockboxes]) == .section(.lockboxes))
    }

    @Test func storedSelectionsRemainCompatible() throws {
        let selected = try #require(RestorableSelection(rawValue: #"{"allNodes":false,"node":"node","section":"files"}"#))
        #expect(selected.nodePage(availableSections: [.overview, .files]) == .section(.files))
        let restored = try #require(RestorableSelection(rawValue: selected.rawValue))
        #expect(restored == selected)
        #expect(Set([selected, restored]).count == 1)
        let obsolete = try #require(RestorableSelection(rawValue: #"{"allNodes":false,"node":"node","section":"obsolete"}"#))
        #expect(obsolete.nodePage(availableSections: [.overview]) == .allNodes)
        #expect(RestorableSelection(rawValue: #"{"allNodes":false,"node":"node"}"#)?.nodePage(availableSections: [.overview]) == .section(.overview))
        #expect(RestorableSelection().nodePage(availableSections: [.overview]) == .allNodes)
    }

    /// Worth: All Nodes and Recovery Keys reopening as Home, or a window an older version saved that opens nothing.
    @Test func aPageOfNoServerIsSavedToo() throws {
        let saved = RestorableSelection(allNodes: true, node: "node", section: .files, page: "recoveryKeys")
        let restored = try #require(RestorableSelection(rawValue: saved.rawValue))
        #expect(restored == saved)
        #expect(restored.page == "recoveryKeys")
        #expect(restored != RestorableSelection(allNodes: true, node: "node", section: .files))
        #expect(restored != RestorableSelection(allNodes: true, node: "node", section: .files, page: "recoveryKeys", part: "x"))
        let older = try #require(RestorableSelection(rawValue: #"{"allNodes":true,"node":"node","section":"files"}"#))
        #expect((older.page, older.part) == (nil, nil))
    }

    /// The sidebar puts a heading where the group changes: a group that comes twice would have two.
    @Test func eachGroupOfSectionsStandsTogether() {
        let groups = NodeSection.allCases.map(\.group)
        #expect(zip(groups, groups.dropFirst()).count { $0 != $1 } == NodeSection.Group.allCases.count - 1)
        #expect(groups.first == .holdings)
    }

    // MARK: Which page a node opens to

    private func on(_ node: String, _ section: NodeSection) -> RestorableSelection {
        RestorableSelection(allNodes: false, node: node, section: section)
    }

    /// Worth: the owner's report, every node opening on the page the previous node was on (Devices).
    @Test func aNodeNotYetVisitedOpensToItsOverview() {
        var memory = NodeSectionMemory()
        memory.record(on("vps", .devices))
        #expect(memory.landing(on: "storage") == .overview)
    }

    @Test func returningToANodeOpensWhereItWasThisRun() {
        var memory = NodeSectionMemory()
        memory.record(on("vps", .devices))
        memory.record(on("storage", .overview))
        memory.record(on("storage", .vaults))
        #expect(memory.landing(on: "vps") == .devices)
        #expect(memory.landing(on: "storage") == .vaults)
        // All Nodes in between changes nothing.
        memory.record(RestorableSelection(allNodes: true, node: "vps", section: .devices))
        #expect(memory.landing(on: "vps") == .devices)
    }

    @Test func aNamedSectionWins() {
        var memory = NodeSectionMemory()
        memory.record(on("vps", .devices))
        #expect(memory.landing(on: "vps", section: .files) == .files)
        #expect(memory.landing(on: "storage", section: .syncConflicts) == .syncConflicts)
    }

    /// Worth: a relaunch losing the page the window was on, or reviving a node page the window wasn't showing.
    @Test func relaunchRestoresTheWindowsOwnSelectionOnly() throws {
        let saved = try #require(RestorableSelection(rawValue: on("vps", .devices).rawValue))
        var memory = NodeSectionMemory()
        // The window restores its saved page as a named section, and that page is then where the node was.
        #expect(memory.landing(on: "vps", section: saved.section) == .devices)
        memory.record(saved)
        #expect(memory.landing(on: "vps") == .devices)
        #expect(memory.landing(on: "storage") == .overview)
        // A window saved on All Nodes names a node, but no page of it was shown this run.
        var fresh = NodeSectionMemory()
        fresh.record(RestorableSelection(allNodes: true, node: "vps", section: .devices))
        #expect(fresh.landing(on: "vps") == .overview)
    }

    @Test func aRemovedNodeIsForgotten() {
        var memory = NodeSectionMemory()
        memory.record(on("vps", .devices))
        memory.record(on("storage", .vaults))
        memory.forget("vps")
        #expect(memory.landing(on: "vps") == .overview)
        memory.record(on("vps", .cost))
        memory.keep(only: ["vps"])
        #expect(memory.landing(on: "storage") == .overview)
        #expect(memory.landing(on: "vps") == .cost)
    }

    /// A remembered page the node stopped offering resolves like any selected page: no new state.
    @Test func aRememberedSectionTheNodeNoLongerOffersIsUnavailable() {
        var memory = NodeSectionMemory()
        memory.record(on("vps", .lockboxes))
        let reopened = on("vps", memory.landing(on: "vps"))
        #expect(reopened.nodePage(availableSections: [.overview, .files]) == .unavailable(.lockboxes))
    }

    @Test func explicitlyReturningToVaultListKeepsItOpen() {
        #expect(VaultBrowserStart.chooser.suggestedVault(remembered: 7, openable: [7]) == nil)
        #expect(VaultBrowserStart.chooser.suggestedVault(remembered: 7, openable: [7, 8]) == nil)
        #expect(VaultBrowserStart.automatic.suggestedVault(remembered: 7, openable: [7, 8]) == 7)
        #expect(VaultBrowserStart.automatic.suggestedVault(remembered: 7, openable: [8]) == 8)
        #expect(VaultBrowserStart.automatic.suggestedVault(remembered: 7, openable: [8, 9]) == nil)
    }

    @Test func filesVaultPickerNamesTheChooserAndAVaultOpenedByID() {
        #expect(filesVaultTitle(vaultID: nil, name: nil) == "Choose a Vault")
        #expect(filesVaultTitle(vaultID: 42, name: nil) == "Vault #42")
        #expect(filesVaultTitle(vaultID: 42, name: "Studio Archive") == "Studio Archive")
    }
}
