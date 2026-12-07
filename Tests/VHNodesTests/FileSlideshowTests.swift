import Foundation
import Testing
import VHContract
@testable import VHNodes

/// The gallery's slideshow (#139 phase 2): its state machine on a manual clock, so every interval passes instantly.
@Suite struct FileSlideshowTests {
    /// A folder in gallery order: a folder first, pictures, a document without a render, a video, more pictures.
    static let order = ["/f/Trips", "/f/a.jpg", "/f/b.jpg", "/f/notes.txt", "/f/clip.mov", "/f/c.jpg", "/f/d.heic"]
    static let pictures: Set<String> = ["/f/a.jpg", "/f/b.jpg", "/f/c.jpg", "/f/d.heic"]

    static func slideshow(_ clock: ManualClock, shown: String? = "/f/a.jpg") -> FileSlideshow {
        var slideshow = FileSlideshow(clock: clock)
        slideshow.update(order: order, isSlide: pictures.contains, shown: shown)
        return slideshow
    }

    /// Worth: catches the slideshow advancing before its interval, more than one picture after a late wake-up, onto
    /// folders, documents or videos, or stopping at the end instead of looping as Quick Look does.
    @Test func advancesOnePictureEachIntervalAndLoops() {
        let clock = ManualClock()
        var slideshow = Self.slideshow(clock)
        #expect(slideshow.slides == ["/f/a.jpg", "/f/b.jpg", "/f/c.jpg", "/f/d.heic"])
        #expect(slideshow.remaining == nil, "paused until asked")
        #expect(slideshow.play() == nil, "the stage already shows the first picture")
        #expect(slideshow.remaining == .seconds(3))

        clock.advance(by: .milliseconds(2_999))
        #expect(slideshow.tick() == nil)
        clock.advance(by: .milliseconds(1))
        #expect(slideshow.tick() == "/f/b.jpg")
        #expect(slideshow.tick() == nil, "one picture per interval")
        #expect(slideshow.remaining == .seconds(3))

        clock.advance(by: .seconds(30))
        #expect(slideshow.tick() == "/f/c.jpg", "a late wake-up moves one picture, skipping the document and the video")
        #expect(slideshow.remaining == .seconds(3), "counted from the late wake-up")
        clock.advance(by: .seconds(3))
        #expect(slideshow.tick() == "/f/d.heic")
        clock.advance(by: .seconds(3))
        #expect(slideshow.tick() == "/f/a.jpg", "after the last picture, the first again")
        #expect(slideshow.isPlaying)
        #expect(slideshow.position?.number == 1 && slideshow.position?.of == 4)
    }

    /// Worth: catches a manual move (strip click, arrow key, type-to-select) or a lost focus leaving it playing, the
    /// slideshow's own advance being taken for a manual move, and play after a folder click not resuming from there.
    @Test func manualNavigationAndLostFocusPause() {
        let clock = ManualClock()
        var slideshow = Self.slideshow(clock)
        _ = slideshow.play()
        clock.advance(by: .seconds(3))
        let next = slideshow.tick()
        slideshow.show(next)
        #expect(slideshow.isPlaying, "the gallery echoing the slideshow's own advance is not navigation")

        slideshow.show("/f/notes.txt")
        #expect(!slideshow.isPlaying && slideshow.remaining == nil)
        clock.advance(by: .seconds(60))
        #expect(slideshow.tick() == nil, "paused means paused")
        #expect(slideshow.position == nil, "the stage isn't on a picture")
        #expect(slideshow.play() == "/f/c.jpg", "goes on from the first picture after the clicked document, at once")
        #expect(slideshow.position?.number == 3)

        slideshow.pause()
        #expect(slideshow.toggle() == nil)
        #expect(slideshow.isPlaying)
        #expect(slideshow.toggle() == nil)
        #expect(!slideshow.isPlaying)

        _ = slideshow.play()
        slideshow.show("/f/a.jpg")
        #expect(!slideshow.isPlaying, "clicking another picture pauses on it")
        #expect(slideshow.current == "/f/a.jpg")
    }

    /// Worth: catches arrow keys in the slideshow landing on non-pictures, not wrapping, or leaving it playing, and a
    /// step from a selected folder skipping the picture right after it.
    @Test func stepsMoveBetweenPicturesAndPause() {
        let clock = ManualClock()
        var slideshow = Self.slideshow(clock)
        _ = slideshow.play()
        #expect(slideshow.step(-1) == "/f/d.heic", "back from the first picture wraps to the last")
        #expect(!slideshow.isPlaying)
        #expect(slideshow.step(1) == "/f/a.jpg")
        #expect(slideshow.step(1) == "/f/b.jpg")

        slideshow.show("/f/notes.txt")
        #expect(slideshow.step(1) == "/f/c.jpg", "the picture right after the document")
        slideshow.show("/f/notes.txt")
        #expect(slideshow.step(-1) == "/f/b.jpg", "the picture right before it")
        slideshow.show("/f/Trips")
        #expect(slideshow.step(1) == "/f/a.jpg")
    }

