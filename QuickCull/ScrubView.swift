import AppKit
import SwiftUI
import QuickCullCore

struct ScrubView: View {
    @Environment(AppState.self) private var appState
    @State private var showCommitConfirm = false
    @State private var showCommitFailures = false
    @State private var showNewSessionConfirm = false
    @State private var showMoveConfirm = false
    @State private var showMoveFailures = false
    // Zoom persists across images while staying in single-view mode, but
    // resets when leaving single (to grid) so a grid round-trip never
    // restores a stale 200% zoom. Hoisted here because ImageDisplayView is
    // recreated on viewMode toggle.
    @State private var zoomScale: CGFloat = 1
    @State private var zoomLastScale: CGFloat = 1
    @State private var zoomOffset: CGSize = .zero
    @State private var zoomLastOffset: CGSize = .zero
    @State private var hudVisible = false // hidden by default, Single only

    var body: some View {
        VStack(spacing: 0) {
            if !appState.importFailures.isEmpty {
                ImportFailuresBanner(failures: appState.importFailures,
                                     notDecoded: appState.importNotDecodedFiles,
                                     onDismiss: { appState.dismissImportFailures() })
            }
            // zIndex lifts the control bar above its later VStack siblings
            // (ImageDisplayView/GridView/Filmstrip). Without it, the
            // DropdownMenu panels — which overhang below the bar's bounds —
            // are drawn UNDER those siblings: invisible, and every click on
            // a panel item lands on the image/grid area instead
            // ("nothing happens" on Trash/Move). zIndex orders the whole
            // controlBar subtree above the siblings that follow it here.
            controlBar
                .zIndex(1)
            if appState.viewMode == .grid {
                GridView()
            } else {
                ImageDisplayView(
                    zoomScale: $zoomScale,
                    zoomLastScale: $zoomLastScale,
                    zoomOffset: $zoomOffset,
                    zoomLastOffset: $zoomLastOffset,
                    hudVisible: $hudVisible
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                Divider()
                FilmstripView()
            }
        }
        .frame(maxHeight: .infinity, alignment: .top)
        // File ▸ New Session (menu bar) routes here via the focused value,
        // presenting the confirmation in this window. Publishing nil while a
        // commit or move is in flight disables the command (see QuickCullApp):
        // tearing the session down mid-commit would leave the in-flight
        // completion writing state for a session that no longer exists.
        .focusedSceneValue(\.newSessionAction, newSessionAction)
        // The pending Trash/Move set is app-wide but the alert is per-window:
        // closing the window that opened it would otherwise leave the slot
        // taken with no dialog left to clear it, disabling Trash/Move in
        // every remaining window until relaunch. Only this window's own
        // pending alert cancels here (`show*` is per-window state).
        .onDisappear {
            if showCommitConfirm { appState.cancelCommit() }
            if showMoveConfirm { appState.cancelMove() }
        }
        .alert("Move \(appState.pendingCommitCount) \(appState.pendingCommitColor?.displayName ?? "flagged") file(s) to Trash?",
               isPresented: $showCommitConfirm) {
            Button("Move to Trash", role: .destructive) {
                Task { await appState.confirmCommit() }
            }
            Button("Cancel", role: .cancel) { appState.cancelCommit() }
        } message: {
            Text("Flagged files will be removed from this session. Scrubbing continues with the rest.")
        }
        .alert("Could not move \(appState.commitFailures.count) \(appState.lastCommitColor?.displayName ?? "flagged") file(s) to Trash",
               isPresented: $showCommitFailures) {
            Button("OK", role: .cancel) { }
        } message: {
            Text("The remaining files keep their flags. You may need to grant file access in System Settings.")
        }
        .alert("Move \(appState.pendingMoveCount) \(appState.pendingMoveColor?.displayName ?? "flagged") file(s) to \"\(appState.pendingMoveDestination?.lastPathComponent ?? "")\"?",
               isPresented: $showMoveConfirm) {
            Button("Move", role: .none) {
                Task { await appState.confirmMove() }
            }
            Button("Cancel", role: .cancel) { appState.cancelMove() }
        } message: {
            Text("Flagged files will be moved to the selected folder and removed from this session. Scrubbing continues with the rest.")
        }
        .alert("Could not move \(appState.moveFailures.count) \(appState.lastMoveColor?.displayName ?? "flagged") file(s)",
               isPresented: $showMoveFailures) {
            Button("OK", role: .cancel) { }
        } message: {
            Text("The remaining files keep their flags. You may need to grant file access in System Settings, or choose a writable folder.")
        }
        .alert("Start new session?", isPresented: $showNewSessionConfirm) {
            Button("Start New Session", role: .destructive) { appState.startNewSession() }
            Button("Cancel", role: .cancel) { }
        } message: {
            Text("This discards the current session, including flagged photos, and clears the decode cache.")
        }
        .onChange(of: appState.commitFailureRevision) {
            if !appState.commitFailures.isEmpty { showCommitFailures = true }
        }
        .onChange(of: appState.moveFailureRevision) {
            if !appState.moveFailures.isEmpty { showMoveFailures = true }
        }
        .onChange(of: appState.phase) { _, newPhase in
            // New import or empty session: reset zoom to fit so a stale 200% does not surprise the next shoot.
            if newPhase == .empty || isDecoding(newPhase) {
                zoomScale = 1
                zoomLastScale = 1
                zoomOffset = .zero
                zoomLastOffset = .zero
                hudVisible = false
            }
        }
        .onChange(of: appState.viewMode) { oldMode, newMode in
            // Grid round-trip must not restore zoom: zoom persists only while staying in single.
            // Reset zoom on any toggle so Single→Grid→Single lands at fit.
            // hudVisible is preserved across viewMode changes (user expects metadata to stay visible).
            if oldMode != newMode {
                zoomScale = 1
                zoomLastScale = 1
                zoomOffset = .zero
                zoomLastOffset = .zero
            }
        }
    }

    private func isDecoding(_ phase: AppPhase) -> Bool {
        if case .decoding = phase { return true }
        return false
    }

    /// `File ▸ New Session` is withheld while a commit or move is in flight.
    private var newSessionAction: (() -> Void)? {
        // The pending counts are part of the guard as well: presenting another
        // alert dismisses the Trash/Move one without running either button, and
        // its app-wide slot would stay taken with no dialog left to clear it.
        guard !appState.isCommitting, !appState.isMoving,
              appState.pendingCommitCount == 0, appState.pendingMoveCount == 0 else { return nil }
        return { showNewSessionConfirm = true }
    }

    /// View-mode/filter segmented pickers, the metadata toggle (at the end
    /// of the pickers group), and all action buttons (trash, move; New
    /// Session lives in the menu bar's File menu).
    /// They live here (not in the window toolbar) so the toolbar stays
    /// narrow enough to never overflow into the chevron: on macOS 26 a
    /// SwiftUI toolbar item crossing the overflow threshold during a
    /// resize trips an AppKit constraint-pass guard
    /// ("Update Constraints in Window pass" > view count) and crashes
    /// the app (EXC_BREAKPOINT in _postWindowNeedsUpdateConstraints).
    ///
    /// Width strategy: `ViewThatFits` shows the one-row bar when it fits,
    /// otherwise the two-row fallback. This matters because segmented
    /// pickers refuse to compress: in a single-row bar at a narrow window,
    /// SwiftUI would crush the text buttons into unreadable slivers and
    /// clip the last one off-window. The two-row bar (pickers on top,
    /// actions below) keeps every control at its natural size down to the
    /// window's minimum width (900pt).
    ///
    /// Each candidate fixes its own height (40pt one row, 72pt two rows)
    /// with the padding inside: without a fixed height the bar is
    /// vertically flexible, so the enclosing VStack stretches it and the
    /// controls float with empty space above and below.
    private var controlBar: some View {
        ViewThatFits(in: .horizontal) {
            singleRowBar
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .frame(height: 40)
            twoRowBar
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .frame(height: 72)
        }
    }

    /// Common control height for the bar's controls: matches the segmented
    /// view-mode picker's natural 24pt so the filter group, metadata toggle,
    /// and trash/move dropdowns all align.
    private static let barControlHeight: CGFloat = 24

    private var singleRowBar: some View {
        HStack(spacing: 12) {
            viewModePicker
            filterLabel
            filterPicker
            decodingChip
            metadataButton
            Spacer()
            actionButtons
        }
    }

    private var twoRowBar: some View {
        VStack(spacing: 8) {
            HStack(spacing: 12) {
                viewModePicker
                filterLabel
                filterPicker
                decodingChip
                metadataButton
                Spacer()
            }
            // Actions anchored left, aligned under the pickers above.
            HStack(spacing: 12) {
                actionButtons
                Spacer()
            }
        }
    }

    /// Decode progress shown only when culling opened before the shoot was
    /// fully decoded (see `AppState.backgroundDecodeProgress`). Photos whose
    /// full-size preview is not cached yet show the viewer's loading state,
    /// so this is what explains the wait and says when it is over.
    @ViewBuilder
    private var decodingChip: some View {
        if let progress = appState.backgroundDecodeProgress {
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                Text("Decoding \(progress.completed) of \(progress.total)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                    .fixedSize()
            }
            .frame(height: Self.barControlHeight)
            .help("The rest of the shoot is still decoding; those photos fill in as they land")
            .accessibilityElement(children: .combine)
            .accessibilityLabel("Decoding \(progress.completed) of \(progress.total)")
        }
    }

    /// Per-color flag counts, computed once per read. Each `flaggedCount`
    /// call scans the flags dictionary; the bar previously issued ~10 scans
    /// per render (filter picker + both dropdowns).
    @MainActor
    private struct FlagCounts {
        let red: Int
        let yellow: Int
        let green: Int
        let all: Int
        let unflagged: Int

        init(_ session: Session?) {
            red = session?.flaggedCount(.red) ?? 0
            yellow = session?.flaggedCount(.yellow) ?? 0
            green = session?.flaggedCount(.green) ?? 0
            all = session?.flaggedCount() ?? 0
            unflagged = session.map { $0.totalCount - $0.flaggedCount() } ?? 0
        }
    }

    private var flagCounts: FlagCounts { FlagCounts(appState.session) }

    private var viewModePicker: some View {
        Picker("View", selection: Binding(
            get: { appState.viewMode },
            set: { appState.setViewMode($0) }
        )) {
            Image(systemName: "rectangle")
                .tag(AppState.ViewMode.scrub)
                .accessibilityLabel("Single")
            Image(systemName: "rectangle.split.2x1")
                .tag(AppState.ViewMode.split)
                .accessibilityLabel("Split")
            Image(systemName: "square.grid.2x2")
                .tag(AppState.ViewMode.grid)
                .accessibilityLabel("Grid")
        }
        .pickerStyle(.segmented)
        .fontWeight(.light)
        .disabled(appState.isCommitting || appState.isMoving)
    }

    /// "Filter" caption to the left of the filter segments, matching the
    /// view-mode picker's label treatment.
    private var filterLabel: some View {
        Text("Filter")
            .fontWeight(.light)
            .frame(height: Self.barControlHeight, alignment: .center)
    }

    /// Multi-select filter segments: either All, or any combination of
    /// red/yellow/green/unflagged. A segmented Picker is single-select, so
    /// these are plain buttons styled to sit alongside the view-mode picker;
    /// selected segments highlight light blue (accent color).
    private var filterPicker: some View {
        let counts = flagCounts
        let filter = appState.session?.filter ?? .all
        return HStack(spacing: 2) {
            filterSegment(selected: filter.isEmpty, accessibility: "All") {
                appState.setFilter(.all)
            } label: {
                Text("All")
            }
            filterSegment(selected: filter.contains(.red),
                          accessibility: "Red (\(counts.red))") {
                toggleFilterComponent(.red)
            } label: {
                FlagColor.red.segmentDot
            }
            filterSegment(selected: filter.contains(.yellow),
                          accessibility: "Yellow (\(counts.yellow))") {
                toggleFilterComponent(.yellow)
            } label: {
                FlagColor.yellow.segmentDot
            }
            filterSegment(selected: filter.contains(.green),
                          accessibility: "Green (\(counts.green))") {
                toggleFilterComponent(.green)
            } label: {
                FlagColor.green.segmentDot
            }
            filterSegment(selected: filter.contains(.keepers),
                          accessibility: "Unflagged (\(counts.unflagged))") {
                toggleFilterComponent(.keepers)
            } label: {
                Image(systemName: "flag")
            }
        }
        .padding(2)
        .frame(height: Self.barControlHeight)
        .background(RoundedRectangle(cornerRadius: 6).fill(.quaternary))
        .fontWeight(.light)
        .disabled(appState.isCommitting || appState.isMoving)
    }

    /// One filter segment: a plain button with a light-blue highlight when
    /// its filter component is part of the active combination.
    private func filterSegment<Content: View>(
        selected: Bool,
        accessibility: String,
        action: @escaping () -> Void,
        @ViewBuilder label: () -> Content
    ) -> some View {
        Button(action: action) {
            label()
                .padding(.horizontal, 9)
                .padding(.vertical, 2)
                // Uniform segment fill height: a text segment ("All") and a
                // dot segment highlight to the same rounded rectangle.
                .frame(minHeight: Self.barControlHeight - 4)
                .background(
                    RoundedRectangle(cornerRadius: 5)
                        .fill(selected ? Color.accentColor.opacity(0.28) : Color.clear)
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(accessibility)
        // A coloured dot is the selected state to the eye; VoiceOver needs it
        // stated.
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    /// Multi-select toggle: tapping a component adds/removes it from the
    /// active combination; deselecting the last component returns to All
    /// (the invariant: either All, or a non-empty combination).
    private func toggleFilterComponent(_ component: CullFilter) {
        guard let session = appState.session else { return }
        var next = session.filter
        if next.isEmpty {
            next = component
        } else if next == component {
            next = []
        } else if next.contains(component) {
            next.remove(component)
        } else {
            next.insert(component)
        }
        appState.setFilter(next)
    }

    /// Visible face for the bar's single-icon buttons (metadata, trash,
    /// move): the default bordered bezel hugs the glyph, which read visually
    /// smaller than the segmented picker and filter group even at the same
    /// frame height. A quaternary rounded rect at the shared control height
    /// matches the filter group's fill so every control reads the same size.
    private struct BarIconFace: ViewModifier {
        func body(content: Content) -> some View {
            content
                .padding(.horizontal, 8)
                .frame(height: ScrubView.barControlHeight)
                .background(RoundedRectangle(cornerRadius: 5).fill(.quaternary))
                .contentShape(Rectangle())
        }
    }

    /// Metadata HUD toggle. Sits at the end of the pickers group (after the
    /// filter segments), separate from the commit/move actions.
    private var metadataButton: some View {
        Button {
            hudVisible.toggle()
        } label: {
            Image(systemName: "info.circle")
                .modifier(BarIconFace())
        }
        .buttonStyle(.plain)
        .fontWeight(.light)
        .help(hudVisible ? "Hide metadata" : "Show metadata")
        .accessibilityLabel("Toggle metadata")
        .disabled(appState.isCommitting || appState.isMoving)
    }

    @ViewBuilder
    private var actionButtons: some View {
        let counts = flagCounts
        // A pending dialog in any window disables the menus everywhere: the
        // request slot is app-wide, and a second request would swap the set
        // the open dialog already named.
        let busy = appState.isCommitting || appState.isMoving
            || appState.pendingCommitCount > 0 || appState.pendingMoveCount > 0
        DropdownMenu(items: [
            .init("Trash R (\(counts.red))", key: "trash.red", destructive: true,
                  disabled: counts.red == 0 || busy,
                  icon: "circle.fill", iconColor: .red) {
                if appState.requestCommit(color: .red) { showCommitConfirm = true }
            },
            .init("Trash Y (\(counts.yellow))", key: "trash.yellow", destructive: true,
                  disabled: counts.yellow == 0 || busy,
                  icon: "circle.fill", iconColor: .yellow) {
                if appState.requestCommit(color: .yellow) { showCommitConfirm = true }
            },
            .init("Trash G (\(counts.green))", key: "trash.green", destructive: true,
                  disabled: counts.green == 0 || busy,
                  icon: "circle.fill", iconColor: .green) {
                if appState.requestCommit(color: .green) { showCommitConfirm = true }
            },
            .init("Trash All Flagged (\(counts.all))", key: "trash.all", destructive: true,
                  disabled: counts.all == 0 || busy,
                  icon: "circle.fill") {
                if appState.requestCommit(color: nil) { showCommitConfirm = true }
            },
        ]) {
            Group {
                if appState.isCommitting {
                    ProgressView().controlSize(.small)
                } else {
                    Image(systemName: "trash")
                }
            }
            .modifier(BarIconFace())
        }
        .disabled(busy)
        .help("Move flagged to trash")
        .accessibilityLabel("Trash flagged photos")
        .accessibilityValue("\(counts.all) flagged")
        DropdownMenu(items: [
            .init("Move R (\(counts.red))", key: "move.red",
                  disabled: counts.red == 0 || busy,
                  icon: "circle.fill", iconColor: .red) {
                if let dest = chooseMoveDestination() {
                    if appState.requestMove(to: dest, color: .red) { showMoveConfirm = true }
                }
            },
            .init("Move Y (\(counts.yellow))", key: "move.yellow",
                  disabled: counts.yellow == 0 || busy,
                  icon: "circle.fill", iconColor: .yellow) {
                if let dest = chooseMoveDestination() {
                    if appState.requestMove(to: dest, color: .yellow) { showMoveConfirm = true }
                }
            },
            .init("Move G (\(counts.green))", key: "move.green",
                  disabled: counts.green == 0 || busy,
                  icon: "circle.fill", iconColor: .green) {
                if let dest = chooseMoveDestination() {
                    if appState.requestMove(to: dest, color: .green) { showMoveConfirm = true }
                }
            },
            .init("Move All Flagged (\(counts.all))", key: "move.all",
                  disabled: counts.all == 0 || busy,
                  icon: "circle.fill") {
                if let dest = chooseMoveDestination() {
                    if appState.requestMove(to: dest, color: nil) { showMoveConfirm = true }
                }
            },
        ]) {
            Group {
                if appState.isMoving {
                    ProgressView().controlSize(.small)
                } else {
                    Image(systemName: "folder")
                }
            }
            .modifier(BarIconFace())
        }
        .disabled(busy)
        .help("Move flagged to folder…")
        .accessibilityLabel("Move flagged photos to a folder")
        .accessibilityValue("\(counts.all) flagged")
    }

    private func chooseMoveDestination() -> URL? {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "Move"
        panel.message = "Choose a folder to move flagged images to"
        return panel.runModal() == .OK ? panel.url : nil
    }
}
