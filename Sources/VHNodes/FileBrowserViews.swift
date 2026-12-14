public import Foundation
public import Observation
import VHPreview

/// The Files views, in Finder's order (View ▸ as Icons, as List, as Columns, as Gallery).
public enum FileViewMode: String, CaseIterable, Identifiable, Sendable {
    case icons, list, columns, gallery

    /// What Files shows until the person picks a view: icons, as Finder does.
    public static let standard: FileViewMode = .icons

    public var id: Self { self }

    public var title: String {
        switch self {
        case .icons: "Icons"
        case .list: "List"
        case .columns: "Columns"
        case .gallery: "Gallery"
        }
    }

    /// Finder's toolbar symbols.
    public var systemImage: String {
        switch self {
        case .icons: "square.grid.2x2"
        case .list: "list.bullet"
        case .columns: "rectangle.split.3x1"
        case .gallery: "squares.below.rectangle"
        }
    }
}

/// Icon view tile sizes. Pinching changes them within `range`; the trackpad taps once at the ends and when the size
/// passes the standard one, the way a snap feels in Finder.
public enum FileIconSize {
    public static let standard: Double = 84
    public static let range: ClosedRange<Double> = 40...224

    public static func clamped(_ size: Double) -> Double {
        guard size.isFinite else { return standard }
        return min(max(size, range.lowerBound), range.upperBound)
    }

    /// The size after one pinch event (`NSEvent.magnification`, a few hundredths per event).
    public static func pinched(_ size: Double, by magnification: Double) -> Double {
        clamped(size * (1 + magnification))
    }

    /// Whether going from `old` to `new` reached an end of the range or the standard size.
    public static func reachesDetent(from old: Double, to new: Double) -> Bool {
        guard new != old else { return false }
        if new == range.lowerBound || new == range.upperBound { return true }
        return (old < standard && new >= standard) || (old > standard && new <= standard)
    }

    /// The node render that fills a tile at 2x: its 256 px thumbnail up to 128 pt, the 512 px one above.
    public static func thumbnailPixels(for size: Double) -> Int {
        size <= 128 ? 256 : 512
    }
}

/// How the person likes Files to look on this Mac: the view, the icon size, the info sidebar (open or not, and its
/// width) and the gallery slideshow's interval, the same for every node and kept across launches. View preferences,
/// nothing secret, so `UserDefaults` like ``NodePreferences``.
@MainActor
@Observable
public final class FileBrowserPreferences {
    public static let viewModeKey = "files.viewMode"
    public static let iconSizeKey = "files.iconSize"
    public static let infoShownKey = "files.info.shown"
    public static let infoWidthKey = "files.info.width"
    public static let slideshowIntervalKey = "files.slideshow.interval"

    public private(set) var viewMode: FileViewMode
    public private(set) var iconSize: Double
    /// Whether the info sidebar is open: closed until the person opens it, then as they left it.
    public private(set) var infoShown: Bool
    /// The info sidebar's width as the person dragged it.
    public private(set) var infoWidth: Double
    /// The gallery slideshow's interval, one of ``FileSlideshow/intervals``.
    public private(set) var slideshowInterval: Duration

    @ObservationIgnored private let defaults: UserDefaults

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        viewMode = defaults.string(forKey: Self.viewModeKey).flatMap(FileViewMode.init(rawValue:)) ?? .standard
        let saved = defaults.double(forKey: Self.iconSizeKey)
        iconSize = saved > 0 ? FileIconSize.clamped(saved) : FileIconSize.standard
        infoShown = defaults.bool(forKey: Self.infoShownKey)
        let width = defaults.double(forKey: Self.infoWidthKey)
        infoWidth = width > 0 ? FileInfoLayout.clamped(width) : FileInfoLayout.standardWidth
        let seconds = defaults.double(forKey: Self.slideshowIntervalKey)
        slideshowInterval = FileSlideshow.offered(seconds.isFinite && seconds > 0
            ? .milliseconds(Int64((seconds * 1_000).rounded())) : FileSlideshow.standardInterval)
    }

    public func setSlideshowInterval(_ interval: Duration) {
        let interval = FileSlideshow.offered(interval)
        guard interval != slideshowInterval else { return }
        slideshowInterval = interval
        defaults.set(Double(interval.components.seconds), forKey: Self.slideshowIntervalKey)
    }

    public func setInfoShown(_ shown: Bool) {
        guard shown != infoShown else { return }
        infoShown = shown
        defaults.set(shown, forKey: Self.infoShownKey)
    }

    public func toggleInfo() {
        setInfoShown(!infoShown)
    }

    public func setInfoWidth(_ width: Double) {
        let width = FileInfoLayout.clamped(width)
        guard width != infoWidth else { return }
        infoWidth = width
        defaults.set(width, forKey: Self.infoWidthKey)
    }

    public func show(_ mode: FileViewMode) {
        guard mode != viewMode else { return }
        viewMode = mode
        defaults.set(mode.rawValue, forKey: Self.viewModeKey)
    }

    public func setIconSize(_ size: Double) {
        let size = FileIconSize.clamped(size)
        guard size != iconSize else { return }
        iconSize = size
        defaults.set(size, forKey: Self.iconSizeKey)
    }
}

