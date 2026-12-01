import CoreGraphics
import Foundation
import ImageIO
import Observation

/// Bounded in-memory window of rendered images keyed by position: a
/// (possibly asymmetric) window around the current index, loaded
/// current-first by an async loader. @Observable so the UI re-renders when
/// async loads populate `images`. One type serves the filmstrip (radius 30,
/// thumbnails), the grid (all thumbs) and the main viewer (asymmetric
/// behind/ahead, full resolution).
///
/// Each position carries a stable identity (`ids`): loaders are addressed by
/// identity, and `retarget(ids:)` re-maps a window onto a new ordering while
/// keeping every decoded image, in-flight load and degraded flag whose
/// identity survives. That is what lets a filter switch or a flag drop-out
/// change the visible sequence without re-decoding the shoot.
///
/// Optional tiering: when `reducedLoader` + `isOutsideFullTier` are supplied,
/// indices outside the full tier load a reduced-size placeholder (half-size
/// decode) and are automatically re-run at full resolution once they enter
/// the tier (i.e. when the user lands on them). This keeps full-res memory
/// bounded by the tier while the window still pre-loads its whole extent.
@MainActor
@Observable
public final class ImageWindow {
    /// Ordered identity of each position. Loaders are addressed by identity
    /// rather than by position, so a `retarget(ids:)` can change the order
    /// without invalidating in-flight work or forcing re-decodes.
    public private(set) var ids: [String]
    public private(set) var images: [Int: CGImage] = [:]
    public var count: Int { ids.count }

    private let policy: WindowPolicy
    /// Hard cap on resident images beyond the policy window (`nil` = the window
    /// plus the recent viewport is the only bound). The grid has no meaningful
    /// current position — it keeps the cells the user scrolled past — so its
    /// memory must be bounded by a fixed viewport instead of by the shoot.
    private let residentCap: Int?
    private let loader: (String) async -> CGImage?
    private let reducedLoader: ((String) async -> CGImage?)?
    /// True when the identity at `index` is outside the full tier of `current`
    /// and therefore loads the reduced placeholder. (The name is the predicate
    /// itself: `true` means reduced, not "should upgrade" — the tier test it
    /// replaces was read backwards.)
    private let isOutsideFullTier: ((Int, Int) -> Bool)?
    /// Identity → position in `ids`; rebuilt whenever `ids` changes.
    private var positionsByID: [String: Int] = [:]
    /// Identities whose resident image is a reduced-size placeholder; the
    /// upgrade pass re-runs them once they enter the tier.
    private var degradedIDs: Set<String> = []
    /// Identities whose full-resolution upgrade came back empty (the cache
    /// JPEG vanished or failed to decode). Without this, a failed upgrade was
    /// indistinguishable from one that had not been attempted yet: the
    /// completion retry and the `setCurrent` upgrade pass re-armed each other
    /// forever and the app pegged a core on a decode that could never succeed
    /// (QC-02). Only a decode landing in the cache (`refresh(id:)`) clears the
    /// mark; a projection change cannot affect the cache, so `retarget` keeps
    /// it.
    private var upgradeFailedIDs: Set<String> = []
    /// Identities with a load in flight, and the task that owns it, so a
    /// superseded load can be cancelled before it burns a decode.
    private var inFlightIDs: Set<String> = []
    private var taskByID: [String: Task<Void, Never>] = [:]
    /// Token per identity so a cancelled load's completion can't clear the
    /// bookkeeping of a newer load that replaced it.
    private var loadTokens: [String: Int] = [:]
    /// Identities a decode-completion refresh asked for while their load was
    /// still in flight (see `refresh(id:)`). The running load may have missed
    /// the cache file before the decode finished, so the retry is deferred to
    /// its completion instead of being dropped.
    private var refreshPendingIDs: Set<String> = []
    private var nextLoadToken = 0
    private var currentIndex: Int = 0
    /// Retargets applied to this window. Counted so a test can pin that a burst
    /// of import failures is coalesced into one re-map instead of re-mapping
    /// the window once per failure (QS-01).
    @ObservationIgnored private(set) var retargetCount = 0
    /// The same tasks in a reference box, so a window dropped mid-fill can
    /// cancel them from `deinit` (a `@MainActor`-isolated dictionary cannot be
    /// read there). Entries are removed when a load settles or when a retarget
    /// drops its identity, so the box stays bounded by the loads the window
    /// still owns.
    private let loadTasks = LoadTasks()