    /// Worth: catches a new interval waiting out the old one, a hand-edited interval being trusted, and the prefetch
    /// asking for more than the current picture and its two neighbours in the slideshow's own order.
    @Test func intervalChangesCountFromNowAndPrefetchStaysNeighbourly() {
        let clock = ManualClock()
        var slideshow = FileSlideshow(interval: .seconds(7), clock: clock)
        #expect(slideshow.interval == FileSlideshow.standardInterval, "an interval not offered falls back")
        slideshow.update(order: Self.order, isSlide: Self.pictures.contains, shown: "/f/a.jpg")
        #expect(slideshow.neighbours == ["/f/a.jpg", "/f/b.jpg", "/f/d.heic"])

        _ = slideshow.play()
        clock.advance(by: .seconds(2))
        slideshow.setInterval(.seconds(10))
        #expect(slideshow.remaining == .seconds(10))
        clock.advance(by: .seconds(9))
        #expect(slideshow.tick() == nil)
        clock.advance(by: .seconds(1))
        #expect(slideshow.tick() == "/f/b.jpg")
        #expect(slideshow.neighbours == ["/f/b.jpg", "/f/c.jpg", "/f/a.jpg"])
        #expect(FileSlideshow.intervals == [.seconds(2), .seconds(3), .seconds(5), .seconds(10)])
    }

    /// Worth: catches a listing refresh jumping the slideshow back to the start, a deleted picture leaving it on a stale
    /// id, and a folder with fewer than two pictures claiming it can play.
    @Test func listingChangesKeepItsPlaceAndStopWhenNothingIsLeft() {
        let clock = ManualClock()
        var slideshow = Self.slideshow(clock, shown: "/f/c.jpg")
        _ = slideshow.play()
        slideshow.update(order: ["/f/new.png"] + Self.order, isSlide: { Self.pictures.contains($0) || $0 == "/f/new.png" },
                         shown: "/f/c.jpg")
        #expect(slideshow.current == "/f/c.jpg" && slideshow.isPlaying, "a refresh keeps the place and keeps playing")

        let withoutC = Self.order.filter { $0 != "/f/c.jpg" }
        slideshow.update(order: withoutC, isSlide: Self.pictures.contains, shown: "/f/d.heic")
        #expect(slideshow.current == "/f/d.heic")

        slideshow.update(order: ["/f/Trips", "/f/a.jpg"], isSlide: Self.pictures.contains, shown: "/f/a.jpg")
        #expect(!slideshow.canPlay && !slideshow.isPlaying)
        #expect(slideshow.play() == nil && !slideshow.isPlaying)
        slideshow.update(order: ["/f/Trips"], isSlide: Self.pictures.contains, shown: "/f/Trips")
        #expect(slideshow.current == nil && slideshow.neighbours.isEmpty && slideshow.step(1) == nil)
    }

    /// Worth: catches the chosen interval being forgotten on relaunch, or a hand-edited one being trusted.
    @MainActor @Test func intervalChoiceSurvivesARelaunch() throws {
        let suite = "sh.vaulthalla.test.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let first = FileBrowserPreferences(defaults: defaults)
        #expect(first.slideshowInterval == FileSlideshow.standardInterval)
        first.setSlideshowInterval(.seconds(10))
        #expect(FileBrowserPreferences(defaults: defaults).slideshowInterval == .seconds(10))
        defaults.set(7.5, forKey: FileBrowserPreferences.slideshowIntervalKey)
        #expect(FileBrowserPreferences(defaults: defaults).slideshowInterval == FileSlideshow.standardInterval)
    }

    /// Worth: catches videos, folders or render-less files joining the slideshow, or pictures being left out.
    @Test func onlyRenderedStillsTakePart() {
        let photo = MediaPreviewTests.item("a.jpg", size: 1 << 20, mime: "image/jpeg", plan: nil)
        let raw = MediaPreviewTests.item("b.RW2", size: 30 << 20, mime: "image/x-panasonic-rw2",
                                         plan: .init(kind: "raw", renderer: "image", requires: "download",
                                                     thumbnail: true, derived: []))
        let video = MediaPreviewTests.item("clip.mov", size: 1 << 30, mime: "video/quicktime",
                                           plan: MediaPreviewTests.videoPlan)
        let text = MediaPreviewTests.item("notes.txt", size: 100, mime: "text/plain", plan: nil)
        #expect(FileSlideshow.shows(photo) && FileSlideshow.shows(raw))
        #expect(!FileSlideshow.shows(video) && !FileSlideshow.shows(text))
    }
}
