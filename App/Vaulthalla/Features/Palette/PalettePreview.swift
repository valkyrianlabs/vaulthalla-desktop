#if DEBUG
import AppKit
import VHHome

/// DEBUG only: the palette's states for the sweep (`-VHDebugPalette`, DebugSnapshot). What it lists is the PREVIEW DATA the pages show.
enum PalettePreview {
    static func open(_ typed: String, in model: AppModel) async {
        // Once the lists it keeps are there.
        try? await Task.sleep(for: .seconds(4))
        let clock = ContinuousClock()
        var source = PaletteSource(), index = PaletteIndex()
        let gathered = clock.measure { source = model.paletteSource() }
        let indexed = clock.measure { index = PaletteIndex(PaletteCatalog.entries(source)) }
        let searched = clock.measure { _ = index.search(typed) }
        // To the pixels: with the layout and the commit the run loop would do next.
        let opened = clock.measure { model.palette.open() }
        let laidOut = clock.measure { NSApp.windows.first { $0 is PalettePanel }?.contentView?.layoutSubtreeIfNeeded() }
        let committed = clock.measure { CATransaction.flush() }
        print("VHDebugPalette \(index.entries.count) entries: gathered in \(gathered), indexed in \(indexed), searched in \(searched), opened in \(opened + laidOut + committed): shown \(opened), laid out \(laidOut), committed \(committed)")
        guard typed != "." else { return move(model) }
        model.palette.typed = typed
        try? await Task.sleep(for: .milliseconds(200))
        move(model)
    }

    private static func move(_ model: AppModel) {
        for _ in 0..<UserDefaults.standard.integer(forKey: "VHDebugPaletteDown") { model.palette.move(by: 1) }
    }

    static func change(_ source: inout PaletteSource) {
        switch UserDefaults.standard.string(forKey: "VHDebugPaletteServers") {
        case "none": (source.servers, source.local, source.attention, source.cloud) = ([], nil, [], [])
        case "away":
            source.attention = []
            source.servers = source.servers.map { server in
                var away = PaletteSource.Server(id: server.id, name: server.name, host: server.host, standing: .away("Offline"))
                away.sections = server.sections
                return away
            }
        default: break
        }
    }
}
#endif