    /// Symmetric window: `radius` images before and after current.
    ///
    /// Position-addressed convenience: identities are synthesized from the
    /// index (`"#0"`, `"#1"`, …). Use the identity initializer when the window
    /// must survive a projection change (see `retarget(ids:)`).
    public convenience init(radius: Int, count: Int, loader: @escaping (Int) async -> CGImage?) {
        self.init(policy: WindowPolicy(radius: radius), ids: Self.syntheticIDs(count),
                  loader: Self.positionalLoader(loader))
    }

    /// Asymmetric window: `behind` images before current, `ahead` after.
    public convenience init(behind: Int, ahead: Int, count: Int, loader: @escaping (Int) async -> CGImage?) {
        self.init(policy: WindowPolicy(behind: behind, ahead: ahead), ids: Self.syntheticIDs(count),
                  loader: Self.positionalLoader(loader))
    }

    /// Tiered window: see the type doc for `reducedLoader`/`isOutsideFullTier`.
    convenience init(behind: Int, ahead: Int, count: Int,
                     loader: @escaping (Int) async -> CGImage?,
                     reducedLoader: @escaping (Int) async -> CGImage?,
                     isOutsideFullTier: @escaping (Int, Int) -> Bool) {
        self.init(policy: WindowPolicy(behind: behind, ahead: ahead), ids: Self.syntheticIDs(count),
                  loader: Self.positionalLoader(loader),
                  reducedLoader: Self.positionalLoader(reducedLoader),
                  isOutsideFullTier: isOutsideFullTier)
    }

    /// Identity-addressed window. Every other initializer is a convenience
    /// over this one; `retarget(ids:)` requires identities.
    init(policy: WindowPolicy, ids: [String], loader: @escaping (String) async -> CGImage?,
         reducedLoader: ((String) async -> CGImage?)? = nil,
         isOutsideFullTier: ((Int, Int) -> Bool)? = nil,
         residentCap: Int? = nil) {
        assert(Set(ids).count == ids.count, "ImageWindow identities must be unique")
        self.policy = policy
        self.residentCap = residentCap
        self.ids = ids
        self.loader = loader
        self.reducedLoader = reducedLoader
        self.isOutsideFullTier = isOutsideFullTier
        for (position, id) in ids.enumerated() { positionsByID[id] = position }
    }

    private static func syntheticIDs(_ count: Int) -> [String] {
        (0..<max(0, count)).map { "#\($0)" }
    }

    private static func positionalLoader(_ loader: @escaping (Int) async -> CGImage?) -> (String) async -> CGImage? {
        { id in
            guard let position = Int(id.dropFirst()) else { return nil }
            return await loader(position)
        }
    }

