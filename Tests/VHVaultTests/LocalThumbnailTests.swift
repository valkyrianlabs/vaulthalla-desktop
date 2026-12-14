import CoreGraphics
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
import VHCore
import VHRecovery
import VHReplica
@testable import VHVaultEngine

// MARK: - helpers: tiny files made in memory

/// A `width` × `height` image with a horizontal gradient, as `type` (PNG by default), with `properties` (EXIF, GPS...).
func testImage(width: Int, height: Int, type: UTType = .png, properties: [CFString: Any] = [:]) -> Data {
    let space = CGColorSpace(name: CGColorSpace.sRGB)!
    let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    for x in 0 ..< width {
        context.setFillColor(CGColor(srgbRed: CGFloat(x) / CGFloat(width), green: 0.4, blue: 0.7, alpha: 1))
        context.fill(CGRect(x: x, y: 0, width: 1, height: height))
    }
    let data = NSMutableData()
    let destination = CGImageDestinationCreateWithData(data as CFMutableData, type.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(destination, context.makeImage()!, properties as CFDictionary)
    precondition(CGImageDestinationFinalize(destination))
    return data as Data
}

/// A one-page PDF of `width` × `height` points.
func testPDF(width: CGFloat, height: CGFloat) -> Data {
    let data = NSMutableData()
    var box = CGRect(x: 0, y: 0, width: width, height: height)
    let context = CGContext(consumer: CGDataConsumer(data: data as CFMutableData)!, mediaBox: &box, nil)!
    context.beginPDFPage(nil)
    context.setFillColor(CGColor(srgbRed: 0.2, green: 0.5, blue: 0.3, alpha: 1))
    context.fill(CGRect(x: 10, y: 10, width: width / 2, height: height / 2))
    context.endPDFPage()
    context.closePDF()
    return data as Data
}

/// The pixel size and properties of an encoded image.
func imageInfo(_ data: Data) -> (width: Int, height: Int, type: String, properties: [CFString: Any])? {
    guard let source = CGImageSourceCreateWithData(data as CFData, nil),
          let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
          let width = (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
          let height = (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue,
          let type = CGImageSourceGetType(source) as String? else { return nil }
    return (width, height, type, properties)
}

/// The pixel size and properties of `data`, which must be an image.
func requiredInfo(_ data: Data?) throws -> (width: Int, height: Int, type: String, properties: [CFString: Any]) {
    try #require(data.flatMap(imageInfo))
}

/// A renderer whose time limit is never waited for: its sleep never returns (a test that wants the limit to pass gives
/// one that returns at once).
func patientRenderer(_ limits: ThumbnailRenderer.Limits = .init()) -> ThumbnailRenderer {
    ThumbnailRenderer(limits: limits, sleep: { _ in
        try await withUnsafeThrowingContinuation { (_: UnsafeContinuation<Void, any Error>) in }
    })
}

func temporaryFile(_ directory: URL, _ name: String, _ data: Data) throws -> URL {
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let url = directory.appending(path: name)
    try data.write(to: url)
    return url
}

/// Desktop's own thumbnails for a Desktop-held vault (ThumbnailRenderer, DerivedSealer, ThumbnailCache, ThumbnailMaker
/// and EngineReplica.thumbnails), on tiny images and PDFs made in memory and the in-memory bucket.
///
/// Worth: catches a thumbnail kept on this Mac in the clear or under anything but the vault's own content encryption,
/// one served for another file or an older version, a decode failure or a cap surfacing as an error, the time limit not
/// holding, the wrong size served for Finder's request, and a cancelled request still answering.
@Suite struct LocalThumbnailTests {
    // MARK: rendering

    @Test func rendersTheStandardSizesWithoutTheOriginalsMetadata() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "vhthumb-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let gps: [CFString: Any] = [kCGImagePropertyGPSLatitude: 59.33, kCGImagePropertyGPSLatitudeRef: "N",
                                    kCGImagePropertyGPSLongitude: 18.06, kCGImagePropertyGPSLongitudeRef: "E"]
        let photo = try temporaryFile(directory, "photo.jpg",
                                      testImage(width: 600, height: 300, type: .jpeg, properties: [kCGImagePropertyGPSDictionary: gps]))
        #expect(imageInfo(try Data(contentsOf: photo))?.properties[kCGImagePropertyGPSDictionary] != nil)
        let images = try #require(await patientRenderer().render(photo, kind: .image))
        #expect(Set(images.keys) == [128, 256, 512])
        for (size, jpeg) in images {
            let info = try #require(imageInfo(jpeg))
            #expect(info.type == UTType.jpeg.identifier)
            #expect(info.width == size && info.height == size / 2)
            #expect(info.properties[kCGImagePropertyGPSDictionary] == nil)
        }
        // A small image is never enlarged.
        let icon = try temporaryFile(directory, "icon.png", testImage(width: 40, height: 20))
        let small = try #require(await patientRenderer().render(icon, kind: .image))
        #expect(small.values.allSatisfy { imageInfo($0).map { $0.width == 40 && $0.height == 20 } == true })
    }

    @Test func rendersAPDFsFirstPage() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "vhthumb-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let pdf = try temporaryFile(directory, "letter.pdf", testPDF(width: 100, height: 200))
        let images = try #require(await patientRenderer().render(pdf, kind: .pdf))
        let large = try requiredInfo(images[512])
        #expect(large.width == 256 && large.height == 512)
    }

    @Test func noThumbnailForAFileThatDoesntDecodeOrIsPastTheCaps() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "vhthumb-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let renderer = patientRenderer()
        #expect(await renderer.render(try temporaryFile(directory, "broken.jpg", content(5000)), kind: .image) == nil)
        #expect(await renderer.render(try temporaryFile(directory, "broken.pdf", content(5000)), kind: .pdf) == nil)
        #expect(await renderer.render(try temporaryFile(directory, "broken.mov", content(5000)), kind: .video) == nil)
        #expect(await renderer.render(directory.appending(path: "missing.png"), kind: .image) == nil)

        // More pixels declared than allowed: refused from the properties, nothing decoded.
        var limits = ThumbnailRenderer.Limits()
        limits.maxPixels = 1000
        let image = try temporaryFile(directory, "big.png", testImage(width: 600, height: 300))
        #expect(await patientRenderer(limits).render(image, kind: .image) == nil)
        limits = .init()
        limits.maxPDFPageSide = 150
        #expect(await patientRenderer(limits).render(try temporaryFile(directory, "tall.pdf", testPDF(width: 100, height: 200)),
                                                     kind: .pdf) == nil)

        #expect(!renderer.accepts(.image, size: renderer.limits.maxImageBytes + 1))
        #expect(!renderer.accepts(.pdf, size: renderer.limits.maxPDFBytes + 1))
        #expect(!renderer.accepts(.image, size: 0))
        #expect(renderer.accepts(.video, size: 40 << 30))
    }

    @Test func kindsByName() {
        #expect(ThumbnailRenderer.kind(forName: "IMG_0001.HEIC") == .image)
        #expect(ThumbnailRenderer.kind(forName: "scan.dng") == .image)  // public.camera-raw-image
        #expect(ThumbnailRenderer.kind(forName: "a.png") == .image)
        #expect(ThumbnailRenderer.kind(forName: "report.pdf") == .pdf)
        #expect(ThumbnailRenderer.kind(forName: "clip.mov") == .video)
        #expect(ThumbnailRenderer.kind(forName: "clip.mp4") == .video)
        #expect(ThumbnailRenderer.kind(forName: "song.mp3") == nil)
        #expect(ThumbnailRenderer.kind(forName: "notes.txt") == nil)
        #expect(ThumbnailRenderer.kind(forName: "Makefile") == nil)
    }

    @Test func theTimeLimitAndCancellationGiveUp() async {
        // The limit passes at once while the work is still running.
        let renderer = ThumbnailRenderer(sleep: { _ in })
        let gate = DispatchSemaphore(value: 0)
        let answer: Int? = await renderer.withinTimeLimit { gate.wait(); return 1 }
        #expect(answer == nil)
        gate.signal()
        // Work that answers first wins over a limit that never passes.
        #expect(await patientRenderer().withinTimeLimit { 7 } == 7)
        // A cancelled task gets nil without waiting for the work.
        let blocked = DispatchSemaphore(value: 0)
        let patient = patientRenderer()
        let cancelled = Task { () -> Int? in
            withUnsafeCurrentTask { $0?.cancel() }
            return await patient.withinTimeLimit { blocked.wait(); return 2 }
        }
        #expect(await cancelled.value == nil)
        blocked.signal()
    }

    // MARK: sealing

    @Test func sealsWithTheVaultsContentEncryptionAndOpensOnlyWhatIsItsOwn() throws {
        let key = newVaultKey()
        let vault = Uid.random()
        let keys = MemoryVaultKeys([1: key], current: 1)
        let sealer = DerivedSealer(vaultUID: vault, keys: keys)
        let plaintext = testImage(width: 64, height: 64, type: .jpeg)
        let object = Uid.random()
        let sealed = try sealer.seal(plaintext, objectUID: object)
        #expect(sealed.count > plaintext.count)
        #expect(sealed.range(of: plaintext.subdata(in: 200 ..< 232)) == nil)
        #expect(try sealer.open(sealed, objectUID: object) == plaintext)

        // Another object uid, another vault, another key, a flipped byte, a cut end: never opened.
        #expect(throws: VaultError.self) { try sealer.open(sealed, objectUID: Uid.random()) }
        #expect(throws: VaultError.self) {
            try DerivedSealer(vaultUID: Uid.random(), keys: keys).open(sealed, objectUID: object)
        }
        #expect(throws: VaultError.self) {
            try DerivedSealer(vaultUID: vault, keys: MemoryVaultKeys([1: newVaultKey()], current: 1)).open(sealed, objectUID: object)
        }
        var flipped = sealed
        flipped[flipped.count - 20] ^= 1
        #expect(throws: VaultError.self) { try sealer.open(flipped, objectUID: object) }
        #expect(throws: VaultError.self) { try sealer.open(sealed.dropLast(1), objectUID: object) }

        // Sealed under version 1, opened after version 2 became current.
        keys.add(newVaultKey(), version: 2)
        #expect(try sealer.open(sealed, objectUID: object) == plaintext)
    }

    @Test func theBundlesFramingIsStrict() throws {
        let uid = Uid.random().base32
        let bundle = ThumbnailBundle(fileUID: uid, generation: "ab12", images: [128: Data([1, 2]), 512: Data([3])])
        let encoded = try #require(bundle.encoded())
        #expect(ThumbnailBundle(decoding: encoded) == bundle)
        #expect(ThumbnailBundle(decoding: encoded + [0]) == nil)
        #expect(ThumbnailBundle(decoding: encoded.dropLast()) == nil)
        #expect(ThumbnailBundle(decoding: Data("VHTB".utf8) + [2] + encoded.dropFirst(5)) == nil)
        #expect(ThumbnailBundle(fileUID: "not-a-uid", generation: "ab", images: [:]).encoded() == nil)
    }

    @Test func theCacheKeepsOnlySealedBytesAndServesOnlyTheirOwnFileAndVersion() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "vhthumb-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = ThumbnailCache(directory: directory)
        let sealer = DerivedSealer(vaultUID: Uid.random(), keys: MemoryVaultKeys([1: newVaultKey()], current: 1))
        let (a, b) = (Uid.random().base32, Uid.random().base32)
        let jpeg = testImage(width: 100, height: 50, type: .jpeg)
        try cache.store(ThumbnailBundle(fileUID: a, generation: "g1", images: [256: jpeg]), sealer: sealer)
        let file = try Data(contentsOf: try #require(cache.url(a)))
        #expect(file.range(of: jpeg.subdata(in: 300 ..< 332)) == nil)
        let attributes = try FileManager.default.attributesOfItem(atPath: try #require(cache.url(a)).path(percentEncoded: false))
        #expect((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o600)

        #expect(cache.has(fileUID: a, generation: "g1") && !cache.has(fileUID: a, generation: "g2"))
        #expect(cache.load(fileUID: a, generation: "g1", sealer: sealer)?.images[256] == jpeg)
        #expect(cache.load(fileUID: a, generation: "g2", sealer: sealer) == nil)
        #expect(cache.load(fileUID: b, generation: "g1", sealer: sealer) == nil)
        // A's file placed under B's name opens (it is this vault's) but is A's: refused.
        try file.write(to: try #require(cache.url(b)))
        #expect(cache.load(fileUID: b, generation: "g1", sealer: sealer) == nil)
        // Another vault's sealer opens nothing.
        let other = DerivedSealer(vaultUID: Uid.random(), keys: MemoryVaultKeys([1: newVaultKey()], current: 1))
        #expect(cache.load(fileUID: a, generation: "g1", sealer: other) == nil)
        // A new version replaces the old one.
        try cache.store(ThumbnailBundle(fileUID: a, generation: "g2", images: [256: jpeg]), sealer: sealer)
        #expect(cache.load(fileUID: a, generation: "g1", sealer: sealer) == nil)
        #expect(cache.load(fileUID: a, generation: "g2", sealer: sealer) != nil)
    }

    @Test func theCacheStaysBelowItsCapacity() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "vhthumb-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = ThumbnailCache(directory: directory, capacity: 20_000)
        let sealer = DerivedSealer(vaultUID: Uid.random(), keys: MemoryVaultKeys([1: newVaultKey()], current: 1))
        for _ in 0 ..< 10 {
            try cache.store(ThumbnailBundle(fileUID: Uid.random().base32, generation: "g", images: [128: content(4000)]),
                            sealer: sealer)
        }
        let sizes = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.fileSizeKey])
            .compactMap { try $0.resourceValues(forKeys: [.fileSizeKey]).fileSize }
        #expect(sizes.reduce(0, +) <= 20_000 && !sizes.isEmpty)
    }

    // MARK: the replica

    func replica(enabled: @escaping @Sendable () -> Bool = { true }) throws -> (Fixture, TestHost, EngineReplica, URL) {
        let f = Fixture()
        let vault = try f.created()
        let host = TestHost(vault)
        let numbers = f.directory.appending(path: "desktop-x.ids")
        let maker = ThumbnailMaker(directory: EngineReplica.thumbnailDirectory(beside: numbers), renderer: patientRenderer(),
                                   enabled: enabled)
        let replica = EngineReplica(host: host, numbersURL: numbers, thumbnails: maker)
        return (f, host, replica, f.directory.appending(path: "files"))
    }

    /// Finder's answers for `ids` at `size`: data by id, and how many calls came.
    func ask(_ replica: EngineReplica, _ ids: [FinderItemID], size: Int) async -> (images: [FinderItemID: Data], calls: Int) {
        let answers = Answers()
        await replica.thumbnails(for: ids, size: size) { id, data, error in
            #expect(error == nil)
            answers.add(id, data)
        }
        return (answers.images, answers.calls)
    }

    @Test func filesAddedOrDownloadedGetSealedThumbnailsFinderCanAskFor() async throws {
        let (f, host, replica, files) = try replica()
        defer { f.cleanUp() }
        let maker = try #require(replica.thumbnailMaker)
        #expect(EngineReplica.thumbnailDirectory(beside: f.directory.appending(path: "desktop-x.ids")).lastPathComponent
            == "desktop-x.thumbnails")

        let photo = try await replica.create(.init(name: "photo.png", parent: .root, kind: .file),
                                             contents: try temporaryFile(files, "a", testImage(width: 600, height: 300)),
                                             mayAlreadyExist: false)
        let notes = try await replica.create(.init(name: "notes.txt", parent: .root, kind: .file),
                                             contents: try temporaryFile(files, "b", Data("hello".utf8)), mayAlreadyExist: false)
        let folder = try await replica.create(.init(name: "Folder", parent: .root, kind: .directory), contents: nil,
                                              mayAlreadyExist: false)
        await maker.idle()

        // Rounded up as for a server vault: 200 px is the 256 px thumbnail, 1000 px the 512 px one.
        var answer = await ask(replica, [.entry(photo.entryID), .entry(notes.entryID), .entry(folder.entryID), .entry(9999),
                                         .trash], size: 200)
        #expect(answer.calls == 5 && answer.images.count == 1)
        let medium = try requiredInfo(answer.images[.entry(photo.entryID)])
        #expect(medium.width == 256 && medium.height == 128)
        answer = await ask(replica, [.entry(photo.entryID)], size: 1000)
        #expect(imageInfo(try #require(answer.images[.entry(photo.entryID)]))?.width == 512)
        answer = await ask(replica, [.entry(photo.entryID)], size: 64)
        #expect(imageInfo(try #require(answer.images[.entry(photo.entryID)]))?.width == 128)

        // On disk: one sealed file, mode 0600, no JPEG in the clear, no scratch copy left.
        let directory = maker.cache.directory
        let kept = try FileManager.default.contentsOfDirectory(atPath: directory.path(percentEncoded: false))
        #expect(kept.filter { $0.hasSuffix(".vhthumb") }.count == 1)
        #expect(try FileManager.default.contentsOfDirectory(atPath: maker.scratch.path(percentEncoded: false)).isEmpty)
        let uid = try #require(replica.numbers.uid(photo.entryID))
        let sealed = try Data(contentsOf: try #require(maker.cache.url(uid)))
        let jpeg = try #require(answer.images[.entry(photo.entryID)])
        #expect(sealed.range(of: jpeg.subdata(in: 200 ..< 232)) == nil)

        // New contents: the old version's thumbnail is never served for the new one, and the new one's is.
        let edited = try await replica.modify(.entry(photo.entryID), base: photo.version,
                                              changes: .init(contents: try temporaryFile(files, "c", testImage(width: 300, height: 600))),
                                              failOnConflict: false).item
        #expect(edited.contentVersion != photo.contentVersion)
        await maker.idle()
        answer = await ask(replica, [.entry(photo.entryID)], size: 256)
        let portrait = try requiredInfo(answer.images[.entry(photo.entryID)])
        #expect(portrait.width == 128 && portrait.height == 256)

        // A file this Mac never had in hand (written without the replica) has none until it is downloaded.
        let root = try host.vault.rootUID()
        let written = try host.vault.write(testPDF(width: 200, height: 100), parent: root, name: "scan.pdf").entry
        let scan = replica.numbers.number(written.uid)
        #expect(await ask(replica, [.entry(scan)], size: 512).images.isEmpty)
        let downloads = f.directory.appending(path: "downloads")
        try FileManager.default.createDirectory(at: downloads, withIntermediateDirectories: true)
        _ = try await replica.fetch(.entry(scan), into: downloads)
        await maker.idle()
        let page = try requiredInfo(await ask(replica, [.entry(scan)], size: 512).images[.entry(scan)])
        #expect(page.width == 512 && page.height == 256)
    }

    @Test func aCancelledRequestStopsAtOnce() async throws {
        let (f, _, replica, files) = try replica()
        defer { f.cleanUp() }
        let photo = try await replica.create(.init(name: "photo.png", parent: .root, kind: .file),
                                             contents: try temporaryFile(files, "a", testImage(width: 60, height: 30)),
                                             mayAlreadyExist: false)
        await replica.thumbnailMaker?.idle()
        let answers = Answers()
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            await replica.thumbnails(for: [.entry(photo.entryID), .root], size: 128) { id, data, _ in answers.add(id, data) }
        }
        await task.value
        #expect(answers.calls == 0)
    }

    @Test func aVaultThatIsntOpenAnswersNoThumbnails() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "vhthumb-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let replica = EngineReplica(host: ClosedHost(), numbersURL: directory.appending(path: "desktop-y.ids"))
        let answers = Answers()
        await replica.thumbnails(for: [.entry(2), .root], size: 128) { id, data, error in
            #expect(error == nil)
            answers.add(id, data)
        }
        #expect(answers.calls == 2 && answers.images.isEmpty)
    }
}

