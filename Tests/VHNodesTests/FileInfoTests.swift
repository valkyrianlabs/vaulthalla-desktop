import Foundation
import Testing
import VHContract
@testable import VHNodes
import VHPreview

/// The Files info sidebar: what it describes for the selection, remembered open state and width, when it gives way,
/// and the node's media probe read into facts.
@Suite struct FileInfoTests {
    static func entry(_ name: String, dir: Bool = false, size: Int64 = 0, derived: [String]? = nil,
                      created: String = "2026-01-01T00:00:00Z") -> WsModel.FsEntry {
        WsModel.FsEntry(
            id: 1, name: name, path: "/f/\(name)", absPath: "/mnt/f/\(name)", sizeBytes: size, isHidden: false,
            isSystem: false, createdAt: created, updatedAt: "2026-10-01T12:00:00Z", metadataVersion: "m1-0",
            contentVersion: dir ? nil : "\"g1-0\"",
            type: dir ? WsModel.FsEntry.TypeValue.directory : WsModel.FsEntry.TypeValue.file,
            mimeType: dir ? nil : .null,
            preview: dir ? nil : .init(kind: "native_media", renderer: "video", requires: "download", thumbnail: true,
                                       derived: derived),
            fileCount: dir ? 2 : nil, subdirectoryCount: dir ? 1 : nil)
    }

    static func items(_ entries: [WsModel.FsEntry]) -> [FileItem] {
        entries.map { FileItem(entry: $0, in: VaultPath(normalizing: "/f")) { _, dir in dir ? "Folder" : "Movie" } }
    }

    /// Worth: catches the sidebar describing the wrong thing: a stale selection (filtered away, deleted) shown as an
    /// item, several items without their count and total, or a folder's size left out of the total.
    @Test func describesNoneOneOrSeveral() throws {
        let items = Self.items([Self.entry("Clips", dir: true, size: 5_000), Self.entry("a.mov", size: 1_200),
                                Self.entry("b.mov", size: 800)])
        #expect(FileInfoSubject.of(selection: [], in: items) == .folder)
        #expect(FileInfoSubject.of(selection: ["/f/gone.mov"], in: items) == .folder)
        #expect(FileInfoSubject.of(selection: ["/f/a.mov", "/f/gone.mov"], in: items) == .item(items[1]))
        guard case .items(let summary) = FileInfoSubject.of(selection: Set(items.map(\.id)), in: items) else {
            Issue.record("three selected should summarize")
            return
        }
        #expect(summary == FileSelectionSummary(items))
        #expect((summary.count, summary.folders, summary.totalBytes) == (3, 1, 7_000))
        let facts = FileInfoFacts.selection(summary, folder: VaultPath(normalizing: "/f"), vault: "Home", node: "nas")
        #expect(facts.map(\.term) == ["Selected", "Total size", "In", "Vault", "Node"])
        #expect(facts[0].value == .text("3 items (1 folder)"))
    }

    /// Worth: catches the one-item facts losing a field the issue asks for (kind, size, dates, path, vault, node), a
    /// folder shown without its size and contents, or a date the node left empty shown as a made-up one.
    @Test func oneItemListsWhatTheNodeSent() throws {
        let file = try #require(Self.items([Self.entry("a.mov", size: 1_200)]).first)
        let facts = FileInfoFacts.item(file, vault: "Home", node: "nas")
        #expect(facts.map(\.term) == ["Kind", "Size", "Created", "Modified", "Path", "Vault", "Node"])
        #expect(facts[1].value == .bytes(1_200))
        #expect(facts[4].value == .text("/f/a.mov"))
        #expect(facts[2].value == .date(try Date("2026-01-01T00:00:00Z", strategy: .iso8601)))

        let folder = try #require(Self.items([Self.entry("Clips", dir: true, size: 5_000, created: "")]).first)
        let folderFacts = FileInfoFacts.item(folder, vault: "Home", node: "nas")
        #expect(folderFacts.map(\.term) == ["Kind", "Size", "Contains", "Modified", "Path", "Vault", "Node"])
        #expect(folderFacts[2].value == .text("3 items"))

        let root = WsModel.FsEntryBase(id: 1, name: "", path: "/", absPath: "/mnt", sizeBytes: 9, isHidden: false,
                                       isSystem: false, createdAt: "2026-01-01T00:00:00Z",
                                       updatedAt: "2026-10-01T12:00:00Z", metadataVersion: "m1-0")
        let open = FileInfoFacts.folder(root, path: .root, entries: 1, vault: "Home", node: "nas")
        #expect(open.map(\.term) == ["Kind", "Size", "Contains", "Created", "Modified", "Path", "Vault", "Node"])
        #expect(open[0].value == .text("Vault root"))
        #expect(open[2].value == .text("1 item"))
    }