    /// Queues the loader for the identity at `index` (reduced or full per the
    /// tier policy) and publishes the result if that identity is still wanted.
    /// The result lands at the identity's *current* position, so a load that
    /// completes after a `retarget(ids:)` can never populate the wrong slot.
    private func startLoad(_ index: Int) {
        guard index >= 0, index < ids.count else { return }
        let id = ids[index]
        guard !inFlightIDs.contains(id) else { return }
        inFlightIDs.insert(id)
        let useReduced = reducedLoader != nil && (isOutsideFullTier?(index, currentIndex) ?? false)
        let load = useReduced ? (reducedLoader ?? loader) : loader
        nextLoadToken += 1
        let token = nextLoadToken
        loadTokens[id] = token
        let task = Task { [weak self] in
            let image = await load(id)
            guard let self, self.loadTokens[id] == token else { return }
            self.inFlightIDs.remove(id)
            self.taskByID.removeValue(forKey: id)
            self.loadTasks.untrack(id)
            self.loadTokens.removeValue(forKey: id)
            guard let position = self.positionsByID[id] else {
                self.degradedIDs.remove(id)
                self.refreshPendingIDs.remove(id)
                self.upgradeFailedIDs.remove(id)
                return
            }
            let currentKeep = Set(self.policy.window(around: self.currentIndex, count: self.count))
                .union(self.ensuredIndices)
            guard currentKeep.contains(position) else {
                self.degradedIDs.remove(id)
                self.refreshPendingIDs.remove(id)
                self.upgradeFailedIDs.remove(id)
                return
            }
            if let image {
                self.images[position] = image
                // The tier flag describes the bitmap that is actually resident,
                // so it changes with the write, never when the load is queued:
                // clearing it up front made the loupe claim "100%" over the
                // half-size placeholder for the length of the upgrade decode.
                if useReduced {
                    // A half-size success says nothing about the full-res path:
                    // clearing a recorded failure here re-armed the doomed
                    // decode on every tier re-entry (QC-02 follow-up).
                    self.degradedIDs.insert(id)
                } else {
                    self.degradedIDs.remove(id)
                    self.upgradeFailedIDs.remove(id)
                }
            } else if Task.isCancelled {
                // The decode was cancelled before it started (eviction, or a
                // superseded tier) but the identity is wanted again. Retry,
                // otherwise the slot keeps its placeholder until the user
                // happens to scrub away and back.
                self.refreshPendingIDs.remove(id)
                self.startLoad(position)
                return
            }
            // A decode that finished while this load was in flight asked for a
            // retry; the load itself checked the cache before the decode wrote
            // it, so it missed. Re-run now that the cache entry exists.
            if self.refreshPendingIDs.remove(id) != nil, self.images[position] == nil {
                self.startLoad(position)
                return
            }
            if image == nil {
                // A full-resolution attempt that produced nothing is remembered
                // instead of re-armed: retrying it can never succeed until the
                // cache changes (QC-02). The reduced placeholder that is still
                // resident is not a reason to try again.
                if !useReduced { self.upgradeFailedIDs.insert(id) }
            } else if !self.upgradeFailedIDs.contains(id),
                      let isOutsideFullTier = self.isOutsideFullTier,
                      self.degradedIDs.contains(id),
                      !isOutsideFullTier(position, self.currentIndex) {
                // A reduced placeholder that landed after the tier moved must
                // upgrade now: the `setCurrent` pass skipped this index because
                // a load was in flight.
                self.startLoad(position)
            }
        }
        taskByID[id] = task
        loadTasks.track(task, for: id)
    }

    /// True when the identity at `index` has a load in flight.
    private func isInFlight(_ index: Int) -> Bool {
        guard index >= 0, index < ids.count else { return false }
        return inFlightIDs.contains(ids[index])
    }

    /// True when the identity at `index` currently holds a reduced placeholder.
    private func isDegraded(_ index: Int) -> Bool {
        guard index >= 0, index < ids.count else { return false }
        return degradedIDs.contains(ids[index])
    }

    public func setCurrent(_ index: Int) {
        currentIndex = min(max(index, 0), max(count - 1, 0))
        let windowSet = Set(policy.window(around: currentIndex, count: count))
        // Prune before evicting: the eviction pass keeps `ensuredIndices`, so an
        // unbounded ensured set would let images survive the policy window.
        pruneEnsuredIndices(windowSet: windowSet)
        evictOutsideWindow()
        for i in policy.loadOrder(current: currentIndex, count: count)
        where images[i] == nil && !isInFlight(i) {
            startLoad(i)
        }
        // Upgrade pass: indices that entered the full tier (typically the
        // image the user just landed on) re-run at full resolution, so the
        // loupe is always true 1:1 even after a far jump.
        if let isOutsideFullTier {
            for i in windowSet
            where isDegraded(i) && !isOutsideFullTier(i, currentIndex) && !isInFlight(i)
                && !upgradeFailedIDs.contains(ids[i]) {
                startLoad(i)
            }
        }
    }

    /// True when a position is within the residency this window currently
    /// wants: the policy window around the current index, or an index a
    /// visible cell ensured.
    private func isWanted(_ position: Int) -> Bool {
        ensuredIndices.contains(position)
            || policy.window(around: currentIndex, count: count).contains(position)
    }

