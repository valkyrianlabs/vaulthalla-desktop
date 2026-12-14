/// The Files info sidebar's size: dragged by the person within `widthRange`, and giving way to the browser when the
/// window is too narrow for both. The browser of a vault this Mac holds shows its sidebar at ``standardWidth``.
public enum FileInfoLayout {
    public static let standardWidth: Double = 280
    public static let widthRange: ClosedRange<Double> = 220...480
    /// The narrowest the browser beside the sidebar gets; below it the sidebar collapses (and comes back once the
    /// window is wide enough again, since the person's choice stays "open").
    public static let minimumBrowserWidth: Double = 440

    public static func clamped(_ width: Double) -> Double {
        guard width.isFinite else { return standardWidth }
        return min(max(width, widthRange.lowerBound), widthRange.upperBound)
    }

    /// The width the sidebar gets in a window `available` points wide: the person's width, narrowed to leave the
    /// browser its minimum, nil once even the narrowest sidebar wouldn't fit.
    public static func width(preferred: Double, available: Double) -> Double? {
        guard available.isFinite else { return nil }
        let width = min(clamped(preferred), available - minimumBrowserWidth)
        return width >= widthRange.lowerBound ? width : nil
    }

    /// The node render that fills the sidebar's preview at 2x: 512 px up to 256 pt, 1024 px above. Never the original.
    public static func previewPixels(width: Double) -> Int {
        width <= 256 ? 512 : 1024
    }
}