/// The gallery: one file large inside the window, the folder as a filmstrip under it. Works on the shown items' ids in
/// display order, so it never depends on how a view draws them.
public enum FileGallery {
    /// The file on the stage: the first selected one in display order, else the first item.
    public static func focus(_ ids: [String], selection: Set<String>) -> Int? {
        guard !ids.isEmpty else { return nil }
        return ids.firstIndex(where: selection.contains) ?? 0
    }

    /// The selection when the gallery opens or its folder changes: kept when anything listed is selected (switching
    /// views never drops it), else the first item, since the stage always shows one.
    public static func selection(entering ids: [String], selection: Set<String>) -> Set<String> {
        guard let first = ids.first, !ids.contains(where: selection.contains) else { return selection }
        return [first]
    }

    /// One file left or right, stopping at the ends as Finder does.
    public static func step(from index: Int, by delta: Int, count: Int) -> Int {
        guard count > 0 else { return 0 }
        return min(max(index + delta, 0), count - 1)
    }

    /// The renders to ask the node for: the shown file first, then its two neighbours, never further.
    public static func prefetch(around index: Int, count: Int) -> [Int] {
        guard (0..<count).contains(index) else { return [] }
        return [index, index + 1, index - 1].filter { (0..<count).contains($0) }
    }

    /// The render size for a stage `pixels` wide on its longer side: the node's default 1024, its largest (2048) once
    /// that would be scaled up visibly. Never the original.
    public static func renderSize(stagePixels: Double) -> Int {
        stagePixels > 1280 ? 2048 : 1024
    }
}

/// A two-finger swipe across the gallery's stage: one file per gesture, however long, in the direction the content
/// moves (so it follows the person's scroll direction setting). Mostly vertical gestures move nothing.
public struct GallerySwipe: Sendable {
    /// How far (points of scrolling) a gesture travels before it moves to the next file.
    public static let distance: Double = 30

    private enum Axis: Sendable { case sideways, upright }
    private var axis: Axis?
    private var travelled = 0.0
    private var fired = false

    public init() {}

    public mutating func began() {
        axis = nil
        travelled = 0
        fired = false
    }

    /// One scroll event's content movement: +1 for the next file, -1 for the previous one, 0 for nothing yet.
    public mutating func changed(deltaX: Double, deltaY: Double) -> Int {
        if axis == nil, deltaX != 0 || deltaY != 0 {
            axis = abs(deltaX) > abs(deltaY) ? .sideways : .upright
        }
        guard axis == .sideways, !fired else { return 0 }
        travelled += deltaX
        guard abs(travelled) >= Self.distance else { return 0 }
        fired = true
        // Content moving left brings the next file in from the right.
        return travelled < 0 ? 1 : -1
    }
}

/// Column view: one column for each folder from the vault root down to the open folder, each showing the next folder
/// on the way selected, then what the open folder's selection holds (a folder's contents, or a file's preview). The
/// open folder and its selection are the browser's own, so every view shows the same place.
public struct FileColumnLayout: Equatable, Sendable {
    public struct Column: Equatable, Sendable {
        public var folder: VaultPath
        /// The entry shown selected on the way down; nil in the open folder, whose selection is the browser's.
        public var highlighted: VaultPath?

        public init(folder: VaultPath, highlighted: VaultPath?) {
            self.folder = folder
            self.highlighted = highlighted
        }
    }

    public enum Trailing: Equatable, Sendable {
        case none
        /// The selected folder's contents, one column further right.
        case folder(VaultPath)
        /// The selected file's preview.
        case file(VaultPath)
    }

    public var columns: [Column]
    public var trailing: Trailing

    /// `single`: the one selected entry and whether it is a folder; nil when none or several are selected.
    public init(path: VaultPath, single: (path: VaultPath, isDirectory: Bool)?) {
        let ancestry = path.ancestry
        columns = ancestry.indices.map { index in
            Column(folder: ancestry[index], highlighted: ancestry.indices.contains(index + 1) ? ancestry[index + 1] : nil)
        }
        if let single, single.path.parent == path, !single.path.isRoot {
            trailing = single.isDirectory ? .folder(single.path) : .file(single.path)
        } else {
            trailing = .none
        }
    }

    /// The open folder's column.
    public var openColumn: Int { columns.count - 1 }

    /// Every folder a column lists: the open folder's ancestors, the open folder, a selected folder.
    public var listedFolders: [VaultPath] {
        var folders = columns.map(\.folder)
        if case .folder(let folder) = trailing { folders.append(folder) }
        return folders
    }
}