    /// Re-queues the load for an identity whose decoded preview just landed in
    /// the cache. The import keeps decoding after culling opens (see
    /// `AppState.earlyViewThreshold`), so a slot that loaded before its photo
    /// was decoded would otherwise stay empty until the user scrubbed away and
    /// back. A degraded placeholder in the tier is re-run too: the new cache
    /// entry is exactly the event a failed full-res upgrade was waiting for.
    /// No-op outside this window's residency and for an image that is already
    /// full-resolution.
    ///
    /// A successful full-resolution load and this call are the events that
    /// clear a recorded upgrade failure; a reduced success deliberately does
    /// not (QC-02).
    public func refresh(id: String) {
        upgradeFailedIDs.remove(id)
        guard let position = positionsByID[id], isWanted(position) else { return }
        let wantsUpgrade = degradedIDs.contains(id)
            && !(isOutsideFullTier?(position, currentIndex) ?? true)
        guard images[position] == nil || wantsUpgrade else { return }
        if inFlightIDs.contains(id) {
            refreshPendingIDs.insert(id)
            return
        }
        startLoad(position)
    }

    private var ensuredIndices: Set<Int> = []
    private var ensuredOrder: [Int] = [] // insertion order for LRU bounding

    public func ensureLoaded(indices: [Int]) {
        let validNew = indices.filter { $0 >= 0 && $0 < count }
        for idx in validNew {
            if ensuredIndices.contains(idx) {
                // Move to end to mark recent for LRU
                ensuredOrder.removeAll { $0 == idx }
                ensuredOrder.append(idx)
            } else {
                ensuredIndices.insert(idx)
                ensuredOrder.append(idx)
            }
        }
        let windowSet = Set(policy.window(around: currentIndex, count: count))
        pruneEnsuredIndices(windowSet: windowSet)
        evictOutsideWindow()
        // Only the surviving ensured indices load: the policy window was already
        // queued by `setCurrent`, and a pruned cell must not decode on its way
        // out of the residency bound.
        for i in ensuredIndices where images[i] == nil && !isInFlight(i) {
            startLoad(i)
        }
    }

    /// Replaces the on-screen set with `ids`.
    ///
    /// A lazily-scrolled surface knows its own viewport and the window does
    /// not, so the grid reports it here instead of calling `ensureLoaded` once
    /// per cell. Residency is then exactly the visible viewport plus the policy
    /// window — which is the promise ("bounded by a fixed viewport"), and it
    /// keeps holding on a display whose viewport is larger than any fixed cap.
    /// `ensureLoaded` silently dropped requests that did not fit `residentCap`,
    /// which left cells the user had scrolled to permanently blank.
    ///
    /// Identities, not positions: a filter change or a commit renumbers the grid
    /// under a cell that does not re-appear, and positions would then name the
    /// wrong photos.
    public func setViewport(ids: Set<String>) {
        var positions: Set<Int> = []
        positions.reserveCapacity(ids.count)
        for id in ids {
            if let position = positionsByID[id] { positions.insert(position) }
        }
        ensuredIndices = positions
        ensuredOrder = positions.sorted()
        // Loads for cells that left the viewport are cancelled before eviction
        // by `evictOutsideWindow`, which now walks the in-flight tasks too.
        evictOutsideWindow()
        for i in ensuredOrder where images[i] == nil && !isInFlight(i) {
            startLoad(i)
        }
    }

    /// Evicts every resident image outside `window ∪ ensuredIndices` and
    /// cancels its queued load, so a superseded decode never burns CPU for an
    /// image the user has left behind. Eviction targets come from the tested
    /// `WindowPolicy.toEvict` minus the ensured viewport.
    ///
    /// The cancel pass walks the *tasks*, not `images`: a load that has not
    /// published yet holds no image, so `toEvict` cannot see it, and it is the
    /// only kind that can still be stopped before it decodes. Cancelling from
    /// the resident set alone let a far jump run the whole abandoned window
    /// first while the photo the user asked for waited at the back of the
    /// limiter's FIFO.
    private func evictOutsideWindow() {
        let windowSet = Set(policy.window(around: currentIndex, count: count))
        for (id, task) in taskByID {
            guard let position = positionsByID[id] else { continue }
            if !windowSet.contains(position), !ensuredIndices.contains(position) {
                task.cancel()
            }
        }
        let outside = policy.toEvict(resident: Set(images.keys), current: currentIndex, count: count)
        for i in outside where !ensuredIndices.contains(i) {
            images.removeValue(forKey: i)
            guard ids.indices.contains(i) else { continue }
            let id = ids[i]
            degradedIDs.remove(id)
            refreshPendingIDs.remove(id)
            upgradeFailedIDs.remove(id)
            // Cancel, but leave the in-flight marker and token to the task
            // itself. The decode cannot be interrupted once it starts, so
            // dropping the marker here would let the same identity decode twice
            // at once and made `waitUntilSettled` return while work was running.
            taskByID[id]?.cancel()
        }
    }

