public import Foundation
public import VHContract

/// The Files info sidebar's size: dragged by the person within `widthRange`, and giving way to the browser when the
/// window is too narrow for both.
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

/// What the info sidebar describes, from the browser's selection alone (it never changes it).
public enum FileInfoSubject: Equatable, Sendable {
    /// Nothing selected: the folder the browser shows.
    case folder
    case item(FileItem)
    case items(FileSelectionSummary)

    /// Selected ids the folder no longer lists (deleted, filtered away) don't count.
    public static func of(selection: Set<String>, in items: [FileItem]) -> FileInfoSubject {
        guard !selection.isEmpty else { return .folder }
        var picked: [FileItem] = []
        for item in items where selection.contains(item.id) {
            picked.append(item)
            if picked.count == selection.count { break }
        }
        switch picked.count {
        case 0: return .folder
        case 1: return .item(picked[0])
        default: return .items(FileSelectionSummary(picked))
        }
    }
}

/// Several selected entries: how many, how many are folders, and their total size (a folder's size as the node lists
/// it, which counts only what the caller can see).
public struct FileSelectionSummary: Equatable, Sendable {
    public var count: Int
    public var folders: Int
    public var totalBytes: Int64

    public init(_ items: [FileItem]) {
        count = items.count
        folders = items.count { $0.isDirectory }
        totalBytes = items.reduce(0) { $0 + max(0, $1.entry.sizeBytes) }
    }
}

/// One line of the sidebar: a term and its value, formatted by the app (sizes and dates follow the Mac's locale).
public struct FileInfoFact: Equatable, Sendable {
    public enum Value: Equatable, Sendable {
        case text(String)
        case bytes(Int64)
        case date(Date)
        /// A camera's clock reading with no time zone (a photo's "taken" time), held as that reading in GMT: shown as
        /// written, never moved into the Mac's time zone (``PhotoFacts/wallClockStyle``).
        case wallClock(Date)
    }

    public var term: String
    public var value: Value

    public init(_ term: String, _ value: Value) {
        self.term = term
        self.value = value
    }
}

/// The facts the sidebar lists. Only what the node sent: a missing date or size is left out, never guessed.
public enum FileInfoFacts {
    /// One selected entry.
    public static func item(_ item: FileItem, vault: String, node: String) -> [FileInfoFact] {
        var facts = [FileInfoFact("Kind", .text(item.kind))]
        if item.isDirectory {
            facts.append(.init("Size", .bytes(max(0, item.entry.sizeBytes))))
            if let contents = contents(files: item.entry.fileCount, folders: item.entry.subdirectoryCount) {
                facts.append(.init("Contains", .text(contents)))
            }
        } else if let size = item.size {
            facts.append(.init("Size", .bytes(size)))
        }
        if item.isSymlink, let target = item.entry.target, !target.isEmpty {
            facts.append(.init("Links to", .text(target)))
        }
        facts += dates(created: item.entry.createdAt, modified: item.entry.updatedAt)
        facts.append(.init("Path", .text(item.path.rawValue)))
        facts += place(vault: vault, node: node)
        return facts
    }

    /// Nothing selected: the open folder, from the listing's own entry and its entry count.
    public static func folder(_ entry: WsModel.FsEntryBase, path: VaultPath, entries: Int, vault: String,
                              node: String) -> [FileInfoFact] {
        var facts = [
            FileInfoFact("Kind", .text(path.isRoot ? "Vault root" : "Folder")),
            FileInfoFact("Size", .bytes(max(0, entry.sizeBytes))),
            FileInfoFact("Contains", .text(items(entries))),
        ]
        facts += dates(created: entry.createdAt, modified: entry.updatedAt)
        facts.append(.init("Path", .text(path.rawValue)))
        facts += place(vault: vault, node: node)
        return facts
    }

    /// Several selected entries.
    public static func selection(_ summary: FileSelectionSummary, folder: VaultPath, vault: String,
                                 node: String) -> [FileInfoFact] {
        var selected = items(summary.count)
        if summary.folders > 0 {
            selected += summary.folders == 1 ? " (1 folder)" : " (\(summary.folders) folders)"
        }
        return [FileInfoFact("Selected", .text(selected)), FileInfoFact("Total size", .bytes(summary.totalBytes)),
                FileInfoFact("In", .text(folder.rawValue))] + place(vault: vault, node: node)
    }