    /// Worth: catches the sidebar opening on first launch, forgetting it was opened or its width on relaunch, or
    /// trusting a width edited by hand.
    @MainActor @Test func openStateAndWidthSurviveARelaunch() throws {
        let suite = "sh.vaulthalla.test.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let first = FileBrowserPreferences(defaults: defaults)
        #expect(!first.infoShown, "closed on first launch")
        #expect(first.infoWidth == FileInfoLayout.standardWidth)
        first.toggleInfo()
        first.setInfoWidth(360)

        let relaunched = FileBrowserPreferences(defaults: defaults)
        #expect(relaunched.infoShown)
        #expect(relaunched.infoWidth == 360)
        relaunched.toggleInfo()
        #expect(!FileBrowserPreferences(defaults: defaults).infoShown)

        defaults.set(5.0, forKey: FileBrowserPreferences.infoWidthKey)
        #expect(FileBrowserPreferences(defaults: defaults).infoWidth == FileInfoLayout.widthRange.lowerBound)
    }

    /// Worth: catches the sidebar squeezing the browser below its minimum instead of narrowing and then giving way,
    /// not coming back once the window is wide again, or a preview fetched at a size that blurs at 2x.
    @Test func givesWayWhenTheWindowIsNarrow() {
        let minimum = FileInfoLayout.minimumBrowserWidth
        #expect(FileInfoLayout.width(preferred: 300, available: 1200) == 300)
        #expect(FileInfoLayout.width(preferred: 300, available: minimum + 250) == 250, "narrows first")
        #expect(FileInfoLayout.width(preferred: 300, available: minimum + 219) == nil, "then gives way")
        #expect(FileInfoLayout.width(preferred: 300, available: 0) == nil, "not measured yet")
        #expect(FileInfoLayout.width(preferred: 9_000, available: 4_000) == FileInfoLayout.widthRange.upperBound)
        #expect(FileInfoLayout.previewPixels(width: 240) == 512)
        #expect(FileInfoLayout.previewPixels(width: 400) == 1024)
    }