    /// Retargets the window at a new ordered identity list, preserving every
    /// resident image, degraded flag and in-flight load whose identity
    /// survives. Only the position mapping changes — the loaders are addressed
    /// by identity, so they stay valid.
    ///
    /// Callers use this instead of building a new window when the projection
    /// changes (filter switch, flag drop-out, commit): a rebuild would discard
    /// every decoded image and re-decode the whole window. Follow it with
    /// `setCurrent` (AppState's `syncWindows` does) to apply the policy over
    /// the new order.
    public func retarget(ids newIDs: [String]) {
        let oldIDs = ids
        guard newIDs != oldIDs else { return }
        retargetCount += 1
        assert(Set(newIDs).count == newIDs.count, "ImageWindow identities must be unique")
        let currentID = oldIDs.indices.contains(currentIndex) ? oldIDs[currentIndex] : nil

        var newPositions: [String: Int] = [:]
        newPositions.reserveCapacity(newIDs.count)
        for (position, id) in newIDs.enumerated() { newPositions[id] = position }

        // Work and flags for identities that left the projection are dropped.
        // The task's completion cannot do its own untracking: the token guard
        // above returns early once the token is gone, so the box entry is
        // released here (a retained handle would live until `deinit`).
        for id in taskByID.keys where newPositions[id] == nil {
            taskByID.removeValue(forKey: id)?.cancel()
            loadTasks.untrack(id)
            loadTokens.removeValue(forKey: id)
        }
        inFlightIDs.formIntersection(newPositions.keys)
        degradedIDs.formIntersection(newPositions.keys)
        refreshPendingIDs.formIntersection(newPositions.keys)
        // Deliberately not cleared: a filter switch cannot change the cache,
        // so it must not re-arm a doomed decode (QC-02 correction).
        upgradeFailedIDs.formIntersection(newPositions.keys)

        // Resident images follow their identity to its new position.
        var remapped: [Int: CGImage] = [:]
        for (oldPosition, image) in images {
            guard oldIDs.indices.contains(oldPosition),
                  let position = newPositions[oldIDs[oldPosition]] else { continue }
            remapped[position] = image
        }
        images = remapped
        ids = newIDs
        positionsByID = newPositions
        remapEnsuredIndices(oldIDs: oldIDs, newPositions: newPositions)

        if let currentID, let position = newPositions[currentID] {
            currentIndex = position
        } else {
            currentIndex = min(max(currentIndex, 0), max(count - 1, 0))
        }
        evictOutsideWindow()
    }

    /// `ensuredIndices` holds positions in the old order, so it is remapped
    /// through identity alongside the images (entries whose identity left the
    /// projection are dropped).
    private func remapEnsuredIndices(oldIDs: [String], newPositions: [String: Int]) {
        var remapped: Set<Int> = []
        var remappedOrder: [Int] = []
        for oldPosition in ensuredOrder {
            guard oldIDs.indices.contains(oldPosition),
                  let position = newPositions[oldIDs[oldPosition]] else { continue }
            remapped.insert(position)
            remappedOrder.append(position)
        }
        ensuredIndices = remapped
        ensuredOrder = remappedOrder
    }

    /// Bounds `ensuredIndices`: the policy window always survives, and beyond it
    /// only the most recently ensured positions do, up to the cap. Without a
    /// cap the ensured set grows monotonically and retains thumbnails for the
    /// whole shoot; with the grid's `residentCap` it holds a fixed viewport.
    private func pruneEnsuredIndices(windowSet: Set<Int>) {
        let maxViewport = 40
        let budget = residentCap.map { max(0, $0 - windowSet.count) } ?? maxViewport
        let keep = windowSet.union(ensuredOrder.suffix(budget))
        ensuredIndices = ensuredIndices.filter { keep.contains($0) && $0 >= 0 && $0 < count }
        ensuredOrder = ensuredOrder.filter { ensuredIndices.contains($0) }
    }