    /// What the node's media probe found (video and audio files).
    public static func media(_ media: MediaFacts) -> [FileInfoFact] {
        var facts: [FileInfoFact] = []
        if let duration = media.duration { facts.append(.init("Duration", .text(MediaFacts.clock(duration)))) }
        if let width = media.width, let height = media.height {
            facts.append(.init("Resolution", .text("\(width) × \(height)")))
        }
        if let codec = media.videoCodec {
            var text = MediaFacts.codecName(codec)
            if let fps = media.frameRate { text += ", " + MediaFacts.frameRate(fps) }
            facts.append(.init("Video", .text(text)))
        }
        if let codec = media.audioCodec {
            var parts = [MediaFacts.codecName(codec)]
            if let rate = media.sampleRate, rate > 0 { parts.append(MediaFacts.kilohertz(rate)) }
            if let layout = media.channelLayout, !layout.isEmpty {
                parts.append(layout)
            } else if let channels = media.channels, channels > 0 {
                parts.append(channels == 1 ? "1 channel" : "\(channels) channels")
            }
            facts.append(.init("Audio", .text(parts.joined(separator: ", "))))
        }
        if let format = media.format, !format.isEmpty { facts.append(.init("Format", .text(format))) }
        return facts
    }

    /// What the node's photo details found (`image-meta-json`): only the fields it sent.
    public static func photo(_ photo: PhotoFacts) -> [FileInfoFact] {
        var facts: [FileInfoFact] = []
        if photo.width > 0, photo.height > 0 {
            facts.append(.init("Dimensions", .text("\(photo.width) × \(photo.height)")))
        }
        if let camera = PhotoFacts.camera(make: photo.make, model: photo.model) {
            facts.append(.init("Camera", .text(camera)))
        }
        if let lens = PhotoFacts.trimmed(photo.lens) { facts.append(.init("Lens", .text(lens))) }
        if let taken = PhotoFacts.trimmed(photo.takenAt) {
            facts.append(.init("Taken", PhotoFacts.wallClock(taken).map(FileInfoFact.Value.wallClock) ?? .text(taken)))
        }
        if let exposure = photo.exposureTime.flatMap(PhotoFacts.exposure) {
            facts.append(.init("Exposure", .text(exposure)))
        }
        if let aperture = photo.fNumber, aperture.isFinite, aperture > 0 {
            facts.append(.init("Aperture", .text("f/" + PhotoFacts.decimal(aperture))))
        }
        if let iso = photo.iso, iso > 0 { facts.append(.init("ISO", .text(String(iso)))) }
        if let focal = photo.focalLengthMm, focal.isFinite, focal > 0 {
            facts.append(.init("Focal length", .text(PhotoFacts.decimal(focal) + " mm")))
        }
        return facts
    }

    /// Which details the node can give about the file, from the derived kinds its plan lists; nil (nothing is asked)
    /// when it lists neither, as an older node never lists `image-meta-json`.
    public static func details(_ item: FileItem) -> FileDetails? {
        guard !item.isDirectory, let derived = item.plan?.derived else { return nil }
        if derived.contains(MediaFacts.artifactKind) { return .media }
        if derived.contains(PhotoFacts.artifactKind) { return .photo }
        return nil
    }

    static func items(_ count: Int) -> String {
        count == 1 ? "1 item" : "\(count.formatted()) items"
    }

    private static func contents(files: Int64?, folders: Int64?) -> String? {
        guard files != nil || folders != nil else { return nil }
        return items(Int((files ?? 0) + (folders ?? 0)))
    }

    private static func dates(created: String, modified: String) -> [FileInfoFact] {
        [("Created", created), ("Modified", modified)].compactMap { term, text in
            guard !text.isEmpty, let date = try? Date(text, strategy: .iso8601) else { return nil }
            return FileInfoFact(term, .date(date))
        }
    }

    private static func place(vault: String, node: String) -> [FileInfoFact] {
        [FileInfoFact("Vault", .text(vault)), FileInfoFact("Node", .text(node))]
    }
}

/// The details the sidebar asks the node for: a video or audio file's media probe, or a photo's details. Each is a
/// derived artifact of `/preview/derived`, a few hundred bytes of JSON.
public enum FileDetails: Equatable, Sendable {
    case media
    case photo

    /// The derived kind to ask `/preview/derived` for.
    public var artifactKind: String {
        switch self {
        case .media: MediaFacts.artifactKind
        case .photo: PhotoFacts.artifactKind
        }
    }

    /// The facts the document gives; nil when it isn't one.
    public func facts(from document: Data) -> [FileInfoFact]? {
        switch self {
        case .media: MediaFacts(probe: document).map(FileInfoFacts.media)
        case .photo: PhotoFacts(document: document).map(FileInfoFacts.photo)
        }
    }
}

