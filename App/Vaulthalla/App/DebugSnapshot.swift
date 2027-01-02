#if DEBUG
import AppKit
import SwiftUI
import VHCore
import VHFlow
import VHContract
import VHNodes

/// DEBUG-only hooks so agents and scripts can check the UI without Screen Recording permission:
///
///     Vaulthalla.app/Contents/MacOS/Vaulthalla -VHDebugSelect 0:files -VHDebugSheet addNode \
///         -VHDebugSnapshot /tmp/shell.png
///
/// `-VHDebugSelect` takes `home`, `all`, `allKeys` (Recovery Keys across nodes) or `<node position>:<section>`, and for
/// the Overview a page or a daemon link as a third part (`1:overview:filesystem`, `1:overview:/health/filesystem#fuse`);
/// `-VHDebugBrowse <position>` unfolds that node's pages in the sidebar's list of servers, which opens nothing;
/// `-VHDebugSwitcher <text>`, in a node, opens the switcher with that typed (`.` for nothing), before any `-VHDebugKeys`, and
/// `-VHDebugSwitcherBrowse <position>` unfolds that node's pages in it. Its picture goes to `<name>.popover.png`;
/// `-VHDebugSheet` takes `addNode` or `pair:<position>`.
/// `-VHDebugPreviewData YES` serves the preview nodes from PREVIEW DATA (`PreviewTransport`); with it,
/// `-VHDebugVault <id>` selects a vault and `-VHDebugDeleteVault YES` opens its delete sheet; with `1:vaults`,
/// `-VHDebugOpenVault <id>` opens that vault of the selected node as a double click on Home's map does;
/// `-VHDebugNewVault local|s3|adopt` opens the New Vault sheet;
/// `1:email` with `-VHDebugEmail none|ses|key|resend|off|nokey` shows a server's email settings set up that way,
/// `-VHDebugEmailOlder YES` as one that takes changes in its web console only,
/// `-VHDebugEmailSheet delivery|setup|key|resend|recipients` opens a sheet there (`-VHDebugEmailSheetHeight <points>`), and
/// `-VHDebugEmailTest sent|sandbox|sender|domain` sends a test that ends that way;
/// `-VHDebugBuckets one|filling|limited|removing|stopped` sets how vault 3's buckets stand and, with `-VHDebugVault 3`,
/// opens its settings on them; `-VHDebugBucketSheet add|settings|remove|keep` then opens that sheet;
/// `-VHDebugBuckets ready|shared|moving|moveStopped|moveUnpriced|moveEnded|moved` does the same for vault 1 and its first
/// bucket (`missing` for vault 2, whose key has no backup), with
/// `-VHDebugBucketSheet first|first-form|first-credential|first-review|first-denied|first-nowhere|first-seeded|first-resume|first-end`;
/// `-VHDebugBucketGrant YES` opens what to allow on a credential's role;
/// `-VHDebugSync busy|last|failed|done` sets what `1:sync` shows (`SyncPreviewData`): several files at once, one last large
/// file with a part being retried, a round that left a file behind, or everything up to date;
/// `-VHDebugBucketsRole admin|super` shows any of these to an account that may not change buckets, or a super admin;
/// `-VHDebugServerSpace unmet|unlimited|cannot|busy|hybrid|hybridArchive` sets what of vault 3 is on the server's disk and, with
/// `-VHDebugVault 3`, opens its settings on it; with `1:files -VHDebugFilesVault 3 -VHDebugFilesSelect <name>`,
/// `-VHDebugServerSpaceSheet keep|stopKeeping|free|disk|cloud` opens that sheet for the item, and
/// `-VHDebugFilesMenu YES` writes its menu (as icons) to `<name>.menu.txt`;
/// `-VHDebugHealth quiet|one|many|inspector|older|resolved|unreachable|loading|run|cleared|failures|failure|failureOlder|vault|returned` sets
/// what the Overview's health shows (`HealthScene`); the ones about a finding open it beside the page;
/// `-VHDebugVaultPage <id>`, with `1:vaults`, opens that vault's page, `-VHDebugVaultCheck sync|storage|activity|protection|shares|cost`
/// a row of it (`finding` the finding of `-VHDebugHealth vault`), `-vaultTrendsOpen YES -VHDebugVaultTrends 24|168|720` its trends over that time, and
/// `-VHDebugVaultScene denied|part|older|new` sets who looks and at what (`VaultPagePreviewData`);
/// `-VHDebugRun <id>`, with `1:vaults -VHDebugVault 3`, opens one of the vault's recorded sync runs;
/// `1:audit` with `-VHDebugAudit full|empty|nothing|search|intact|broken|checking|denied|older|loading|failed|lost|stuck` shows a server's audit
/// trail that way (`AuditPreviewData`), and `-VHDebugAuditSelect <number>` opens an entry;
/// `-VHDebugSetupGuide <question id>|summary` opens a new server's setup guide there, `-VHDebugSetupGuideAnswered YES` with
/// the recommended answers given (`SetupGuidePreviewData`);
/// `-VHDebugVaultTrash YES`, with `-VHDebugVault <id>`, opens its settings on its trash;
/// `-VHDebugRecoveryKeys sync|restore|restore-result|restore-salvage|settings` opens a Recovery Keys sheet;
/// with `1:mirroredVaults`, `-VHDebugMirror <vault id>` opens a mirror's detail and `-VHDebugMirrorsEmpty YES` empties
/// the list; `-VHDebugMirrorAction switch|takeover|resync|reconnect|detach|copy|versions|cancel` then opens that action's
/// sheet and `-VHDebugMirrorConfirm YES` presses its button once (PREVIEW DATA only) to show the outcome.
/// `-VHDebugRelink requested|waiting|comparison|plan|confirm|applied|refused` sets the relink PREVIEW DATA answers (with
/// `reconnect` on vault 20, the Reconnect sheet at that state); `panel|approve|accept` lists relink requests on the
/// Mirrored Vaults page and opens the approve or accept dialog (`MirrorRelinkDebug`).
/// `-VHDebugMirrorSheet add|accept|decline|cancel|settings|settings-confirm|settings-refuse|discard` opens an offer,
/// held-change or link-settings dialog (`MirrorDebugSheet`).
/// `-VHDebugRegistry <nodes.json>` uses another node list, and `-VHDebugPairing <phase>` shows the pairing sheet in a
/// fixed phase without contacting the node (`DebugPairing`).
/// `-VHDebugClicks "102,171;18,569"` left-clicks those window points (from the top left, at 1x) before the capture,
/// through the app's own event queue, and prints the shell's state after each (`VHDebugState ...`): how the sidebar's
/// click behaviour is checked without Accessibility permission.
/// `-VHDebugScroll <points>` scrolls the page before the capture.
/// `-VHDebugLockScreen YES` shows the app lock's lock screen (`failed` adds a failed check's reason line) and
/// `-VHDebugSettings security` opens Settings on the Security pane (any `SettingsPane` name works): both with
/// throwaway preferences and a check that never really runs (`AppModel.makeGates`), so nothing prompts or changes.
/// `-VHDebugIdentity <mode>` (with `-VHDebugPreviewData YES`) gives Family Photos (1) and Documents (2) identity checks,
/// Family Photos unlocked and Documents locked with the S3 gateway allowed: `list` for `1:vaults` alone, `settings` with
/// `-VHDebugVault 2` opens that vault's Identity check settings, `node` the node's Identity Checks sheet, `prompt` (or
/// `cancelled`, with a dismissed prompt's notice) with `1:files -VHDebugFilesVault 2` shows the check in place of
/// the locked vault's files, and `1:s3Gateway` shows the gateway's warning for the protected vault.
/// `home` with `-VHDebugHome quiet|busy|trouble|empty|twoWays` shows Home's map of PREVIEW DATA (`HomePreviewData`);
/// `started|finished|failed|stalled|warned|alarmed|cleared|lost|found|storm` let that happen after three seconds, which
/// `-VHDebugHomeEventHold <seconds>` stops so far in, and `story` plays all of it;
/// `-VHDebugHomeSelect <id>` with that node selected (`node|northstar`), `-homePresentation list|map` one way of showing it.
/// `thisMac` with `-VHDebugThisMac full|empty|problem` shows this Mac's own vaults over PREVIEW DATA, and
/// `-VHDebugThisMacSheet new|recover|rename|key|browse|apps|rules|role|roles` opens that sheet (`DesktopVaultsModel.preview`).
/// `-VHDebugKeys "tab;down;cmd+alt+i;..."` presses those keys before the capture and prints what has the focus after each
/// (`wheel` turns the wheel over the page's table).
/// `type:<text>` types, `tofield` presses Tab until the focus is in a text field (and says after how many, or that it never got there),
/// and `cmd+k` opens the command palette;
/// `-VHDebugPalette <text>` opens the palette with that typed (`.` for nothing), `-VHDebugPaletteDown <rows>` goes down so far, and
/// `-VHDebugPaletteServers none|away` shows it without a server, or with none of them connected (`PalettePreview`). Its picture goes to
/// `<name>.palette.png`, and how long it took to gather and to search is printed.
/// `-VHDebugKeepsPage YES` keeps the page that shows for the next launch, as the app without PREVIEW DATA does.
/// `-VHDebugFrames YES` (any page, no snapshot needed) prints each live picture's frame rate to standard error.
/// The window renders itself to the PNG (and the sheet to `<name>.sheet.png`, one over it to `<name>.sheet2.png`, a
/// popover to `<name>.popover.png`), then the app exits. Glass can't be
/// captured this way, so it shows as flat gray with its content drawn on top.
enum DebugSnapshot {
    private static var started = false