    public func image(at index: Int) -> CGImage? { images[index] }

    /// True when the resident image at `index` is the full-resolution decode
    /// rather than a reduced placeholder. The loupe uses this to label what it
    /// is actually showing instead of claiming 1:1 over a half-size preview.
    public func isFullResolution(at index: Int) -> Bool {
        guard images[index] != nil else { return false }
        return !isDegraded(index)
    }

    /// Awaits until all in-flight loads settle, the optional timeout
    /// expires, or the caller is cancelled (used by tests).
    public func waitUntilSettled(timeout: TimeInterval? = nil) async {
        let deadline = timeout.map { Date().addingTimeInterval($0) }
        while !inFlightIDs.isEmpty {
            if let deadline, Date() >= deadline { return }
            do { try await Task.sleep(nanoseconds: 5_000_000) }
            catch { return }   // cancelled: stop waiting
        }
    }

    /// A window that is dropped mid-fill must not keep decoding: its results
    /// can never be shown, and the queued loads (the display window queues its
    /// whole extent `current`-first) would keep holding decode-limiter slots
    /// and CPU while the session that replaced it is starting.
    deinit {
        loadTasks.cancelAll()
    }

    // MARK: App factories

    /// Filmstrip window: bounded radius, 320px thumbnails. Cells call
    /// `ensureLoaded` as they appear, so a cell scrolled past the window shows
    /// a placeholder only until its own load lands — and memory stays bounded
    /// by the window, not by the shoot.
    public static func thumbnails(files: [SessionFile], cache: ImageCacheStore) -> ImageWindow {
        ImageWindow(policy: WindowPolicy(radius: Self.stripRadius),
                    ids: files.map(\.id),
                    loader: thumbnailLoader(byID: filesByID(files), cache: cache),
                    residentCap: Self.stripResidentCap)
    }

    /// Grid window: residency is the viewport the grid reports through
    /// `setViewport`, plus the policy window (radius 0 = the current slot).
    /// Loading stays lazy — no `setCurrent` — so only the cells that appear are
    /// decoded rather than the whole shoot at import time.
    ///
    /// No `residentCap`: a fixed cap could be smaller than the visible viewport
    /// on a large display, and anything pruned out of the viewport was evicted
    /// and never requested again (the cell's task had already run), leaving
    /// grey tiles. The viewport is the bound.
    public static func gridThumbnails(files: [SessionFile], cache: ImageCacheStore) -> ImageWindow {
        ImageWindow(policy: WindowPolicy(radius: 0),
                    ids: files.map(\.id),
                    loader: thumbnailLoader(byID: filesByID(files), cache: cache))
    }

    /// Filmstrip window extent (see `thumbnails`).
    nonisolated static var stripRadius: Int { 30 }

    /// Resident-thumbnail cap for the strip: its preload window plus room for
    /// the cells a user scrolls to beyond it.
    ///
    /// The slack is load-bearing, not decoration: `pruneEnsuredIndices` gives
    /// out-of-window ensured cells `cap - window` slots, so a cap equal to the
    /// window (61) made that budget zero and silently dropped every
    /// `ensureLoaded` for a cell the user had scrolled to, leaving permanent
    /// placeholders.
    nonisolated static var stripScrollSlack: Int { 20 }
    nonisolated static var stripResidentCap: Int { 2 * stripRadius + 1 + stripScrollSlack }

    private static func filesByID(_ files: [SessionFile]) -> [String: SessionFile] {
        var byID: [String: SessionFile] = [:]
        byID.reserveCapacity(files.count)
        for file in files { byID[file.id] = file }
        return byID
    }

    /// Identity-addressed thumbnail loader, so a `retarget(ids:)` never leaves
    /// it holding a stale position → file mapping.
    private static func thumbnailLoader(byID: [String: SessionFile],
                                        cache: ImageCacheStore) -> (String) async -> CGImage? {
        { id in
            guard let file = byID[id] else { return nil }
            let url = try? cache.cacheURL(for: file)
            return await detachedUnlessCancelled(priority: .utility) {
                await thumbnailDecodeLimiter.withSlot {
                    guard !Task.isCancelled else { return nil }
                    return decodeJPEG(at: url, maxPixelSize: 320)
                }
            }
        }
    }