/// A video or audio file as the node's media probe describes it (the `probe-json` derived artifact from
/// `/preview/derived`, written by `vaulthalla-preview-media probe`): the node reads the file, Desktop gets a few hundred
/// bytes of JSON, never the file.
public struct MediaFacts: Equatable, Sendable {
    public static let artifactKind = "probe-json"

    public var duration: Double?
    /// The container's long name ("QuickTime / MOV").
    public var format: String?
    public var videoCodec: String?
    /// The picture as shown (a rotated phone video is taller than wide).
    public var width: Int?
    public var height: Int?
    public var frameRate: Double?
    public var audioCodec: String?
    public var sampleRate: Int?
    public var channels: Int?
    public var channelLayout: String?

    public init(duration: Double? = nil, format: String? = nil, videoCodec: String? = nil, width: Int? = nil,
                height: Int? = nil, frameRate: Double? = nil, audioCodec: String? = nil, sampleRate: Int? = nil,
                channels: Int? = nil, channelLayout: String? = nil) {
        self.duration = duration
        self.format = format
        self.videoCodec = videoCodec
        self.width = width
        self.height = height
        self.frameRate = frameRate
        self.audioCodec = audioCodec
        self.sampleRate = sampleRate
        self.channels = channels
        self.channelLayout = channelLayout
    }

    private struct Probe: Decodable {
        struct Stream: Decodable {
            var index: Int
            var codec_name: String?
            var attached_pic: Bool?
            var width: Int?
            var height: Int?
            var fps: Double?
            var rotation: Double?
            var sample_rate: Int?
            var channels: Int?
            var channel_layout: String?
            var duration_seconds: Double?
        }
        var format_long_name: String?
        var duration_seconds: Double?
        var streams: [Stream]?
        var video_stream: Int?
        var audio_stream: Int?
    }

    /// Reads the probe document; nil when it isn't one.
    public init?(probe data: Data) {
        guard let probe = try? JSONDecoder().decode(Probe.self, from: data) else { return nil }
        let streams = probe.streams ?? []
        let video = probe.video_stream.flatMap { index in streams.first { $0.index == index } }
            .flatMap { $0.attached_pic == true ? nil : $0 }
        let audio = probe.audio_stream.flatMap { index in streams.first { $0.index == index } }
        self.init()
        format = probe.format_long_name
        duration = (probe.duration_seconds ?? video?.duration_seconds ?? audio?.duration_seconds).flatMap {
            $0.isFinite && $0 > 0 ? $0 : nil
        }
        if let video {
            videoCodec = video.codec_name
            if let w = video.width, let h = video.height, w > 0, h > 0 {
                let quarterTurn = abs(Int((video.rotation ?? 0).rounded())) % 180 == 90
                (width, height) = quarterTurn ? (h, w) : (w, h)
            }
            frameRate = video.fps.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
        }
        if let audio {
            audioCodec = audio.codec_name
            sampleRate = audio.sample_rate
            channels = audio.channels
            channelLayout = audio.channel_layout
        }
    }

    /// ffmpeg's codec names as people know them.
    public static func codecName(_ codec: String) -> String {
        let known = [
            "h264": "H.264", "hevc": "HEVC (H.265)", "av1": "AV1", "vp8": "VP8", "vp9": "VP9", "mpeg4": "MPEG-4",
            "mpeg2video": "MPEG-2", "prores": "ProRes", "mjpeg": "Motion JPEG", "aac": "AAC", "mp3": "MP3",
            "opus": "Opus", "vorbis": "Vorbis", "flac": "FLAC", "alac": "Apple Lossless", "ac3": "Dolby Digital",
            "eac3": "Dolby Digital Plus", "pcm_s16le": "PCM 16-bit", "pcm_s24le": "PCM 24-bit",
        ]
        return known[codec.lowercased()] ?? codec.uppercased()
    }

    /// "4:05", "1:02:03".
    public static func clock(_ seconds: Double) -> String {
        let total = Int(seconds.rounded())
        let (h, m, s) = (total / 3600, total / 60 % 60, total % 60)
        let tail = String(format: "%02d", s)
        return h > 0 ? "\(h):\(String(format: "%02d", m)):\(tail)" : "\(m):\(tail)"
    }

    /// "30 fps", "29.97 fps".
    public static func frameRate(_ fps: Double) -> String {
        let rounded = (fps * 100).rounded() / 100
        return rounded == rounded.rounded() ? "\(Int(rounded)) fps" : "\(rounded) fps"
    }

    /// "48 kHz", "44.1 kHz".
    public static func kilohertz(_ hertz: Int) -> String {
        let khz = Double(hertz) / 1000
        return khz == khz.rounded() ? "\(Int(khz)) kHz" : "\((khz * 10).rounded() / 10) kHz"
    }
}