    /// From the lock screen (`-VHDebugLockScreen`): the shell never appears, so the capture starts here. With
    /// `failed`, one stand-in check fails first, for the reason line.
    static func runForLockScreen(model: AppModel) {
        let defaults = UserDefaults.standard
        guard let mode = defaults.string(forKey: "VHDebugLockScreen") else { return }
        if mode == "failed" { Task { await model.lock.unlock() } }
        run(model: model)
    }

    static func run(model: AppModel, openSettings: OpenSettingsAction? = nil) {
        let defaults = UserDefaults.standard
        guard !started, let path = defaults.string(forKey: "VHDebugSnapshot") else { return }
        started = true
        let showsSettings = defaults.string(forKey: "VHDebugSettings") != nil
        if showsSettings { openSettings?() }

        if let select = defaults.string(forKey: "VHDebugSelect") {
            let parts = select.split(separator: ":").map(String.init)
            if parts.first == "home" {
                model.showHome()
            } else if parts.first == "all" {
                model.showAllNodes()
            } else if parts.first == "thisMac" {
                model.showThisMacVaults()
            } else if parts.first == "allKeys" {
                model.showAllRecoveryKeys()
            } else if let position = Int(parts[0]) {
                model.selectNode(atPosition: position)
                if parts.count > 1, let section = NodeSection(rawValue: parts[1]) { model.select(section) }
                if parts.count > 2 {
                    let target = parts[2...].joined(separator: ":")
                    if let page = HealthPage(rawValue: target) {
                        model.openHealth(page)
                    } else {
                        model.openHealth(href: target, cardID: nil, metricKey: "alertable_error_rate")
                    }
                }
            }
        }
        if let position = defaults.string(forKey: "VHDebugBrowse").flatMap({ Int($0) }), model.nodes.indices.contains(position) {
            model.navigation.browse(model.nodes[position].id)
        }
        // What the list of servers says about each, which in the app the fleet monitor asks for.
        if defaults.string(forKey: "VHDebugBrowse") != nil || defaults.string(forKey: "VHDebugSwitcher") != nil {
            for node in model.nodes { if let pulse = model.pulse(for: node) { Task { await pulse.refresh() } } }
        }
        if let vault = defaults.string(forKey: "VHDebugOpenVault").flatMap({ Int64($0) }), let node = model.selectedNodeID {
            model.open(.vault(node, vault))
        }
        if let vault = defaults.string(forKey: "VHDebugVaultPage").flatMap({ Int64($0) }), let node = model.selectedNodeID {
            model.openVaultPage(vault, on: node)
            let check = defaults.string(forKey: "VHDebugVaultCheck")
            model.vaultPage?.check = check.flatMap(VaultCheck.init)
            if check == "finding" { model.inspect("system.storage.sync_failing", on: node) }
        }
        if let sheet = defaults.string(forKey: "VHDebugSheet") {
            if sheet == "addNode" {
                model.presentAddNode()
            } else if sheet.hasPrefix("pair:"), let position = Int(sheet.dropFirst(5)), model.nodes.indices.contains(position) {
                model.presentPairing(for: model.nodes[position].id)
            }
        }

        Task {
            // `-VHDebugWindowSize 1280x1400`: resize the window first (taller than the screen is fine for a capture).
            if let size = defaults.string(forKey: "VHDebugWindowSize")?.split(separator: "x").compactMap({ Double($0) }),
               size.count == 2 {
                try? await Task.sleep(for: .milliseconds(300))
                if let window = NSApp.windows.first(where: { $0.isVisible && $0.sheetParent == nil }) {
                    window.setFrame(NSRect(origin: window.frame.origin, size: NSSize(width: size[0], height: size[1])),
                                    display: true)
                }
            }
            // `-VHDebugClicks "102,171;102,569"`: left clicks at these window points (x from the left, y from the top,
            // as in the snapshot at 1x), 0.7 s apart, before the capture. They go through the app's own event queue,
            // so lists, gestures and `NSApp.currentEvent` see them as they see the mouse; no Accessibility permission.
            if let clicks = defaults.string(forKey: "VHDebugClicks") {
                try? await Task.sleep(for: .seconds(1.5))
                // A click on a window that isn't key only makes it key, so make it key first.
                NSApp.activate(ignoringOtherApps: true)
                NSApp.windows.first(where: { $0.isVisible && $0.sheetParent == nil })?.makeKeyAndOrderFront(nil)
                try? await Task.sleep(for: .milliseconds(600))
                print("VHDebugState before clicks: active=\(NSApp.isActive) key=\(NSApp.keyWindow != nil)", state(model))
                var number = 9000
                for point in clicks.split(separator: ";") {
                    let xy = point.split(separator: ",").compactMap { Double($0) }
                    guard xy.count == 2,
                          let window = NSApp.windows.first(where: { $0.isVisible && $0.sheetParent == nil }) else { continue }
                    let height = (window.contentView?.superview ?? window.contentView)?.bounds.height ?? window.frame.height
                    let location = NSPoint(x: xy[0], y: height - xy[1])
                    number += 1
                    for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                        if let event = NSEvent.mouseEvent(
                            with: type, location: location, modifierFlags: [],
                            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                            context: nil, eventNumber: number, clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0) {
                            NSApp.postEvent(event, atStart: false)
                        }
                        try? await Task.sleep(for: .milliseconds(60))
                    }
                    try? await Task.sleep(for: .milliseconds(700))
                    print("VHDebugState after click \(point):", state(model))
                }
            }
            if defaults.string(forKey: "VHDebugSwitcher") != nil {
                try? await Task.sleep(for: .seconds(1.5))
                // A popover closes by itself in an app that isn't in front.
                NSApp.activate(ignoringOtherApps: true)
                model.openSwitcher()
            }
            if let keys = defaults.string(forKey: "VHDebugKeys") {
                try? await Task.sleep(for: .seconds(1.5))
                NSApp.activate(ignoringOtherApps: true)
                if !showsSettings { (NSApp.windows.first { $0.isVisible && $0.sheetParent == nil })?.makeKeyAndOrderFront(nil) }
                try? await Task.sleep(for: .milliseconds(600))
                print("VHDebugFocus at first:", focus())
                for key in keys.split(separator: ";").map(String.init) {
                    if key == "tofield" {
                        await tabToField()
                        continue
                    }
                    press(key)
                    try? await Task.sleep(for: .milliseconds(450))
                    print("VHDebugFocus after \(key):", focus(), state(model))
                }
            }
            // `-VHDebugHealth`: opens the finding, or lets the server go on, once the first answers are on screen.
            if let scene = HealthScene.current, let node = model.selectedNode {
                try? await Task.sleep(for: .seconds(1.5))
                switch scene {
                case .inspector, .older: model.inspect("system.fuse.error_rate_elevated", on: node.id)
                case .run:
                    model.inspect("system.fuse.error_rate_elevated", on: node.id)
                    // Its row opens the run once the events are there.
                    for _ in 1...40 where !NSApp.windows.contains(where: isPopover) { try? await Task.sleep(for: .milliseconds(200)) }
                case .cleared:
                    model.inspect("system.fuse.error_rate_elevated", on: node.id)
                    try? await Task.sleep(for: .seconds(1))
                    HealthScene.moved.withLock { $0 = true }
                    if let queries = model.liveQueries(for: node) { await queries.healthFindings(includeCatalog: true).refresh() }
                case .failures: model.inspect("system.operations.failed_recent", on: node.id)
                case .failure, .failureOlder:
                    model.inspect("system.operations.failed_recent", on: node.id)
                    try? await Task.sleep(for: .seconds(1))
                    model.openHealth(.activity, anchor: .operationQueue, code: "system.operations.failed_recent",
                                     operation: scene == .failure ? OperationReference(source: "operation", id: "8790") : HealthScene.olderFailure)
                case .returned:
                    // Gone for two seconds.
                    for isGone in [true, false] {
                        HealthScene.moved.withLock { $0 = isGone }
                        if let queries = model.liveQueries(for: node) { await HealthReading.overview(queries).refresh() }
                        if isGone { try? await Task.sleep(for: .seconds(2)) }
                    }
                case .resolved, .unreachable:
                    HealthScene.moved.withLock { $0 = true }
                    if let queries = model.liveQueries(for: node) {
                        await HealthReading.overview(queries).refresh()
                        if let vault = model.vaultPage?.vaultID {
                            await queries.query(Ws.Stats.Vault.self, .init(vaultID: vault)).refresh()
                        }
                        await queries.healthFindings(includeCatalog: true).refresh()
                    }
                default: break
                }
            }
            // `-VHDebugScroll <points>`: scrolls the page (and an inspector beside it) down that far.
            let scroll = defaults.double(forKey: "VHDebugScroll")
            if scroll > 0, let content = NSApp.windows.first(where: { $0.isVisible && $0.sheetParent == nil })?.contentView {
                try? await Task.sleep(for: .seconds(1.5))
                for view in descendants(of: content, ofType: NSScrollView.self) where !(view.documentView is NSTableView) {
                    let end = max(0, (view.documentView?.frame.height ?? 0) - view.contentView.bounds.height)
                    view.contentView.scroll(to: NSPoint(x: view.contentView.bounds.minX, y: min(scroll, end)))
                    view.reflectScrolledClipView(view.contentView)
                }
            }
            if let typed = defaults.string(forKey: "VHDebugPalette") { await PalettePreview.open(typed, in: model) }
            // `-VHDebugSnapshotDelay <seconds>`: wait longer before the capture (a sheet that runs a few steps first).
            let delay = defaults.double(forKey: "VHDebugSnapshotDelay")
            try? await Task.sleep(for: .seconds(delay > 0 ? delay : 2.5))
            if let content = NSApp.windows.first(where: { $0.isVisible && $0.sheetParent == nil })?.contentView { tellTables(in: content) }
            let url = URL(filePath: path)
            let settingsWindow = showsSettings ? NSApp.windows.first(where: {
                $0.isVisible && $0.identifier?.rawValue.localizedCaseInsensitiveContains("settings") == true
            }) ?? NSApp.keyWindow : nil
            if let window = settingsWindow
                ?? NSApp.windows.first(where: { $0.isVisible && $0.sheetParent == nil && $0.contentView != nil && !($0 is PalettePanel) }) {
                write(window, to: url)
                // A sheet over a sheet goes to `<name>.sheet2.png`.
                var above = window.attachedSheet
                var depth = 1
                while let sheet = above {
                    write(sheet, to: url.deletingPathExtension()
                        .appendingPathExtension(depth == 1 ? "sheet.png" : "sheet\(depth).png"))
                    above = sheet.attachedSheet
                    depth += 1
                }
                for popover in window.childWindows ?? [] where isPopover(popover) {
                    write(popover, to: url.deletingPathExtension().appendingPathExtension("popover.png"))
                }
                for palette in window.childWindows ?? [] where palette is PalettePanel {
                    write(palette, to: url.deletingPathExtension().appendingPathExtension("palette.png"))
                }
                if defaults.bool(forKey: "VHDebugFilesMenu"), let content = window.contentView {
                    writeMenu(of: content, to: url.deletingPathExtension().appendingPathExtension("menu.txt"))
                }
            }
            // Not `terminate`: AppKit refuses to quit while a sheet is up, and there's nothing to save.
            exit(0)
        }
    }

    /// For tools/ui/sweep.sh: how far a table or its columns reach past its edge, and how much narrower they may still get.
    private static func tellTables(in content: NSView) {
        for table in descendants(of: content, ofType: NSTableView.self) where table.headerView != nil && table.numberOfColumns > 1 {
            let past = max(table.rect(ofColumn: table.numberOfColumns - 1).maxX, table.frame.maxX) - (table.enclosingScrollView?.contentView.bounds.width ?? 0)
            let give = table.tableColumns.reduce(0) { $0 + max(0, $1.width - $1.minWidth) }
            print("VHDebugTable past=\(Int(max(0, past))) give=\(Int(give))")
        }
    }

    /// The context menu of the selected icon, one line an entry with "x" for a checked one: macOS draws an open menu itself,
    /// so no picture of it can be taken from here.
    private static func writeMenu(of content: NSView, to url: URL) {
        func lines(_ menu: NSMenu, _ indent: String) -> [String] {
            menu.update()
            return menu.items.flatMap { item in
                [indent + (item.isSeparatorItem ? "---" : (item.state == .on ? "x " : "  ") + item.title)]
                    + (item.submenu.map { lines($0, indent + "    ") } ?? [])
            }
        }
        for grid in descendants(of: content, ofType: NSCollectionView.self) {
            guard let path = grid.selectionIndexPaths.first, let item = grid.item(at: path) else { continue }
            let middle = NSPoint(x: item.view.frame.midX, y: item.view.frame.midY)
            guard let click = NSEvent.mouseEvent(
                with: .rightMouseDown, location: grid.convert(middle, to: nil), modifierFlags: [], timestamp: 0,
                windowNumber: grid.window?.windowNumber ?? 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 1
            ), let menu = grid.menu(for: click) else { continue }
            try? Data(lines(menu, "").joined(separator: "\n").utf8).write(to: url)
            return
        }
    }

    /// A key press through the app's own event queue, in the key window (a sheet, while one is up).
    private static func press(_ name: String) {
        if name.hasPrefix("type:") { return name.dropFirst(5).forEach { press($0 == " " ? "space" : String($0)) } }
        let parts = name.split(separator: "+").map(String.init)
        guard let key = parts.last, let window = NSApp.keyWindow else { return }
        if key == "wheel" {
            // The wheel over the page's table: 300 points down.
            guard let content = window.contentView,
                  let table = descendants(of: content, ofType: NSTableView.self).last(where: { $0.convert($0.bounds, to: nil).minX > 200 }),
                  let wheel = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: -300, wheel2: 0, wheel3: 0)
            else { return }
            let point = window.convertPoint(toScreen: table.convert(NSPoint(x: table.visibleRect.midX, y: table.visibleRect.minY + 20), to: nil))
            wheel.location = CGPoint(x: point.x, y: (NSScreen.screens.first?.frame.maxY ?? 0) - point.y)
            if let event = NSEvent(cgEvent: wheel) { table.scrollWheel(with: event) }
            if let clip = table.enclosingScrollView?.contentView {
                print("VHDebugWheel the table's own scroll:", Int(clip.bounds.minY + clip.contentInsets.top))
            }
            return
        }
        var flags: NSEvent.ModifierFlags = []
        for part in parts.dropLast() {
            switch part {
            case "cmd": flags.insert(.command)
            case "alt": flags.insert(.option)
            case "ctrl": flags.insert(.control)
            default: flags.insert(.shift)
            }
        }
        let named: [String: (UInt16, String)] = [
            "tab": (48, flags.contains(.shift) ? "\u{19}" : "\t"), "return": (36, "\r"), "esc": (53, "\u{1b}"), "space": (49, " "),
            "delete": (51, "\u{7f}"),
            "left": (123, "\u{F702}"), "right": (124, "\u{F703}"), "down": (125, "\u{F701}"), "up": (126, "\u{F700}"),
        ]
        let letters: [String: UInt16] = ["a": 0, "s": 1, "f": 3, "i": 34, "k": 40, "l": 37, "n": 45, "r": 15, "w": 13, ",": 43, "[": 33,
                                         "0": 29, "1": 18, "2": 19, "3": 20, "4": 21, "5": 23]
        let (code, characters) = named[key] ?? (letters[key] ?? 0, key)
        if (123...126).contains(code) { flags.formUnion([.numericPad, .function]) }
        for type in [NSEvent.EventType.keyDown, .keyUp] {
            if let event = NSEvent.keyEvent(with: type, location: .zero, modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime,
                                            windowNumber: window.windowNumber, context: nil, characters: characters,
                                            charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code) {
                NSApp.postEvent(event, atStart: false)
            }
        }
    }

    /// Tab, as often as a person would have to, until the focus is where typing goes.
    private static func tabToField() async {
        for count in 1...40 {
            press("tab")
            try? await Task.sleep(for: .milliseconds(200))
            // In a full toolbar the field is folded into a button, which opens it.
            if let button = NSApp.keyWindow?.firstResponder as? NSButton, button.accessibilityLabel() == "Search" {
                press("space")
                try? await Task.sleep(for: .milliseconds(450))
            }
            if let text = NSApp.keyWindow?.firstResponder as? NSTextView, text.isEditable {
                print("VHDebugField after \(count) tabs:", focus(), "rows=\(rows().map(String.init) ?? "none")")
                return
            }
        }
        print("VHDebugField never reached:", focus())
    }

    /// What has the keyboard: the accessibility element VoiceOver would name, else the responder, and where.
    private static func focus() -> String {
        guard let window = NSApp.keyWindow else { return "no key window" }
        let sheet = window.sheetParent == nil ? "" : "sheet "
        let element = NSApp.accessibilityFocusedUIElement as? any NSAccessibilityProtocol
        let words = [element?.accessibilityRole()?.rawValue, element?.accessibilityLabel(), element?.accessibilityTitle(),
                     (element?.accessibilityValue()).map { "=\($0)" }].compactMap(\.self).filter { !$0.isEmpty }.joined(separator: " ")
        let frame = element?.accessibilityFrame() ?? .zero
        let at = "(\(Int(frame.minX - window.frame.minX)),\(Int(window.frame.maxY - frame.maxY)) \(Int(frame.width))x\(Int(frame.height)))"
        // Where a SwiftUI control really is, which accessibility says only of its scroll view.
        let place = (window.firstResponder as? NSView).map { view in
            let frame = view.convert(view.focusRingMaskBounds.isEmpty ? view.visibleRect : view.focusRingMaskBounds, to: nil)
            return " shown=(\(Int(frame.minX)),\(Int(window.frame.height - frame.maxY)) \(Int(frame.width))x\(Int(frame.height)))"
        } ?? ""
        return "\(sheet)\(words) \(at)\(place) responder=\(window.firstResponder.map { String(describing: type(of: $0)).prefix(60) } ?? "none")"
    }

    /// Where the shell is, in one line, for a script to read.
    private static func state(_ model: AppModel) -> String {
        let position = model.selectedNodeID.flatMap { id in model.nodes.firstIndex { $0.id == id } }
        return "all=\(model.showsAllNodes) node=\(position.map(String.init) ?? "none") "
            + "browsed=\(model.navigation.browsed.flatMap { id in model.nodes.firstIndex { $0.id == id } }.map(String.init) ?? "none") "
            + "switcher=\(model.isSwitcherOpen) page=\(model.selectedSection.rawValue) rows=\(rows().map(String.init) ?? "none")"
    }

    /// How many rows or icons the page (or the sheet over it) lists, beside the sidebar.
    private static func rows() -> Int? {
        guard let content = NSApp.keyWindow?.contentView else { return nil }
        if let table = descendants(of: content, ofType: NSTableView.self).last(where: { !String(describing: type(of: $0)).contains("OutlineListView") || $0.window?.sheetParent != nil }) {
            return table.numberOfRows
        }
        return descendants(of: content, ofType: NSCollectionView.self).last.map { grid in
            (0..<grid.numberOfSections).reduce(0) { $0 + grid.numberOfItems(inSection: $1) }
        }
    }

    private static func isPopover(_ window: NSWindow) -> Bool {
        window.isVisible && String(describing: type(of: window)).contains("Popover")
    }

    private static func hostingLeaves(in view: NSView) -> [NSView] {
        let name = String(describing: type(of: view))
        if name.hasPrefix("CellHostingView") || name.hasPrefix("NSHostingView<ModifiedContent<_ViewList_View")
            || (name.contains("HostingView") && view.subviews.isEmpty) {
            return [view]
        }
        return view.subviews.filter { !$0.isHidden }.flatMap(hostingLeaves(in:))
    }

    private static func descendants<T: NSView>(of view: NSView, ofType type: T.Type) -> [T] {
        view.subviews.flatMap { subview -> [T] in
            (subview as? T).map { [$0] } ?? descendants(of: subview, ofType: type)
        }
    }

    private static func write(_ window: NSWindow, to url: URL) {
        guard let view = window.contentView?.superview ?? window.contentView, let layer = view.layer else { return }
        let scale = window.backingScaleFactor
        let size = view.bounds.size
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: Int(size.width * scale), pixelsHigh: Int(size.height * scale),
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ), let context = NSGraphicsContext(bitmapImageRep: rep) else { return }
        rep.size = size
        let cg = context.cgContext
        cg.scaleBy(x: scale, y: scale)
        FlowCapture.freeze(in: view)
        layer.render(in: cg)
        // Glass doesn't survive CALayer rendering (it comes out white), and vibrant text on it renders black. Stand in
        // a mid-gray fill so that text stays legible, then draw what sits on the glass.
        for glass in descendants(of: view, ofType: NSGlassEffectView.self) {
            guard let content = glass.contentView else { continue }
            cg.saveGState()
            cg.setFillColor(NSColor(white: 0.5, alpha: 1).cgColor)
            cg.fill(glass.convert(glass.bounds, to: view))
            cg.restoreGState()
            // Draw each SwiftUI-hosted leaf (list cells, headers, toolbar items) where it sits.
            for leaf in hostingLeaves(in: content) {
                guard let leafLayer = leaf.layer else { continue }
                let rect = leaf.convert(leaf.bounds, to: view)
                cg.saveGState()
                cg.translateBy(x: rect.minX, y: rect.maxY)
                cg.scaleBy(x: 1, y: -1)
                leafLayer.render(in: cg)
                cg.restoreGState()
            }
        }
        try? rep.representation(using: .png, properties: [:])?.write(to: url)
    }
}

// Health pages (`1:overview:<page>`, a page being runtime, filesystem, storage, database or activity):
// `-VHDebugHealth restored` is a server restored from a backup older than its buckets, which its Storage page asks about;
// `-VHDebugTrendGap YES` leaves two hours and a half out of every recorded series, before the server started again;
// `-VHDebugTrendHours 24|168|720` is how far back a health page's trends go, and `-VHDebugCrosshair 0.4` points at that part of them.
#endif
