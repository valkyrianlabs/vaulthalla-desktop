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
        #expect(obsolete.nodePage(availableSections: [.overview]) == .section(.overview))
        #expect(RestorableSelection().nodePage(availableSections: [.overview]) == .allNodes)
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