/// A photo as the node describes it (the `image-meta-json` derived artifact from `/preview/derived`, server 1.35 on):
/// its dimensions as displayed and, when the file records them, a few camera facts. An HTTP body, not part of the ws
/// contract.
public struct PhotoFacts: Equatable, Sendable, Decodable {
    public static let artifactKind = "image-meta-json"

    /// Pixels as displayed (after the photo's orientation).
    public var width: Int
    public var height: Int
    public var make: String?
    public var model: String?
    public var lens: String?
    /// The camera's clock as written, "YYYY:MM:DD HH:MM:SS", with no time zone.
    public var takenAt: String?
    public var iso: Int?
    /// Seconds.
    public var exposureTime: Double?
    public var fNumber: Double?
    public var focalLengthMm: Double?

    enum CodingKeys: String, CodingKey {
        case width, height, make, model, lens, iso
        case takenAt = "taken_at"
        case exposureTime = "exposure_time"
        case fNumber = "f_number"
        case focalLengthMm = "focal_length_mm"
    }

    public init(width: Int, height: Int, make: String? = nil, model: String? = nil, lens: String? = nil,
                takenAt: String? = nil, iso: Int? = nil, exposureTime: Double? = nil, fNumber: Double? = nil,
                focalLengthMm: Double? = nil) {
        self.width = width
        self.height = height
        self.make = make
        self.model = model
        self.lens = lens
        self.takenAt = takenAt
        self.iso = iso
        self.exposureTime = exposureTime
        self.fNumber = fNumber
        self.focalLengthMm = focalLengthMm
    }

    /// Reads the document; nil when it isn't one.
    public init?(document data: Data) {
        guard let photo = try? JSONDecoder().decode(Self.self, from: data) else { return nil }
        self = photo
    }

    /// "Canon EOS R5" from "Canon" and "Canon EOS R5", "NIKON Z 6" from "NIKON CORPORATION" and "NIKON Z 6": the
    /// maker isn't repeated when the model already starts with it (or with its first word).
    public static func camera(make: String?, model: String?) -> String? {
        switch (trimmed(make), trimmed(model)) {
        case (let make?, let model?):
            let lowered = model.lowercased()
            let brand = make.split(separator: " ").first.map(String.init) ?? make
            let repeats = [make, brand].contains { lowered == $0.lowercased() || lowered.hasPrefix($0.lowercased() + " ") }
            return repeats ? model : "\(make) \(model)"
        case (let make?, nil): return make
        case (nil, let model?): return model
        case (nil, nil): return nil
        }
    }

    /// "1/250 s" below a second when that's a whole fraction, else "0.8 s", "2 s", "1.5 s".
    public static func exposure(_ seconds: Double) -> String? {
        guard seconds.isFinite, seconds > 0 else { return nil }
        if seconds < 1 {
            let denominator = 1 / seconds
            if abs(denominator - denominator.rounded()) <= denominator * 0.02 {
                return "1/\(Int(denominator.rounded())) s"
            }
        }
        return decimal(seconds) + " s"
    }

    /// The camera's "YYYY:MM:DD HH:MM:SS" as that clock reading in GMT (see ``wallClockStyle``); nil when it doesn't
    /// parse or names no real date.
    public static func wallClock(_ text: String) -> Date? {
        let parts = text.split(separator: " ", omittingEmptySubsequences: false)
            .flatMap { $0.split(separator: ":", omittingEmptySubsequences: false) }
        guard parts.map(\.count) == [4, 2, 2, 2, 2, 2], parts.allSatisfy({ $0.allSatisfy(\.isASCIIDigit) }) else {
            return nil
        }
        let numbers = parts.compactMap { Int($0) }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        let components = DateComponents(year: numbers[0], month: numbers[1], day: numbers[2], hour: numbers[3],
                                        minute: numbers[4], second: numbers[5])
        guard numbers.count == 6, numbers[0] > 0, components.isValidDate(in: calendar) else { return nil }
        return calendar.date(from: components)
    }

    /// Formats a ``wallClock(_:)`` reading in the Mac's locale, in GMT so the camera's clock shows as written.
    public static var wallClockStyle: Date.FormatStyle {
        Date.FormatStyle(date: .abbreviated, time: .shortened, timeZone: .gmt)
    }

    /// One decimal at most: "4", "2.8".
    static func decimal(_ value: Double) -> String {
        let tenths = (value * 10).rounded() / 10
        return tenths == tenths.rounded() ? "\(Int(tenths))" : "\(tenths)"
    }

    static func trimmed(_ text: String?) -> String? {
        guard let text = text?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
        return text
    }
}

private extension Character {
    var isASCIIDigit: Bool { isASCII && isNumber }
}