    /// Worth: catches a phone video's resolution shown sideways, a cover-art picture read as the video track, the
    /// facts asked for files whose plan offers no probe, and durations or rates printed raw.
    @Test func readsTheNodesMediaProbe() throws {
        let probe = #"""
        {"format":"mov,mp4,m4a,3gp,3g2,mj2","format_long_name":"QuickTime / MOV","container":"mp4",
         "duration_seconds":3723.4,"bit_rate":8000000,"size":912440118,
         "streams":[{"index":0,"type":"video","codec_name":"hevc","width":1920,"height":1080,"fps":29.97,
                     "rotation":-90,"attached_pic":false},
                    {"index":1,"type":"audio","codec_name":"aac","sample_rate":48000,"channels":2,
                     "channel_layout":"stereo"}],
         "video_stream":0,"audio_stream":1,"has_poster_source":true,"browser":{}}
        """#
        let media = try #require(MediaFacts(probe: Data(probe.utf8)))
        #expect((media.width, media.height) == (1080, 1920))
        let facts = FileInfoFacts.media(media)
        #expect(facts.map(\.term) == ["Duration", "Resolution", "Video", "Audio", "Format"])
        #expect(facts.map(\.value) == [.text("1:02:03"), .text("1080 × 1920"), .text("HEVC (H.265), 29.97 fps"),
                                       .text("AAC, 48 kHz, stereo"), .text("QuickTime / MOV")])

        let song = #"""
        {"format_long_name":"MP2/3","duration_seconds":245.0,
         "streams":[{"index":0,"codec_name":"mjpeg","width":600,"height":600,"attached_pic":true},
                    {"index":1,"codec_name":"mp3","sample_rate":44100,"channels":1}],
         "video_stream":0,"audio_stream":1}
        """#
        let audio = try #require(MediaFacts(probe: Data(song.utf8)))
        #expect(FileInfoFacts.media(audio).map(\.value) == [.text("4:05"), .text("MP3, 44.1 kHz, 1 channel"),
                                                            .text("MP2/3")])
        #expect(MediaFacts(probe: Data("<html>".utf8)) == nil)

        let items = Self.items([Self.entry("a.mov", derived: ["poster-jpg", "probe-json"]), Self.entry("b.mov"),
                                Self.entry("Clips", dir: true)])
        #expect(items.map(FileInfoFacts.details) == [.media, nil, nil])
    }

    /// Worth: catches a photo's details lost to a decoding slip (a snake_case key, a field made required that a PNG
    /// never has), rows shown for fields the node didn't send, or a camera named "Canon Canon EOS R5".
    @Test func readsThePhotoDetails() throws {
        let full = #"""
        {"width":4000,"height":6000,"make":"Canon","model":"Canon EOS R5","lens":"RF24-105mm F4 L IS USM",
         "taken_at":"2026:07:04 14:05:09","iso":200,"exposure_time":0.004,"f_number":4.0,"focal_length_mm":50.0}
        """#
        let photo = try #require(PhotoFacts(document: Data(full.utf8)))
        let facts = FileInfoFacts.photo(photo)
        #expect(facts.map(\.term) == ["Dimensions", "Camera", "Lens", "Taken", "Exposure", "Aperture", "ISO",
                                       "Focal length"])
        let taken = try #require(PhotoFacts.wallClock("2026:07:04 14:05:09"))
        #expect(facts.map(\.value) == [.text("4000 × 6000"), .text("Canon EOS R5"), .text("RF24-105mm F4 L IS USM"),
                                       .wallClock(taken), .text("1/250 s"), .text("f/4"), .text("200"),
                                       .text("50 mm")])

        let png = try #require(PhotoFacts(document: Data(#"{"width":800,"height":600}"#.utf8)))
        #expect(png == PhotoFacts(width: 800, height: 600))
        #expect(FileInfoFacts.photo(png) == [FileInfoFact("Dimensions", .text("800 × 600"))])
        #expect(PhotoFacts(document: Data(#"{"make":"Canon"}"#.utf8)) == nil, "size is always sent")
        #expect(PhotoFacts(document: Data("<html>".utf8)) == nil)
    }

    /// Worth: catches exposures printed as raw seconds ("0.004 s") or bogus fractions ("1/1 s" for 0.8 s), a maker
    /// repeated or dropped, and a "taken" time moved into the Mac's time zone or hidden when it doesn't parse.
    @Test func formatsPhotoRows() throws {
        #expect(PhotoFacts.exposure(1.0 / 250) == "1/250 s")
        #expect(PhotoFacts.exposure(1.0 / 30) == "1/30 s")
        #expect(PhotoFacts.exposure(0.5) == "1/2 s")
        #expect(PhotoFacts.exposure(0.8) == "0.8 s")
        #expect(PhotoFacts.exposure(1) == "1 s")
        #expect(PhotoFacts.exposure(2) == "2 s")
        #expect(PhotoFacts.exposure(1.5) == "1.5 s")
        #expect(PhotoFacts.exposure(0) == nil)
        #expect(FileInfoFacts.photo(PhotoFacts(width: 1, height: 1, fNumber: 2.8, focalLengthMm: 4.25)).map(\.value)
                    .suffix(2) == [.text("f/2.8"), .text("4.3 mm")])

        #expect(PhotoFacts.camera(make: "Canon", model: "Canon EOS R5") == "Canon EOS R5")
        #expect(PhotoFacts.camera(make: "NIKON CORPORATION", model: "NIKON Z 6") == "NIKON Z 6")
        #expect(PhotoFacts.camera(make: "Apple", model: "iPhone 15 Pro") == "Apple iPhone 15 Pro")
        #expect(PhotoFacts.camera(make: "Sony ", model: nil) == "Sony")
        #expect(PhotoFacts.camera(make: "", model: "X100V") == "X100V")
        #expect(PhotoFacts.camera(make: nil, model: nil) == nil)

        let taken = try #require(PhotoFacts.wallClock("2026:07:04 14:05:09"))
        var gmt = Calendar(identifier: .gregorian)
        gmt.timeZone = .gmt
        let clock = gmt.dateComponents([.year, .month, .day, .hour, .minute, .second], from: taken)
        #expect([clock.year, clock.month, clock.day, clock.hour, clock.minute, clock.second] == [2026, 7, 4, 14, 5, 9])
        #expect(PhotoFacts.wallClockStyle.timeZone == .gmt, "shown as the camera wrote it, whatever the Mac's zone")
        #expect(PhotoFacts.wallClock("0000:00:00 00:00:00") == nil)
        #expect(PhotoFacts.wallClock("2026-07-04T14:05:09") == nil)
        let odd = FileInfoFacts.photo(PhotoFacts(width: 1, height: 1, takenAt: "2026:02:30 25:00:00"))
        #expect(odd.last == FileInfoFact("Taken", .text("2026:02:30 25:00:00")))
    }

    /// Worth: catches the sidebar asking a node for photo details it never offered (an older node, a format it can't
    /// read), which would cost a request per selection and show an error, or a video asked for photo details.
    @Test func asksForPhotoDetailsOnlyWhenListed() throws {
        let items = Self.items([Self.entry("a.jpg", derived: ["image-meta-json"]), Self.entry("b.jpg", derived: []),
                                Self.entry("c.jpg"), Self.entry("d.mov", derived: ["probe-json", "image-meta-json"])])
        #expect(items.map(FileInfoFacts.details) == [.photo, nil, nil, .media])
        #expect(FileDetails.photo.artifactKind == "image-meta-json")
        let facts = FileDetails.photo.facts(from: Data(#"{"width":3,"height":2}"#.utf8))
        #expect(facts == [FileInfoFact("Dimensions", .text("3 × 2"))])
    }
}
