import CoreGraphics
import ImageIO
import Observation
import XCTest
@testable import QuickCullCore

@MainActor
final class ImageWindowTests: XCTestCase {
    private var fixtureDir: URL!
    private let count = 100

    override func setUp() async throws {
        fixtureDir = try TestFixtures.makeTempDir(name: "win")
        for index in 0..<count {
            try TestFixtures.writeJPEG(color: UInt8(index % 256),
                                       to: fixtureDir.appendingPathComponent(String(format: "%03d.jpg", index)))
        }
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: fixtureDir)
    }

    private func makeLoader() -> (Int) async -> CGImage? {
        { [fixtureDir = self.fixtureDir!] index in
            guard index >= 0, index < self.count else { return nil }
            let src = CGImageSourceCreateWithURL(
                fixtureDir.appendingPathComponent(String(format: "%03d.jpg", index)) as CFURL, nil)!
            return CGImageSourceCreateImageAtIndex(src, 0, nil)
        }
    }

    func testWindowNeverExceedsRadiusPlusOne() async {
        let window = ImageWindow(radius: 30, count: count, loader: makeLoader())
        for index in [0, 5, 50, 95, 99, 50, 0] {
            window.setCurrent(index)
            await window.waitUntilSettled()
            XCTAssertLessThanOrEqual(window.images.count, 61)
        }
    }

    func testCurrentImageLoadedFirst() async {
        var seen: [Int] = []
        let window = ImageWindow(radius: 30, count: count) { index in
            seen.append(index)
            return nil
        }
        window.setCurrent(50)
        await window.waitUntilSettled()
        XCTAssertEqual(seen.first, 50)
    }

    func testEvictionDropsFarEdges() async {
        let window = ImageWindow(radius: 2, count: count, loader: makeLoader())
        window.setCurrent(50)
        await window.waitUntilSettled()
        window.setCurrent(99)
        await window.waitUntilSettled()
        XCTAssertNil(window.image(at: 48))
        XCTAssertNotNil(window.image(at: 97))
    }

    func testDisplayRadiusKeepsAtMostThree() async {
        let window = ImageWindow(radius: 1, count: count, loader: makeLoader())
        for index in [0, 1, 2, 3, 10, 99] {
            window.setCurrent(index)
            await window.waitUntilSettled()
            XCTAssertLessThanOrEqual(window.images.count, 3)
        }
        window.setCurrent(50)
        await window.waitUntilSettled()
        XCTAssertNotNil(window.image(at: 50))
        XCTAssertNotNil(window.image(at: 49))
        XCTAssertNotNil(window.image(at: 51))
        XCTAssertNil(window.image(at: 48))
    }

    func testImagePopulationIsObservable() async {
        let window = ImageWindow(radius: 30, count: count, loader: makeLoader())
        let fired = LockedFlag()
        withObservationTracking {
            _ = window.image(at: 0)
        } onChange: {
            fired.isOn = true
        }
        window.setCurrent(0)
        await window.waitUntilSettled()
        for _ in 0..<10 where !fired.isOn {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertTrue(fired.isOn, "image population must fire observation")
    }

    func testWaitUntilSettledHonorsTimeout() async {
        let window = ImageWindow(radius: 30, count: 3) { _ in
            try? await Task.sleep(nanoseconds: 500_000_000)  // slow loader
            return nil
        }
        window.setCurrent(0)
        let start = Date()
        await window.waitUntilSettled(timeout: 0.05)
        XCTAssertLessThan(Date().timeIntervalSince(start), 0.4,
                          "timeout must return before the slow loader finishes")
    }

    func testEnsureLoadedBeyondRadius() async {
        let window = ImageWindow(radius: 1, count: count, loader: makeLoader())
        window.setCurrent(0) // loads 0,1
        await window.waitUntilSettled()
        window.ensureLoaded(indices: [90])
        await window.waitUntilSettled()
        XCTAssertNotNil(window.image(at: 90))
        XCTAssertNotNil(window.image(at: 0)) // scrub window still there
    }

    func testEnsureLoadedMultipleAndEviction() async {
        let window = ImageWindow(radius: 2, count: count, loader: makeLoader())
        window.setCurrent(50)
        await window.waitUntilSettled()
        window.ensureLoaded(indices: [0, 99])
        await window.waitUntilSettled()
        XCTAssertNotNil(window.image(at: 0))
        XCTAssertNotNil(window.image(at: 99))
        // Move far: ensured indices outside new window + ensures should not all survive if not re-ensured
        window.setCurrent(50)
        await window.waitUntilSettled()
        window.ensureLoaded(indices: [10])
        window.setCurrent(90)
        await window.waitUntilSettled()
        // 10 was ensured last time but not this time; it may be evicted (allowed). Just ensure current window intact:
        XCTAssertNotNil(window.image(at: 90))
    }

    func testEnsureLoadedIgnoresOutOfBounds() async {
        let window = ImageWindow(radius: 1, count: 3, loader: makeLoader())
        window.setCurrent(0)
        await window.waitUntilSettled()
        window.ensureLoaded(indices: [-1, 3, 99])
        await window.waitUntilSettled()
        XCTAssertLessThanOrEqual(window.images.count, 3)
    }

    // MARK: Full-resolution display window

    /// A 5000×2500 JPEG decodes at exactly its own dimensions through the
    /// full-res path. The old `displayPixelLimit` capped the main viewer at
    /// max(screen) × 2 (3840 on a 1080p display), which made the loupe's
    /// "100%" a downsample for large raws; the full-res path must never
    /// shrink an image.
    func testLoadJPEGFullResKeepsFullDimensions() throws {
        let url = fixtureDir.appendingPathComponent("big.jpg")
        try TestFixtures.writeJPEG(color: 128, width: 5000, height: 2500, to: url)
        let image = ImageWindow.loadJPEGFullRes(at: url)
        XCTAssertEqual(image?.width, 5000)
        XCTAssertEqual(image?.height, 2500)
    }

    /// The main-viewer window decodes cache JPEGs at full resolution: a
    /// stored 5000×2500 bitmap comes back 5000×2500 through the whole
    /// display chain, so the loupe's crop is true source-pixel 1:1.
    func testDisplayWindowDecodesFullResolution() async throws {
        let (cache, base) = try await TestFixtures.makeTempCache()
        defer { try? FileManager.default.removeItem(at: base) }

        let fileURL = fixtureDir.appendingPathComponent("big.jpg")
        try TestFixtures.writeJPEG(color: 128, width: 5000, height: 2500, to: fileURL)
        let file = SessionFile(url: fileURL)
        let bitmap = RawBitmap(image: TestFixtures.makeCGImage(width: 5000, height: 2500, color: 128),
                               width: 5000, height: 2500, flip: 0)
        _ = try await cache.storeJPEG(bitmap, for: file)

        let window = ImageWindow.display(files: [file], cache: cache)
        window.setCurrent(0)
        await window.waitUntilSettled()
        XCTAssertEqual(window.image(at: 0)?.width, 5000)
        XCTAssertEqual(window.image(at: 0)?.height, 2500)
    }

    /// The main-viewer window never exceeds `displayExtentBehind` +
    /// current + `displayExtentAhead` (default 10 + 1 + 20 = 31 images at
    /// most — the full-res tier sits inside this extent, the outer ring is
    /// half-size): full-res bitmaps are the app's biggest working set, so
    /// the window must stay bounded by the policy, never by shoot size.
    func testDisplayWindowRespectsFullResPolicy() async throws {
        let (cache, base) = try await TestFixtures.makeTempCache()
        defer { try? FileManager.default.removeItem(at: base) }

        var files: [SessionFile] = []
        for i in 0..<10 {
            let url = fixtureDir.appendingPathComponent("w\(i).jpg")
            try TestFixtures.writeJPEG(color: UInt8(i), width: 64, height: 40, to: url)
            let file = SessionFile(url: url)
            files.append(file)
            let bitmap = RawBitmap(image: TestFixtures.makeCGImage(width: 64, height: 40, color: UInt8(i)),
                                   width: 64, height: 40, flip: 0)
            _ = try await cache.storeJPEG(bitmap, for: file)
        }
        let expected = ImageWindow.displayExtentBehind + 1 + ImageWindow.displayExtentAhead
        let window = ImageWindow.display(files: files, cache: cache)
        for index in [0, 5, 9] {
            window.setCurrent(index)
            await window.waitUntilSettled()
            XCTAssertLessThanOrEqual(window.images.count, expected,
                                     "display window must not exceed extent + 1 (\(expected))")
        }
    }

    /// Tiered windows: indices outside the full tier load the reduced
    /// loader, and entering the tier (landing on the index) upgrades it to
    /// the full loader automatically.
    func testTieredWindowLoadsReducedOutsideTierAndUpgradesWhenCurrent() async {
        let full = TestFixtures.makeCGImage(width: 64, height: 64, color: 1)
        let reduced = TestFixtures.makeCGImage(width: 32, height: 32, color: 2)
        let window = ImageWindow(behind: 3, ahead: 3, count: 10,
                                 loader: { _ in full },
                                 reducedLoader: { _ in reduced },
                                 isOutsideFullTier: { index, current in abs(index - current) > 1 })
        window.setCurrent(5)   // window [2,8]; full tier [4,6]
        await window.waitUntilSettled()
        XCTAssertEqual(window.image(at: 5)?.width, 64, "current is full-res")
        XCTAssertEqual(window.image(at: 4)?.width, 64, "tier edge is full-res")
        XCTAssertEqual(window.image(at: 2)?.width, 32, "out-of-tier index loads reduced")
        XCTAssertEqual(window.image(at: 8)?.width, 32, "out-of-tier index loads reduced")

        window.setCurrent(2)   // 2 enters the tier → upgrade pass
        await window.waitUntilSettled()
        XCTAssertEqual(window.image(at: 2)?.width, 64, "landing must upgrade to full-res")
    }

    /// The display factory tiers its window: within the full-res tier the
    /// cache JPEG decodes at full dimensions, the outer ring at half; a
    /// ring index upgrades to full-res once it becomes current.
    func testDisplayWindowTiersFullAndHalfRes() async throws {
        let (cache, base) = try await TestFixtures.makeTempCache()
        defer { try? FileManager.default.removeItem(at: base) }

        var files: [SessionFile] = []
        for i in 0..<25 {
            let url = fixtureDir.appendingPathComponent("t\(i).jpg")
            try TestFixtures.writeJPEG(color: UInt8(i), width: 64, height: 40, to: url)
            let file = SessionFile(url: url)
            files.append(file)
            let bitmap = RawBitmap(image: TestFixtures.makeCGImage(width: 64, height: 40, color: UInt8(i)),
                                   width: 64, height: 40, flip: 0)
            _ = try await cache.storeJPEG(bitmap, for: file)
        }
        let behind = ImageWindow.displayFullResBehind
        let ahead = ImageWindow.displayFullResAhead
        let center = 12
        let ringAhead = center + ahead + 1

        let window = ImageWindow.display(files: files, cache: cache)
        window.setCurrent(center)
        await window.waitUntilSettled()
        XCTAssertEqual(window.image(at: center)?.width, 64, "current is full-res")
        XCTAssertEqual(window.image(at: center - behind)?.width, 64, "tier edge is full-res")
        XCTAssertEqual(window.image(at: ringAhead)?.width, 32, "outer ring is half-size")

        window.setCurrent(ringAhead)   // land on the ring
        await window.waitUntilSettled()
        XCTAssertEqual(window.image(at: ringAhead)?.width, 64, "landing upgrades the ring to full-res")
    }

    /// QC-01 end-to-end: once the card leaves the reader the sources are gone,
    /// but every preview is still on disk. Scrubbing to a photo outside the
    /// first residency window must load it instead of leaving a spinner.
    func testDisplayWindowLoadsPreviewsAfterTheSourcesAreGone() async throws {
        let (cache, base) = try await TestFixtures.makeTempCache()
        defer { try? FileManager.default.removeItem(at: base) }
        var files: [SessionFile] = []
        for i in 0..<25 {
            let url = fixtureDir.appendingPathComponent("eject\(i).jpg")
            try TestFixtures.writeJPEG(color: UInt8(i), width: 64, height: 40, to: url)
            let file = SessionFile(url: url)
            files.append(file)
            let bitmap = RawBitmap(image: TestFixtures.makeCGImage(width: 64, height: 40,
                                                                   color: UInt8(i)),
                                   width: 64, height: 40, flip: 0)
            _ = try await cache.storeJPEG(bitmap, for: file)
        }
        // Eject: the sources are gone, the previews are not.
        for file in files { try FileManager.default.removeItem(at: file.url) }

        let window = ImageWindow.display(files: files, cache: cache)
        window.setCurrent(0)
        await window.waitUntilSettled()
        XCTAssertNotNil(window.image(at: 0), "a cached preview must load with its source gone")

        window.setCurrent(20)
        await window.waitUntilSettled()
        XCTAssertNotNil(window.image(at: 20), "a slot outside the first residency window must load too")
    }

    /// QC-02: a full-res upgrade that returns nil (the cache JPEG vanished
    /// under a running session) must settle. Nothing distinguished "failed"
    /// from "not attempted", so the completion retry and the `setCurrent`
    /// upgrade pass re-armed each other and the app burned a core on a decode
    /// that could never succeed. Two probes: no re-arm, and a decode that lands
    /// in the cache is a real reason to retry.
    func testAFailedFullResUpgradeDoesNotRetryForever() async {
        final class Flag: @unchecked Sendable {
            private let lock = NSLock()
            private var value = false
            var isOn: Bool {
                get { lock.lock(); defer { lock.unlock() }; return value }
                set { lock.lock(); defer { lock.unlock() }; value = newValue }
            }
        }
        let canFail = Flag()
        let fullCalls = Counter()
        let full = TestFixtures.makeCGImage(width: 64, height: 64, color: 1)
        let reduced = TestFixtures.makeCGImage(width: 32, height: 32, color: 2)
        let window = ImageWindow(behind: 3, ahead: 3, count: 10,
                                 loader: { index in
                                     fullCalls.append("#\(index)")
                                     return canFail.isOn ? full : nil
                                 },
                                 reducedLoader: { _ in reduced },
                                 isOutsideFullTier: { index, current in abs(index - current) > 1 })
        window.setCurrent(5)   // full tier 4,5,6 fail; ring 2,3,7,8 holds placeholders
        await window.waitUntilSettled(timeout: 2)
        XCTAssertNotNil(window.image(at: 2), "precondition: a half-size placeholder is resident")
        XCTAssertEqual(window.isFullResolution(at: 2), false)

        window.setCurrent(2)   // 2 enters the tier; its upgrade fails
        await window.waitUntilSettled(timeout: 2)
        XCTAssertEqual(fullCalls.count(of: "#2"), 1,
                       "a failed upgrade must not be retried by the upgrade pass")
        XCTAssertNotNil(window.image(at: 2), "the placeholder must stay resident")

        // Scrubbing away and back must not re-arm the doomed decode either.
        window.setCurrent(5)
        await window.waitUntilSettled(timeout: 2)
        window.setCurrent(2)
        await window.waitUntilSettled(timeout: 2)
        XCTAssertEqual(fullCalls.count(of: "#2"), 1,
                       "setCurrent must not re-arm a failed upgrade")

        // A preview that lands in the cache is a genuine reason to retry.
        canFail.isOn = true
        window.refresh(id: "#2")
        await window.waitUntilSettled(timeout: 2)
        XCTAssertEqual(window.image(at: 2)?.width, 64, "refresh must retry the failed upgrade")
        XCTAssertTrue(window.isFullResolution(at: 2))
    }

    /// A far jump must cancel the loads it superseded even though they hold no
    /// image yet: keyed off `images`, the eviction pass could not see them, so
    /// every abandoned decode still ran — and the photo the user asked for was
    /// queued behind all of them.
    func testAFarJumpCancelsLoadsThatHoldNoImageYet() async {
        let gate = AsyncGate()
        let cancelled = Counter()
        let window = ImageWindow(radius: 5, count: 200) { index in
            await gate.wait()
            if Task.isCancelled { cancelled.append("#\(index)") }
            return nil
        }
        window.setCurrent(0)
        // Let the queued loads reach the gate, then jump far outside the window.
        try? await Task.sleep(nanoseconds: 100_000_000)
        window.setCurrent(150)
        await gate.open()
        await window.waitUntilSettled(timeout: 5)
        XCTAssertTrue(cancelled.contains("#0"),
                      "the abandoned window must be cancelled before it decodes")
        XCTAssertFalse(cancelled.contains("#150"),
                       "the photo the user asked for must still load")
    }

    /// QC-02 follow-up: a reduced success does not prove the full-res path
    /// works, so it must not clear a recorded upgrade failure. Clearing on any
    /// success re-armed the doomed decode the next time the photo re-entered the
    /// tier.
    func testAReducedSuccessDoesNotClearAFailedUpgrade() async {
        let fullCalls = Counter()
        let reduced = TestFixtures.makeCGImage(width: 32, height: 32, color: 2)
        let window = ImageWindow(behind: 3, ahead: 3, count: 10,
                                 loader: { index in
                                     fullCalls.append("#\(index)")
                                     return nil
                                 },
                                 reducedLoader: { _ in reduced },
                                 isOutsideFullTier: { index, current in abs(index - current) > 1 })
        window.setCurrent(5)   // full tier 4,5,6 → every full decode fails
        await window.waitUntilSettled(timeout: 2)
        XCTAssertEqual(fullCalls.count(of: "#4"), 1, "precondition: the full load failed once")

        // #4 leaves the tier with no image, so the reduced loader runs and
        // succeeds — the event that used to clear the recorded failure.
        window.setCurrent(7)
        await window.waitUntilSettled(timeout: 2)
        XCTAssertNotNil(window.image(at: 4), "precondition: a reduced placeholder landed")

        window.setCurrent(5)   // #4 re-enters the tier
        await window.waitUntilSettled(timeout: 2)
        XCTAssertEqual(fullCalls.count(of: "#4"), 1,
                       "a reduced success must not re-arm the failed full-res upgrade")
    }

    /// Landing on an index while its reduced load is still in flight must still
    /// upgrade it: the `setCurrent` upgrade pass skips in-flight indices, so the
    /// completion is the only place that can notice the tier moved.
    func testLandingOnAnInFlightReducedLoadUpgradesIt() async {
        let gate = AsyncGate()
        let full = TestFixtures.makeCGImage(width: 64, height: 64, color: 1)
        let reduced = TestFixtures.makeCGImage(width: 32, height: 32, color: 2)
        let window = ImageWindow(behind: 3, ahead: 3, count: 10,
                                 loader: { _ in full },
                                 reducedLoader: { _ in
                                     await gate.wait()   // hold the reduced decode open
                                     return reduced
                                 },
                                 isOutsideFullTier: { index, current in abs(index - current) > 1 })
        window.setCurrent(5)   // 4,5,6 full; 2,3,7,8 kick off reduced loads
        window.setCurrent(2)   // land on 2 while its reduced load is in flight
        await gate.open()
        await window.waitUntilSettled()
        XCTAssertEqual(window.image(at: 2)?.width, 64,
                       "the in-flight reduced load must be followed by a full-res upgrade")
    }

    /// The grid's residency is the viewport it reports, not a fixed count. A cap
    /// smaller than the viewport (61 on a maximized window showing ~150 tiles)
    /// pruned the oldest visible tiles out of the ensured set, evicted them, and
    /// nothing requested them again — grey tiles with filenames.
    func testGridViewportKeepsEveryVisibleTileAndEvictsTheRest() async throws {
        let (cache, base) = try await TestFixtures.makeTempCache()
        defer { try? FileManager.default.removeItem(at: base) }
        var files: [SessionFile] = []
        for i in 0..<100 {
            let file = SessionFile(url: fixtureDir.appendingPathComponent(String(format: "%03d.jpg", i)))
            files.append(file)
            try TestFixtures.writeJPEG(color: UInt8(i % 256), to: try cache.cacheURL(for: file))
        }
        let window = ImageWindow.gridThumbnails(files: files, cache: cache)

        window.setViewport(ids: Set(files.map(\.id)))
        await window.waitUntilSettled()
        XCTAssertEqual(window.images.count, 100, "every visible tile stays resident, however large the viewport")
        XCTAssertNotNil(window.image(at: 0), "the first tile was not pruned out of the viewport")

        // Scrolling away replaces the viewport: the old tiles leave memory (the
        // radius-0 policy window keeps one slot around index 0).
        window.setViewport(ids: Set(files.suffix(10).map(\.id)))
        await window.waitUntilSettled()
        XCTAssertLessThanOrEqual(window.images.count, 11)
        XCTAssertNil(window.image(at: 50), "a tile that left the viewport is evicted")
        XCTAssertNotNil(window.image(at: 99))
    }

    /// The viewport is authoritative even on a window configured with a fixed
    /// cap: routing the reported viewport through the cap's prune is exactly how
    /// visible tiles were evicted and never requested again.
    func testSetViewportIsNotTruncatedByTheResidentCap() async throws {
        let files = (0..<20).map {
            SessionFile(url: fixtureDir.appendingPathComponent(String(format: "%03d.jpg", $0)))
        }
        let window = ImageWindow(policy: WindowPolicy(radius: 0), ids: files.map(\.id),
                                 loader: { id in
                                     guard let source = CGImageSourceCreateWithURL(
                                         URL(fileURLWithPath: id) as CFURL, nil) else { return nil }
                                     return CGImageSourceCreateImageAtIndex(source, 0, nil)
                                 },
                                 residentCap: 5)
        window.setViewport(ids: Set(files.map(\.id)))
        await window.waitUntilSettled()
        XCTAssertEqual(window.images.count, 20, "a 20-tile viewport stays resident on a cap-5 window")
    }

    /// The filmstrip keeps a bounded window (±30). A cell the user scrolls to
    /// beyond it must still load: the ensured-set budget is `cap - window`, and a
    /// cap equal to the window made that zero, silently dropping the request.
    func testStripLoadsACellScrolledBeyondItsPolicyWindow() async throws {
        let (cache, base) = try await TestFixtures.makeTempCache()
        defer { try? FileManager.default.removeItem(at: base) }
        var files: [SessionFile] = []
        for i in 0..<count {
            let file = SessionFile(url: fixtureDir.appendingPathComponent(String(format: "%03d.jpg", i)))
            files.append(file)
            try TestFixtures.writeJPEG(color: UInt8(i % 256), to: try cache.cacheURL(for: file))
        }
        let window = ImageWindow.thumbnails(files: files, cache: cache)
        window.setCurrent(50)
        await window.waitUntilSettled()
        XCTAssertGreaterThan(ImageWindow.stripResidentCap, 2 * ImageWindow.stripRadius + 1,
                             "the strip needs scroll slack above its preload window")

        window.ensureLoaded(indices: [95])
        await window.waitUntilSettled()

        XCTAssertNotNil(window.image(at: 95), "a scrolled-to strip cell must load")
        XCTAssertNotNil(window.image(at: 50), "the preload window survives")
        XCTAssertLessThanOrEqual(window.images.count, ImageWindow.stripResidentCap)
    }

    /// The tier flag describes the resident bitmap, not the queued load: while a
    /// full-res upgrade is in flight the slot still holds the half-size
    /// placeholder, and the loupe must say `preview` (not `100%`) until the
    /// upgrade lands.
    func testLoupeDoesNotClaimSourcePixelsWhileTheUpgradeIsInFlight() async {
        let gate = AsyncGate()
        let full = TestFixtures.makeCGImage(width: 64, height: 64, color: 1)
        let reduced = TestFixtures.makeCGImage(width: 32, height: 32, color: 2)
        let window = ImageWindow(behind: 3, ahead: 3, count: 10,
                                 loader: { _ in
                                     await gate.wait()
                                     return full
                                 },
                                 reducedLoader: { _ in reduced },
                                 isOutsideFullTier: { index, current in abs(index - current) > 1 })
        window.setCurrent(5)   // full tier 4,5,6 parks on the gate; the ring decodes reduced
        let ringSettled = await waitUntil { window.image(at: 2) != nil }
        XCTAssertTrue(ringSettled, "precondition: the half-size ring decode landed")
        XCTAssertFalse(window.isFullResolution(at: 2), "a half-size placeholder is not source pixels")

        window.setCurrent(2)   // queue the upgrade; it parks on the gate too
        // Let the queue reach the upgrade load before asserting.
        try? await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertFalse(window.isFullResolution(at: 2),
                       "the label must not flip before the full-res bitmap is stored")

        await gate.open()
        await window.waitUntilSettled()
        XCTAssertTrue(window.isFullResolution(at: 2), "landing upgrades, and then the label is honest")
        XCTAssertEqual(window.image(at: 2)?.width, 64)
    }

    /// Polls `condition` on the main actor (tests are @MainActor).
    private func waitUntil(timeout: TimeInterval = 5, _ condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        return condition()
    }

    /// The loupe labels itself from this: a reduced placeholder must not
    /// report source pixels, and landing on the index must flip it.
    func testFullResolutionReflectsTheResidentTier() async {
        let full = TestFixtures.makeCGImage(width: 64, height: 64, color: 1)
        let reduced = TestFixtures.makeCGImage(width: 32, height: 32, color: 2)
        let window = ImageWindow(behind: 3, ahead: 3, count: 10,
                                 loader: { _ in full },
                                 reducedLoader: { _ in reduced },
                                 isOutsideFullTier: { index, current in abs(index - current) > 1 })
        window.setCurrent(5)
        await window.waitUntilSettled()
        XCTAssertTrue(window.isFullResolution(at: 5))
        XCTAssertFalse(window.isFullResolution(at: 2), "a half-size ring slot is not 1:1")
        XCTAssertFalse(window.isFullResolution(at: 9), "no resident image, no pixels")
        window.setCurrent(2)
        await window.waitUntilSettled()
        XCTAssertTrue(window.isFullResolution(at: 2))
    }

    func testFullResTierKnobsAreClampedToTheWindowExtent() {
        UserDefaults.standard.set(200, forKey: "displayFullResBehind")
        UserDefaults.standard.set(200, forKey: "displayFullResAhead")
        defer {
            UserDefaults.standard.removeObject(forKey: "displayFullResBehind")
            UserDefaults.standard.removeObject(forKey: "displayFullResAhead")
        }
        XCTAssertEqual(ImageWindow.displayFullResBehind, ImageWindow.displayExtentBehind)
        XCTAssertEqual(ImageWindow.displayFullResAhead, ImageWindow.displayExtentAhead)
    }

    // MARK: Identity retargeting

    /// Thread-safe counter for loader/decode assertions.
    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [String] = []
        func append(_ item: String) { lock.lock(); defer { lock.unlock() }; items.append(item) }
        var snapshot: [String] { lock.lock(); defer { lock.unlock() }; return items }
        var count: Int { snapshot.count }
        func count(of item: String) -> Int { snapshot.filter { $0 == item }.count }
        func contains(_ item: String) -> Bool { snapshot.contains(item) }
    }

    private func firstByte(of image: CGImage?) -> UInt8? {
        guard let image, let data = image.dataProvider?.data else { return nil }
        return CFDataGetBytePtr(data)?[0]
    }

    private func identifiedWindow(ids: [String], radius: Int = 30,
                                  loader: @escaping (String) async -> CGImage?) -> ImageWindow {
        ImageWindow(policy: WindowPolicy(radius: radius), ids: ids, loader: loader)
    }

    /// Retargeting a window onto a reordered/shrunken identity list must move
    /// each decoded image with its identity, without decoding anything again.
    func testRetargetPreservesResidentImagesWithoutDecoding() async {
        let colors: [String: UInt8] = ["a": 10, "b": 20, "c": 30, "d": 40]
        let loads = Counter()
        let window = identifiedWindow(ids: ["a", "b", "c", "d"]) { id in
            loads.append(id)
            return TestFixtures.makeCGImage(width: 4, height: 4, color: colors[id] ?? 0)
        }
        window.setCurrent(0)
        await window.waitUntilSettled()
        XCTAssertEqual(window.images.count, 4)
        let loadsBefore = loads.count

        // Drop "b" and reverse the rest.
        window.retarget(ids: ["d", "c", "a"])
        window.setCurrent(0)
        await window.waitUntilSettled()

        XCTAssertEqual(window.count, 3)
        XCTAssertEqual(window.ids, ["d", "c", "a"])
        XCTAssertEqual(firstByte(of: window.image(at: 0)), 40, "d keeps its pixels at its new position")
        XCTAssertEqual(firstByte(of: window.image(at: 1)), 30, "c keeps its pixels")
        XCTAssertEqual(firstByte(of: window.image(at: 2)), 10, "a keeps its pixels")
        XCTAssertEqual(loads.count, loadsBefore, "a retarget must not re-decode resident images")
    }

    /// A load that completes after a retarget must land at the identity's new
    /// position, never at the stale one (which may now hold another photo).
    func testInFlightLoadLandsAtTheIdentitysNewPositionAfterRetarget() async {
        let gate = AsyncGate()
        let colors: [String: UInt8] = ["a": 10, "b": 20, "c": 30]
        let window = identifiedWindow(ids: ["a", "b", "c"], radius: 1) { id in
            await gate.wait()
            return TestFixtures.makeCGImage(width: 4, height: 4, color: colors[id] ?? 0)
        }
        window.setCurrent(0)          // loads a, b (radius 1) — both parked on the gate
        window.retarget(ids: ["c", "a"])
        window.setCurrent(0)          // window is c, a — a is still in flight from before
        await gate.open()
        await window.waitUntilSettled()

        XCTAssertEqual(window.ids, ["c", "a"])
        XCTAssertEqual(firstByte(of: window.image(at: 0)), 30, "c is at position 0")
        XCTAssertEqual(firstByte(of: window.image(at: 1)), 10,
                       "a's pre-retarget load must land at a's new position")
        XCTAssertNil(window.image(at: 2))
    }

    /// A queued load whose identity left the projection is cancelled, so it
    /// never spends the decode.
    func testRetargetCancelsQueuedLoadForDroppedIdentity() async {
        let decoded = Counter()
        let window = identifiedWindow(ids: ["keep", "drop"]) { id in
            // Cancellation-aware pause standing in for the decode: a cancelled
            // load returns here instead of spending the work.
            guard (try? await Task.sleep(nanoseconds: 150_000_000)) != nil else { return nil }
            decoded.append(id)
            return TestFixtures.makeCGImage(width: 4, height: 4, color: 1)
        }
        window.setCurrent(0)
        window.retarget(ids: ["keep"])
        await window.waitUntilSettled()
        try? await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertFalse(decoded.contains("drop"),
                       "a load for a dropped identity must be cancelled before decoding")
        XCTAssertTrue(decoded.contains("keep"), "the surviving identity still loads")
        XCTAssertNotNil(window.image(at: 0))
    }

    /// Culling opens before the whole shoot has decoded, so a slot can load
    /// while its photo's preview is still absent from the cache. When that
    /// decode lands, `refresh(id:)` must fill the slot without user input.
    func testRefreshLoadsAPreviewThatMissedItsFirstLoad() async {
        var available: Set<String> = []
        let window = identifiedWindow(ids: ["a", "b"], radius: 0) { id in
            guard available.contains(id) else { return nil }
            return TestFixtures.makeCGImage(width: 4, height: 4, color: 1)
        }
        window.setCurrent(0)
        await window.waitUntilSettled()
        XCTAssertNil(window.image(at: 0), "precondition: the first load missed the cache")

        available.insert("a")
        window.refresh(id: "a")
        await window.waitUntilSettled()
        XCTAssertNotNil(window.image(at: 0), "the landed preview must fill its slot")
    }

    /// The refresh can race the load it wants to correct: the load is already
    /// running (and will miss), so the retry must be deferred to its
    /// completion instead of being dropped with the in-flight marker.
    func testRefreshDuringAnInFlightMissRetriesAfterItSettles() async {
        var attempts = 0
        let window = identifiedWindow(ids: ["a"], radius: 0) { _ in
            attempts += 1
            if attempts == 1 {
                // Slow miss: the test refreshes while this load is in flight.
                try? await Task.sleep(nanoseconds: 50_000_000)
                return nil
            }
            return TestFixtures.makeCGImage(width: 4, height: 4, color: 2)
        }
        window.setCurrent(0)
        window.refresh(id: "a")   // in flight from setCurrent: must defer, not drop
        await window.waitUntilSettled()
        XCTAssertGreaterThanOrEqual(attempts, 2, "a refresh during an in-flight miss must retry")
        XCTAssertNotNil(window.image(at: 0))
    }

    /// Only slots the window actually wants (policy window or a visible
    /// cell's ensure) may be loaded by a refresh: the filmstrip and grid can
    /// otherwise decode a thumbnail for a photo the user is nowhere near.
    func testRefreshIgnoresAnIdentityOutsideTheResidencyWindow() async {
        let loads = Counter()
        let window = identifiedWindow(ids: ["a", "b", "c"], radius: 0) { id in
            loads.append(id)
            return TestFixtures.makeCGImage(width: 4, height: 4, color: 3)
        }
        window.setCurrent(0)
        await window.waitUntilSettled()
        let before = loads.count

        window.refresh(id: "c")
        await window.waitUntilSettled()
        XCTAssertEqual(loads.count, before, "a slot this window does not want must not load")
        XCTAssertNil(window.image(at: 2))
    }

    /// A window dropped mid-fill (New Session, a re-import, a commit that
    /// emptied the session) must cancel its queued loads. Nobody can show their
    /// results, and an un-cancelled display fill keeps decoding its whole
    /// extent at full resolution against the session that replaced it.
    func testDiscardingAWindowCancelsItsInFlightLoads() async {
        let gate = AsyncGate()
        let started = Counter()
        let cancelled = Counter()
        var window: ImageWindow? = ImageWindow(policy: WindowPolicy(radius: 0), ids: ["a"],
                                               loader: { _ in
            started.append("a")
            await gate.wait()
            if Task.isCancelled { cancelled.append("a") }
            return TestFixtures.makeCGImage(width: 4, height: 4, color: 1)
        })
        window?.setCurrent(0)
        let loadStarted = await waitUntil { started.count == 1 }
        XCTAssertTrue(loadStarted, "precondition: the load is parked on the gate")

        window = nil
        await gate.open()
        let sawCancellation = await waitUntil { cancelled.count == 1 }
        XCTAssertTrue(sawCancellation, "a discarded window must cancel its in-flight decode")
    }
}

/// Async gate for tests: loaders park on it until the test opens it. Unlike a
/// `DispatchSemaphore` it suspends the task instead of blocking a thread.
private actor AsyncGate {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func open() {
        isOpen = true
        let pending = waiters
        waiters = []
        for continuation in pending { continuation.resume() }
    }

    func wait() async {
        if isOpen { return }
        await withCheckedContinuation { waiters.append($0) }
    }
}