/// The per-vault thumbnail choice (DesktopVaultThumbnails in this Mac's DesktopVaultRegistry record) and what Off does
/// to ThumbnailMaker, ThumbnailCache and EngineReplica.thumbnails.
///
/// Worth: catches thumbnails made, kept or served for a vault whose previews the person turned off, kept ones not
/// deleted (or made again) while off, a choice lost across a relaunch or an older record, and a record that no longer
/// loads after a later build writes a choice this one doesn't know.
@Suite struct ThumbnailSettingTests {
    func registry() -> (DesktopVaultRegistry, String, URL) {
        let container = FileManager.default.temporaryDirectory.appending(path: "vhthumbset-\(UUID().uuidString)")
        return (DesktopVaultRegistry(container: container), Uid.random().base32, container)
    }

    func record(_ uid: String, hold: DesktopVaultRecord.Hold = .holding) -> DesktopVaultRecord {
        DesktopVaultRecord(uid: uid, name: "Photos", createdAt: Date(timeIntervalSince1970: 1_800_000_000), published: true,
                           adopted: false, hold: hold, nodeID: "mac-a")
    }

    func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path(percentEncoded: false)) }

    @Test func thisMacOnlyByDefaultAndTheChoiceIsKept() throws {
        let (registry, uid, container) = registry()
        defer { try? FileManager.default.removeItem(at: container) }
        try registry.save(record(uid))
        #expect(try registry.record(uid)?.thumbnails == nil)
        #expect(try registry.record(uid)?.thumbnailChoice == .thisMac)
        #expect(registry.makesThumbnails(uid))
        #expect(registry.thumbnailsURL(uid) == EngineReplica.thumbnailDirectory(beside: registry.numbersURL(uid)))

        try registry.setThumbnails(uid, .off)
        // Another process (the extension) reading the same file sees it.
        let other = DesktopVaultRegistry(container: container)
        #expect(try other.record(uid)?.thumbnailChoice == .off)
        #expect(!other.makesThumbnails(uid))
        try registry.setThumbnails(uid, .thisMac)
        #expect(other.makesThumbnails(uid))

        // None for a vault this Mac no longer holds, or doesn't know.
        try registry.save(record(uid, hold: .released))
        #expect(!registry.makesThumbnails(uid))
        #expect(!registry.makesThumbnails(Uid.random().base32))
        #expect(throws: (any Error).self) { try registry.setThumbnails(Uid.random().base32, .off) }
    }

    @Test func olderRecordsAndLaterChoicesStillLoad() throws {
        let (registry, uid, container) = registry()
        defer { try? FileManager.default.removeItem(at: container) }
        try registry.save(record(uid))
        let url = registry.directory.appending(path: "desktop-vaults.json")
        let written = try String(contentsOf: url, encoding: .utf8)
        #expect(!written.contains("thumbnails"))  // never chosen: nothing written
        // A record written by a later build, with a choice this one doesn't know: loads, as the default.
        try Data(written.replacingOccurrences(of: "\"uid\"", with: "\"thumbnails\":\"withVault\",\"uid\"").utf8).write(to: url)
        #expect(try registry.record(uid)?.thumbnailChoice == .thisMac)
        try registry.setThumbnails(uid, .off)
        #expect(try String(contentsOf: url, encoding: .utf8).contains("\"thumbnails\":\"off\""))
    }

    @Test func turningThemOffDeletesTheKeptOnes() throws {
        let (registry, uid, container) = registry()
        defer { try? FileManager.default.removeItem(at: container) }
        try registry.save(record(uid))
        let cache = ThumbnailCache(directory: registry.thumbnailsURL(uid))
        let sealer = DerivedSealer(vaultUID: Uid.random(), keys: MemoryVaultKeys([1: newVaultKey()], current: 1))
        try cache.store(ThumbnailBundle(fileUID: Uid.random().base32, generation: "g", images: [128: content(100)]), sealer: sealer)
        #expect(exists(registry.thumbnailsURL(uid)))

        try registry.setThumbnails(uid, .off)
        #expect(!exists(registry.thumbnailsURL(uid)))
        // Back on: nothing is made by the choice itself; the cache starts empty.
        try registry.setThumbnails(uid, .thisMac)
        #expect(!exists(registry.thumbnailsURL(uid)))
        // Stopping holding deletes them too.
        try cache.store(ThumbnailBundle(fileUID: Uid.random().base32, generation: "g", images: [128: content(100)]), sealer: sealer)
        registry.removeThumbnails(uid)
        #expect(!exists(registry.thumbnailsURL(uid)))
    }

    @Test func offMakesKeepsAndServesNone() async throws {
        let on = Switch(true)
        let (f, _, replica, files) = try LocalThumbnailTests().replica(enabled: { on.value })
        defer { f.cleanUp() }
        let maker = try #require(replica.thumbnailMaker)
        let photo = try await replica.create(.init(name: "photo.png", parent: .root, kind: .file),
                                             contents: try temporaryFile(files, "a", testImage(width: 60, height: 30)),
                                             mayAlreadyExist: false)
        await maker.idle()
        let id = FinderItemID.entry(photo.entryID)
        #expect(await LocalThumbnailTests().ask(replica, [id], size: 128).images.count == 1)

        // Off: every id still gets its answer, with no data, and the kept thumbnails are gone.
        on.value = false
        let answer = await LocalThumbnailTests().ask(replica, [id, .root], size: 128)
        #expect(answer.calls == 2 && answer.images.isEmpty)
        #expect(!exists(maker.cache.directory))
        // A new file or a download while off: nothing copied, made or kept.
        let second = try await replica.create(.init(name: "second.png", parent: .root, kind: .file),
                                              contents: try temporaryFile(files, "b", testImage(width: 60, height: 30)),
                                              mayAlreadyExist: false)
        let downloads = f.directory.appending(path: "downloads")
        try FileManager.default.createDirectory(at: downloads, withIntermediateDirectories: true)
        _ = try await replica.fetch(id, into: downloads)
        await maker.idle()
        #expect(!exists(maker.cache.directory))
        #expect(maker.prepare(try temporaryFile(files, "c", testImage(width: 8, height: 8)), name: "c.png") == nil)

        // Back on: empty, until a file is in hand again.
        on.value = true
        #expect(await LocalThumbnailTests().ask(replica, [id, .entry(second.entryID)], size: 128).images.isEmpty)
        _ = try await replica.fetch(id, into: downloads)
        await maker.idle()
        #expect(await LocalThumbnailTests().ask(replica, [id], size: 128).images.count == 1)
    }

    @Test func aThumbnailFinishedAsTheyWereTurnedOffIsDeleted() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "vhthumbset-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        // Turned off the moment a sealed thumbnail lands on disk (the app records Off while the maker is storing).
        let kept: @Sendable () -> Bool = {
            ((try? FileManager.default.contentsOfDirectory(atPath: directory.path(percentEncoded: false))) ?? [])
                .contains { $0.hasSuffix(".vhthumb") }
        }
        let maker = ThumbnailMaker(directory: directory, renderer: patientRenderer(), enabled: { !kept() })
        let source = try temporaryFile(directory.deletingLastPathComponent().appending(path: UUID().uuidString), "a.png",
                                       testImage(width: 60, height: 30))
        defer { try? FileManager.default.removeItem(at: source.deletingLastPathComponent()) }
        let prepared = try #require(maker.prepare(source, name: "a.png"))
        let sealer = DerivedSealer(vaultUID: Uid.random(), keys: MemoryVaultKeys([1: newVaultKey()], current: 1))
        await maker.enqueue(prepared, fileUID: Uid.random().base32, generation: "g", sealer: sealer)
        await maker.idle()
        #expect(!exists(directory))
    }

    @Test func aMakerStartedWhileOffClearsWhatWasLeft() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "vhthumbset-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = ThumbnailCache(directory: directory)
        let sealer = DerivedSealer(vaultUID: Uid.random(), keys: MemoryVaultKeys([1: newVaultKey()], current: 1))
        try cache.store(ThumbnailBundle(fileUID: Uid.random().base32, generation: "g", images: [128: content(100)]), sealer: sealer)
        _ = ThumbnailMaker(directory: directory, renderer: patientRenderer())
        #expect(exists(directory))  // on: kept
        _ = ThumbnailMaker(directory: directory, renderer: patientRenderer(), enabled: { false })
        #expect(!exists(directory))
    }
}

final class Switch: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Bool
    init(_ value: Bool) { stored = value }
    var value: Bool {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
    }
}

final class ClosedHost: EngineHost, @unchecked Sendable {
    func openedVault() async -> Vault? { nil }
    func noteChange() async {}
    func noteWriteConflict() async {}
}

final class Answers: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [FinderItemID: Data] = [:]
    private var count = 0
    func add(_ id: FinderItemID, _ data: Data?) {
        lock.withLock {
            count += 1
            if let data { stored[id] = data }
        }
    }
    var images: [FinderItemID: Data] { lock.withLock { stored } }
    var calls: Int { lock.withLock { count } }
}
