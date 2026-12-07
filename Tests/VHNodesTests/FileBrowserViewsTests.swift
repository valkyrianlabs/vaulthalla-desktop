import Foundation
import Testing
@testable import VHNodes

/// The Files views: the remembered choice, the gallery's stage and prefetch, and the column path.
@Suite struct FileBrowserViewsTests {
    /// Worth: catches the switcher losing Finder's order or a renamed case silently resetting everyone's saved view.
    @Test func viewsKeepFindersOrderAndStoredNames() {
        #expect(FileViewMode.allCases == [.icons, .list, .columns, .gallery])
        #expect(FileViewMode.allCases.map(\.rawValue) == ["icons", "list", "columns", "gallery"])
        #expect(FileViewMode.standard == .icons)
    }

    /// Worth: catches Files forgetting the chosen view or icon size on relaunch, starting on anything but icons, or
    /// trusting an out-of-range size written by hand.
    @MainActor @Test func viewChoiceAndIconSizeSurviveARelaunch() throws {
        let suite = "sh.vaulthalla.test.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let first = FileBrowserPreferences(defaults: defaults)
        #expect(first.viewMode == .icons)
        #expect(first.iconSize == FileIconSize.standard)
        first.show(.gallery)
        first.setIconSize(150)

        let relaunched = FileBrowserPreferences(defaults: defaults)
        #expect(relaunched.viewMode == .gallery)
        #expect(relaunched.iconSize == 150)

        defaults.set("cover-flow", forKey: FileBrowserPreferences.viewModeKey)
        defaults.set(9_000.0, forKey: FileBrowserPreferences.iconSizeKey)
        let edited = FileBrowserPreferences(defaults: defaults)
        #expect(edited.viewMode == .icons)
        #expect(edited.iconSize == FileIconSize.range.upperBound)
    }

    /// Worth: catches pinching past the limits, a tap on every event at an end instead of once, and tiles fetched at
    /// the small thumbnail size when they're drawn large.
    @Test func pinchStaysInRangeAndTapsOnceAtDetents() {
        var size = FileIconSize.standard
        var taps = 0
        for _ in 0..<80 {
            let next = FileIconSize.pinched(size, by: 0.05)
            if FileIconSize.reachesDetent(from: size, to: next) { taps += 1 }
            size = next
        }
        #expect(size == FileIconSize.range.upperBound)
        #expect(taps == 1, "the upper end taps once")
        for _ in 0..<80 {
            let next = FileIconSize.pinched(size, by: -0.05)
            if FileIconSize.reachesDetent(from: size, to: next) { taps += 1 }
            size = next
        }
        #expect(size == FileIconSize.range.lowerBound)
        #expect(taps == 3, "passing the standard size and reaching the lower end tap once each")
        #expect(FileIconSize.thumbnailPixels(for: FileIconSize.standard) == 256)
        #expect(FileIconSize.thumbnailPixels(for: 200) == 512)
        #expect(FileIconSize.clamped(.nan) == FileIconSize.standard)
    }

    /// Worth: catches switching to the gallery dropping the person's selection, or opening on an empty stage.
    @Test func galleryKeepsTheSelectionAndAlwaysShowsAFile() {
        let ids = ["/a", "/b", "/c", "/d"]
        #expect(FileGallery.selection(entering: ids, selection: ["/c", "/a"]) == ["/c", "/a"])
        #expect(FileGallery.focus(ids, selection: ["/c", "/a"]) == 0, "the first selected in display order")
        #expect(FileGallery.selection(entering: ids, selection: []) == ["/a"])
        #expect(FileGallery.selection(entering: ids, selection: ["/gone"]) == ["/a"])
        #expect(FileGallery.focus(ids, selection: ["/gone"]) == 0)
        #expect(FileGallery.selection(entering: [], selection: ["/gone"]) == ["/gone"])
        #expect(FileGallery.focus([], selection: []) == nil)
        #expect(FileGallery.step(from: 3, by: 1, count: 4) == 3, "no wrapping past the last file")
        #expect(FileGallery.step(from: 0, by: -1, count: 4) == 0)
    }

    /// Worth: catches the gallery asking the node for renders beyond the shown file's neighbours (a folder of photos
    /// rendered at 1024 px each), or for the original instead of a render size the node serves.
    @Test func galleryPrefetchesOnlyTheNeighbours() {
        #expect(FileGallery.prefetch(around: 5, count: 10) == [5, 6, 4])
        #expect(FileGallery.prefetch(around: 0, count: 10) == [0, 1])
        #expect(FileGallery.prefetch(around: 9, count: 10) == [9, 8])
        #expect(FileGallery.prefetch(around: 0, count: 1) == [0])
        #expect(FileGallery.prefetch(around: 3, count: 2).isEmpty)
        #expect(FileGallery.renderSize(stagePixels: 1100) == 1024)
        #expect(FileGallery.renderSize(stagePixels: 2600) == 2048)
    }

    /// Worth: catches a long or fast two-finger swipe skipping several photos, a scroll down flipping files, and the
    /// direction ignoring the person's scroll direction (content moving left shows the next file).
    @Test func gallerySwipeMovesOneFilePerGesture() {
        var swipe = GallerySwipe()
        swipe.began()
        let steps = (0..<40).map { _ in swipe.changed(deltaX: -12, deltaY: 1) }
        #expect(steps.filter { $0 != 0 } == [1])
        swipe.began()
        #expect((0..<10).map { _ in swipe.changed(deltaX: 8, deltaY: 0) }.filter { $0 != 0 } == [-1])
        swipe.began()
        #expect((0..<10).map { _ in swipe.changed(deltaX: -4, deltaY: -20) }.allSatisfy { $0 == 0 })
        swipe.began()
        #expect(swipe.changed(deltaX: -20, deltaY: 0) == 0, "a short nudge stays on the file")
    }

    /// Worth: catches the column view losing the open folder or its selection when switching from another view, or
    /// highlighting the wrong folder on the way down.
    @Test func columnsFollowThePathAndTheSelection() {
        let root = FileColumnLayout(path: .root, single: nil)
        #expect(root.columns == [.init(folder: .root, highlighted: nil)])
        #expect(root.trailing == .none)

        let path = VaultPath(normalizing: "/Photos/2026")
        let file = path.appending("IMG_1.jpg")
        let photo = FileColumnLayout(path: path, single: (file, false))
        #expect(photo.columns == [
            .init(folder: .root, highlighted: VaultPath(normalizing: "/Photos")),
            .init(folder: VaultPath(normalizing: "/Photos"), highlighted: path),
            .init(folder: path, highlighted: nil),
        ])
        #expect(photo.openColumn == 2)
        #expect(photo.trailing == .file(file))
        #expect(photo.listedFolders == [.root, VaultPath(normalizing: "/Photos"), path])

        let folder = path.appending("Trip")
        let open = FileColumnLayout(path: path, single: (folder, true))
        #expect(open.trailing == .folder(folder))
        #expect(open.listedFolders.last == folder)

        let stale = FileColumnLayout(path: path, single: (VaultPath(normalizing: "/Elsewhere/a.txt"), false))
        #expect(stale.trailing == .none, "a selection left from another folder previews nothing")
    }
}