    /// A detached task whose cancellation follows its caller's. `Task.detached`
    /// alone breaks that link, which made every `Task.isCancelled` check inside a
    /// decode unreachable: a superseded scrub kept its limiter slot and decoded
    /// an image the user had already left.
    private static func detachedUnlessCancelled<T: Sendable>(
        priority: TaskPriority, _ work: @escaping @Sendable () async -> T) async -> T {
        let task = Task.detached(priority: priority) { await work() }
        return await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
    }

    /// Main-viewer window with a full-resolution tier: the current image
    /// plus `displayFullResBehind` behind / `displayFullResAhead` ahead
    /// (defaults −5 … +10, 16 images) decodes at FULL resolution, so the
    /// Space loupe's "100%" is genuine source-pixel 1:1 at any image size
    /// and scrubbing within the tier is instant. The rest of the window
    /// extent (`displayExtentBehind`/`displayExtentAhead`, −10 … +20) is
    /// pre-loaded at HALF size (DCT-subsampled, ~25-70 ms and ~4× less
    /// memory) and upgrades to full-res the moment it enters the tier —
    /// i.e. when the user lands on it. Images beyond the extent fall back
    /// to the filmstrip thumb and decode full-res on landing.
    ///
    /// Memory is bounded by the window extent, never by shoot size: 16
    /// full-res + 15 half-size 20 MP images ≈ 1.2 GB fresh (fits 8 GB machines
    /// for typical shoots), rising toward ≈1.9 GB once scrubbed across the
    /// window because a visited image stays full-res until evicted — every one
    /// of the 31 slots, i.e. ≈4.2 GB at 45 MP at 3 bytes per pixel (ImageIO can
    /// return 4, so budget ≈5.6 GB). The tier is tunable via
    /// `defaults write com.quickcull.app displayFullResBehind N` /
    /// `displayFullResAhead N`. Decodes share a gate so a fill never fires
    /// many parallel ~100+ MB decodes at once.
    public static func display(files: [SessionFile], cache: ImageCacheStore) -> ImageWindow {
        let fullBehind = Self.displayFullResBehind
        let fullAhead = Self.displayFullResAhead
        let byID = filesByID(files)
        return ImageWindow(policy: WindowPolicy(behind: Self.displayExtentBehind,
                                                ahead: Self.displayExtentAhead),
                           ids: files.map(\.id),
                           loader: { id in
            guard let file = byID[id] else { return nil }
            guard let url = try? cache.cacheURL(for: file) else { return nil }
            // A full-res 20-45 MP decode takes ~100-400 ms; run it off the
            // main actor (detached task) and throttle it through the shared
            // gate so concurrent fills stay bounded.
            return await detachedUnlessCancelled(priority: .userInitiated) {
                await displayDecodeLimiter.withSlot {
                    guard !Task.isCancelled else { return nil }
                    guard FileManager.default.fileExists(atPath: url.path) else { return nil }
                    return loadJPEGFullRes(at: url)
                }
            }
        },
        reducedLoader: { id in
            guard let file = byID[id] else { return nil }
            guard let url = try? cache.cacheURL(for: file) else { return nil }
            return await detachedUnlessCancelled(priority: .utility) {
                await displayDecodeLimiter.withSlot {
                    guard !Task.isCancelled else { return nil }
                    guard FileManager.default.fileExists(atPath: url.path) else { return nil }
                    return loadJPEGHalfRes(at: url)
                }
            }
        },
        isOutsideFullTier: { index, current in
            index < current - fullBehind || index > current + fullAhead
        })
    }
    /// Window extent kept resident for the main viewer (see `display`).
    /// The full-res tier (knobs above) sits inside this extent; the outer
    /// ring holds half-size placeholders.
    nonisolated static var displayExtentBehind: Int { 10 }
    nonisolated static var displayExtentAhead: Int { 20 }

    /// Full-res tier behind the current image (see `display`). Hidden
    /// override: `defaults write com.quickcull.app displayFullResBehind N`, clamped
    /// to the window extent so a typo cannot decode the whole window full-res.
    nonisolated static var displayFullResBehind: Int {
        let n = UserDefaults.standard.integer(forKey: "displayFullResBehind")
        return min(n > 0 ? n : 5, displayExtentBehind)
    }

