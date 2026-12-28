import Testing
import VHContract
@testable import VHNodes

/// What Files says about a vault's trash: never more time than a file has, and what a restore takes.
@Suite struct TrashTests {
    private static func item(_ path: String = "/a.txt", cause: String = "deleted", by: String? = "ada", inUse: Bool = false,
                             content: String = "here", bucket: String? = nil, cost: String? = nil,
                             conditions: [String] = [], earlier: Bool = false, file: String? = nil) -> WsModel.TrashItem {
        .init(id: 1, path: path, name: "a.txt", sizeBytes: 1, trashedAt: "2026-12-26T00:00:00Z", trashedBy: by, cause: cause,
              secondsLeft: 60, nameInUse: inUse, earlierContent: earlier, file: file, content: content, bucket: bucket, cost: cost, conditions: conditions)
    }

    private static func keep(_ seconds: Int64, bucket: Int64 = 0, managedBy: String? = nil) -> WsModel.TrashKeep {
        .init(seconds: seconds, serverSeconds: 86_400, leastSeconds: 0, bucketSeconds: bucket, managedBy: managedBy)
    }

    @Test func timesAreRoundedDown() {
        #expect(TrashText.left(nil) == nil)
        #expect(TrashText.left(-5) == "Goes with the next sync")
        #expect(TrashText.left(59) == "Under a minute left")
        #expect(TrashText.left(3_599) == "59 minutes left")
        #expect(TrashText.left(3_600) == "1 hour left")
        #expect(TrashText.left(86_399) == "23 hours left")
        #expect(TrashText.left(3 * 86_400 - 1) == "2 days left")
        #expect(TrashText.time(86_400) == "24 hours")
        #expect(TrashText.time(7 * 86_400) == "7 days")
        #expect(TrashText.time(5_400) == "90 minutes")
    }

    @Test func theTimeOfferedIsWhatTheVaultMayHaveAndWhatItHas() {
        #expect(TrashText.choices(now: nil).first == 0)
        #expect(TrashText.choices(least: 3_600, now: 5_400).prefix(3) == [3_600, 5_400, 7_200])
        #expect(TrashText.choices(now: 86_400).count == TrashText.choices(now: nil).count)
        #expect([0, 5_400, 7_200, 86_400, 7 * 86_400].map(TrashText.setting) == ["off", "90m", "2h", "24h", "7d"])
        #expect(TrashText.about(Self.keep(0, managedBy: "Home is in charge")) == "Home is in charge.")
        #expect(TrashText.about(Self.keep(0, bucket: 86_400)).hasSuffix("in the bucket itself is kept for 24 hours, whatever you choose."))
        #expect(!TrashText.about(Self.keep(86_400, bucket: 86_400)).contains("bucket"))
    }

    @Test func aRowSaysWhoDidItAndWhatARestoreTakes() {
        #expect(TrashText.cause(Self.item()) == "Deleted by ada")
        #expect(TrashText.cause(Self.item(cause: "replaced", by: nil)) == "Replaced")
        #expect(TrashText.cause(Self.item(cause: "sync")) == "Removed by sync")
        #expect(TrashText.notes(Self.item()).isEmpty)
        #expect(TrashText.notes(Self.item(content: "bucket", bucket: "b2", cost: "$0.02")) ==
            ["Only in the bucket “b2”: restoring downloads it, about $0.02."])
        #expect(TrashText.notes(Self.item(inUse: true, content: "archived", conditions: ["It takes 12 hours."])).count == 3)
        #expect(TrashText.notes(Self.item(content: "a new word")).isEmpty)
    }

    @Test func aRestoreSaysWhatIsNotAsExpected() {
        #expect(TrashText.outcome([.init(id: 1, path: "/a", restoredTo: "/a", inPlace: false), .init(id: 2, path: "/b", restoredTo: "/b (restored)", inPlace: false),
                                   .init(id: 3, path: "/c", inPlace: false, error: "no space")]) ==
            ["Restored 2 files.", "/b came back as /b (restored), because another file has its name.", "/c: no space"])
        #expect(TrashText.outcome([]).isEmpty)
        #expect(TrashText.outcome([.init(id: 1, path: "/a", restoredTo: "/a", inPlace: true)]) ==
            ["/a has its earlier content again. What it held until now is in the trash."])
    }

    @Test func earlierContentSaysWhereItsFileIs() {
        let here = Self.item(cause: "replaced", inUse: true, earlier: true, file: "/a.txt")
        #expect(TrashText.notes(here) == ["What this file held before it was replaced."])
        #expect(TrashText.canPutBack(here))
        #expect(TrashText.notes(Self.item(earlier: true, file: "/b.txt")) ==
            ["What this file held before it was replaced. The file is now /b.txt."])
        #expect(!TrashText.canPutBack(Self.item(earlier: true)))
        #expect(!TrashText.canPutBack(Self.item()))
    }
}
