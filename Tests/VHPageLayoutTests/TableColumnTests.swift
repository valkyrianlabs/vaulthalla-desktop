import CoreGraphics
import Testing
@testable import VHPageLayout

/// The room a page's table has in a window this wide: beside the sidebar, its own margin, and the page's scroll bar where the page
/// is what scrolls.
private func room(_ window: CGFloat, _ table: (some TableColumnSet).Type) -> CGFloat { window - 260 - (table.scrollsRows ? 0 : 17) }

@Suite struct TableColumnTests {
    private func columns<Column: TableColumnSet>(_ table: Column.Type, _ window: CGFloat, without: Set<Column> = []) -> Set<Column> {
        let all = Set(Column.allCases).subtracting(without)
        let shown = Column.shown(in: room(window, table), of: all)
        #expect(Column.leastWidth(of: shown) <= room(window, table), "\(table) is cut off at \(window)")
        return all.subtracting(shown)
    }

    /// Worth: a table that hangs out of the smallest window again, by a column added or widened.
    @Test func everyTableFitsTheSmallestWindow() {
        #expect(columns(ShareColumn.self, 980) == [.created, .lastAccess, .expires])
        #expect(columns(CredentialColumn.self, 980) == [.region, .signIn])
        #expect(columns(VaultColumn.self, 980) == [.created, .owner, .storage])
        #expect(columns(MirrorColumn.self, 980) == [.server, .role, .confirmed])
        #expect(columns(UserColumn.self, 980) == [.created, .email])
        #expect(columns(DeviceColumn.self, 980, without: [.owner]) == [.deviceID, .appVersion])
        #expect(columns(DeviceColumn.self, 980) == [.deviceID, .appVersion, .lastIP])
    }

    /// Worth: a column missing where there is room for it.
    @Test func aLargeWindowShowsEveryColumn() {
        #expect(columns(ShareColumn.self, 1600).isEmpty)
        #expect(columns(CredentialColumn.self, 1600).isEmpty)
        #expect(columns(VaultColumn.self, 1600).isEmpty)
        #expect(columns(MirrorColumn.self, 1600).isEmpty)
        #expect(columns(UserColumn.self, 1600).isEmpty)
        #expect(columns(DeviceColumn.self, 1600).isEmpty)
    }

    /// Worth: in between, more goes than has to, or what matters more goes first.
    @Test func columnsGoOneByOne() {
        #expect(columns(VaultColumn.self, 1100) == [.created])
        #expect(columns(UserColumn.self, 1100) == [.created])
        #expect(columns(CredentialColumn.self, 1100) == [.region])
    }

    /// Worth: a table cut off beside its inspector, which opens beside it from 940 points on.
    @Test func tablesFitBesideTheirInspector() {
        #expect(ShareColumn.leastWidth(of: ShareColumn.shown(in: 600)) <= 600)
        #expect(VaultColumn.leastWidth(of: VaultColumn.shown(in: 600)) <= 600)
        #expect(UserColumn.leastWidth(of: UserColumn.shown(in: 600)) <= 600)
    }
}

@Suite struct InspectorRuleTests {
    private var rule = InspectorRule()

    private mutating func select(_ shown: Bool, had: Bool = true, keys: Bool, covers: Bool = true) -> Bool {
        rule.selected(isShown: shown, hadSubject: had, hasSubject: true, byKeys: keys, covers: covers)
    }

    /// Worth: arrow-down in a small window covering half the table with the details of each row it passes.
    @Test mutating func walkingOpensNothingOverTheTable() {
        #expect(!select(true, had: false, keys: true))
        #expect(!select(false, keys: true))
        #expect(InspectorRule.opensByKey(isShown: false, hasSubject: true, covers: true))
        rule.shown()
        // Opened by Return: they follow the keys from here on.
        #expect(select(true, keys: true))
    }

    @Test mutating func aClickOpensThem() {
        #expect(select(true, had: false, keys: false))
        rule.close()
        #expect(!select(false, keys: true))
        #expect(select(false, keys: false))
    }

    /// Worth: today's behaviour where both fit: the details follow the selection, and Return is the table's own key.
    @Test mutating func besideTheTableTheyFollow() {
        #expect(select(true, had: false, keys: true, covers: false))
        #expect(!InspectorRule.opensByKey(isShown: false, hasSubject: true, covers: false))
        #expect(!InspectorRule.opensByKey(isShown: true, hasSubject: true, covers: true))
    }

    /// Worth: details put away for good coming back with a click.
    @Test mutating func putAwayStaysAway() {
        #expect(!select(false, keys: true))
        #expect(!select(false, keys: false))
        let shown = rule.madeRoom(isShown: false)
        #expect(!shown)
    }

    @Test mutating func aWiderWindowShowsWhatTheKeysHeldBack() {
        _ = select(true, had: false, keys: true)
        let shown = rule.madeRoom(isShown: false)
        #expect(shown)
    }
}