    /// Full-res tier ahead of the current image (see `display`). Hidden
    /// override: `defaults write com.quickcull.app displayFullResAhead N`, clamped
    /// to the window extent.
    nonisolated static var displayFullResAhead: Int {
        let n = UserDefaults.standard.integer(forKey: "displayFullResAhead")
        return min(n > 0 ? n : 10, displayExtentAhead)
    }

    /// Half-size decode of a cached JPEG: asks the thumbnail API for half
    /// the long edge, which ImageIO serves with DCT subsampling (~25-70 ms
    /// for a 20 MP entry vs ~144 ms full, at ~1/4 of the bitmap memory).
    /// Used for the outer window ring; upgraded to full-res on landing.
    nonisolated static func loadJPEGHalfRes(at url: URL?) -> CGImage? {
        guard let longEdge = jpegLongEdge(at: url) else { return nil }
        return decodeJPEG(at: url, maxPixelSize: longEdge / 2)
    }

    /// Full-resolution decode of a cached JPEG: reads the JPEG's own header
    /// dimensions and asks the thumbnail API for exactly that long edge, so
    /// nothing is ever downsampled. Cache JPEGs are already upright (no EXIF
    /// orientation tag), so `WithTransform` is a no-op kept for symmetry with
    /// the thumbnail path. CPU-bound, so callers run it off the main actor.
    nonisolated static func loadJPEGFullRes(at url: URL?) -> CGImage? {
        guard let longEdge = jpegLongEdge(at: url) else { return nil }
        return decodeJPEG(at: url, maxPixelSize: longEdge)
    }

    /// Downsamples a cached JPEG (thumbnail API = memory-bounded). Decoding
    /// is CPU-bound (tens to hundreds of ms for a 45 MP cache entry), so
    /// callers run this off the main actor via a detached task.
    nonisolated private static func decodeJPEG(at url: URL?, maxPixelSize: Int) -> CGImage? {
        guard let url,
              let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
            kCGImageSourceCreateThumbnailWithTransform: true,
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }

    /// Reads a cached JPEG's own header dimensions (header only, no pixel
    /// decode) and returns the long edge, or nil when unreadable.
    nonisolated private static func jpegLongEdge(at url: URL?) -> Int? {
        guard let url,
              let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = props[kCGImagePropertyPixelWidth] as? Int,
              let height = props[kCGImagePropertyPixelHeight] as? Int,
              width > 0, height > 0 else { return nil }
        return max(width, height)
    }
}

/// The load tasks a window owns, boxed so `deinit` can cancel them: the
/// window's own bookkeeping is main-actor isolated and unreadable there. The
/// lock covers the deinit read; while the window is alive only the main actor
/// mutates it.
private final class LoadTasks: @unchecked Sendable {
    private let lock = NSLock()
    private var tasks: [String: Task<Void, Never>] = [:]

    func track(_ task: Task<Void, Never>, for id: String) {
        lock.lock(); tasks[id] = task; lock.unlock()
    }

    func untrack(_ id: String) {
        lock.lock(); tasks.removeValue(forKey: id); lock.unlock()
    }

    func cancelAll() {
        lock.lock()
        let all = Array(tasks.values)
        tasks.removeAll()
        lock.unlock()
        for task in all { task.cancel() }
    }
}

/// Bounds concurrent full-res display decodes across all `ImageWindow.display`
/// windows. One process-wide limiter so a window rebuild never starts a second
/// parallel fill, and a fill never decodes 61 ~180 MB images at once. Waiters
/// suspend rather than block a cooperative-pool thread, and a superseded load
/// (cancelled by eviction or retarget) skips its decode when it reaches the
/// front of the queue. FIFO order is approximate under contention, which is
/// fine: `loadOrder` already queues the current image first.
private let displayDecodeLimiter = DecodeLimiter(limit: 3)

/// Bounds thumbnail decodes. The strip and the grid can queue many small
/// decodes at once; a small limit keeps them from crowding the same pool the
/// display work uses.
private let thumbnailDecodeLimiter = DecodeLimiter(limit: 4)
