//
//  MainWindow.swift
//  Beaver
//

import SwiftUI
import UniformTypeIdentifiers

/// Root content view. NavigationSplitView with Sessions sidebar and a
/// per-feature detail area (Log feed / Storages). Bottom command bar
/// spans the whole window via `.safeAreaInset`.
struct MainWindow: View {
    @Environment(AppEnvironment.self) private var env
    @Environment(ToastCenter.self) private var toasts

    @State private var showingImporter = false
    @State private var showingExporter = false
    @State private var showingExportChoice = false
    @State private var exportDocument: JSONExportDocument?
    @State private var showingBookmarks = false
    @State private var bookmarksSnapshot: [BookmarkedEvent] = []
    @State private var showingAgentPanel = false
    @State private var agentActivity: AgentActivityViewModel?
    @State private var showingTimeJump = false
    /// A request's start time waiting for the Log feed to mount, from
    /// Network's "Show in Log feed". See `detail`.
    @State private var pendingLogFeedJump: Date?
    /// Every session row, newest first: the toolbar's device badge and
    /// device menu read it.
    @State private var sessions: [Session] = []

    /// Per-session view-models, owned here so their state (filter,
    /// sort, exclude, expanded namespaces, search term, etc.)
    /// survives tab switches. Without this, the `switch
    /// env.selectedTab` below tears down each tab's view subtree —
    /// including its `@State` VM — so coming back from Storages
    /// would reset every Log-feed filter pill.
    ///
    /// Rebuilt only when `env.viewingSessionId` actually changes
    /// (see `.task(id:)` below).
    @State private var logFeedVM: LogFeedViewModel?
    @State private var storagesVM: StoragesViewModel?
    @State private var networkVM: NetworkViewModel?
    /// Kept while other tabs show: the sidebar badge and the Log feed's ⚠
    /// chip read its counts (D95).
    @State private var issuesVM: IssuesViewModel?

    var body: some View {
        VStack(spacing: 0) {
            NavigationSplitView {
                sidebar
            } detail: {
                detail
            }
            .navigationTitle(navigationTitle)
            .toolbar { toolbarContent }
            // "Is the panel open" comes from the presentation state, not
            // the view's onAppear, so entries are marked seen exactly
            // while the popover is showing.
            .onChange(of: showingAgentPanel) { _, isPresented in
                agentActivity?.isOpen = isPresented
            }
            Divider()
            CommandBarView()
        }
        .frame(minWidth: 900, minHeight: 600)
        // Agent-settable window state lives in env (D54); the models follow it.
        .modifier(UIStateSync(logFeed: logFeedVM, network: networkVM, storages: storagesVM))
        .background { SavedFilterShortcuts() }
        // Toast surface — single chip that slides down from the top
        // when any action posts to ToastCenter (copy, save, delete, …).
        // `allowsHitTesting(false)` is applied inside ToastPresenter
        // so the chip never blocks underlying clicks.
        .overlay(alignment: .top) {
            ToastPresenter()
        }
        // Switching sessions changes which session the toolbar acts on.
        .onChange(of: env.viewingSessionId) { _, _ in
            Task { await env.refreshViewingEventCount() }
        }
        .onReceive(NotificationCenter.default.publisher(for: .beaverClearViewThrough)) { note in
            guard let request = note.object as? ClearViewRequest,
                  let vm = logFeedVM, vm.sessionId == request.sessionId else { return }
            vm.clearView(through: request.through)
        }
        // The menu item, a toast's Journal button, a summary notification.
        .onChange(of: AgentNotifier.shared.panelRequests) { _, _ in showingAgentPanel = true }
        // Toast Show and a notification click: the person asked, so through
        // ui_show's path with reveal (design §7.2).
        .onReceive(NotificationCenter.default.publisher(for: .beaverShowAgentLink)) { note in
            guard let link = note.object as? JournalLink else { return }
            Task { await showAgentLink(link) }
        }
        .task {
            // Initial fetch so toolbar disabled state is correct on
            // first appearance.
            await env.refreshViewingEventCount()
        }
        // Session rows for the device badge and the device menu (D73).
        .task {
            sessions = (try? await env.store.sessions()) ?? []
            for await change in await env.store.changes() {
                switch change {
                case .sessionStarted, .sessionEnded, .sessionsDeleted, .sessionUpdated, .sessionsCleared:
                    sessions = (try? await env.store.sessions()) ?? []
                default:
                    break
                }
            }
        }
        // Background bookmark subscription. Listens to
        // .bookmarksChanged broadcasts for the active session and
        // keeps `bookmarksSnapshot` continuously fresh, so the
        // popover always shows current data — even if the popover
        // was opened while the toggle's write was still in flight.
        // Lifetime tied to MainWindow; one subscription per window.
        .task {
            if agentActivity == nil { agentActivity = AgentActivityViewModel(store: env.store, toasts: toasts) }
            let stream = await env.store.changes()
            for await change in stream {
                if case .bookmarksChanged(let sid) = change,
                   sid == env.viewingSessionId {
                    await refreshBookmarks()
                }
                // Live events that couldn't be stored are gone; say so
                // rather than leave a silent gap in the feed.
                if case .writeFailed(let message) = change {
                    toasts.error(message)
                }
            }
        }
        // Initial fetch when the viewing session changes — covers
        // the case where you switch to a session that already has
        // bookmarks, before any new .bookmarksChanged fires.
        .task(id: env.viewingSessionId) {
            await refreshBookmarks()
        }
        // Keep the per-session VMs in sync with the active session.
        // Fires on first appearance and whenever the user switches
        // sessions — but NOT on tab switches, because the task id
        // hasn't changed. That's the whole point: filter / sort /
        // expand state survives Log feed → Storages → Log feed.
        .task(id: env.viewingSessionId) {
            guard let sid = env.viewingSessionId else {
                logFeedVM = nil
                storagesVM = nil
                networkVM = nil
                issuesVM = nil
                return
            }
            if issuesVM?.sessionId != sid {
                issuesVM = IssuesViewModel(store: env.store, sessionId: sid)
            }
            if logFeedVM?.sessionId != sid {
                // env holds the filter (D54): the previous session's, which a
                // reconnect or relaunch keeps without its Clear watermark
                // (an id from that session), or what ui_show just set.
                let vm = LogFeedViewModel(store: env.store, sessionId: sid,
                                          filter: env.activeFilter.carriedOver)
                logFeedVM = vm
                if env.activeFilter != vm.filter { env.activeFilter = vm.filter }
                // A selection ui_show made along with the switch.
                if let id = env.selectedEventId { vm.show(filter: vm.filter, select: id) }
            }
            if storagesVM?.sessionId != sid {
                let fresh = StoragesViewModel(store: env.store, sessionId: sid)
                // Subscribe before the first request so the inbound
                // `.storageUpdated` broadcast isn't dropped. See
                // StoragesViewModel.bootstrap() docstring.
                await fresh.bootstrap()
                guard !Task.isCancelled else { return }
                storagesVM = fresh
                // Start from env (D54), read after the await: ui_show may
                // have changed it meanwhile.
                fresh.selectedNamespace = env.storageLayer
                fresh.searchTerm = env.storageSearch
                // Auto-fetch the first storage snapshot so the user
                // doesn't have to click Reload to see anything.
                // No-op if its device isn't connected; safe to call
                // regardless of which tab the user is currently
                // viewing — the snapshot lands in the store and
                // both this VM and any future visit pick it up.
                fresh.requestRefresh(via: env)
            }
            if networkVM?.sessionId != sid {
                let fresh = NetworkViewModel(store: env.store, sessionId: sid, filter: env.networkFilter)
                await fresh.bootstrap()
                guard !Task.isCancelled else { return }
                networkVM = fresh
                // Read after the await: ui_show may have changed the filter
                // or picked a row meanwhile.
                fresh.show(filter: env.networkFilter, select: env.selectedNetworkId)
            }
        }
        // Drop a session file or HAR anywhere on the window to import it.
        .dropDestination(for: URL.self) { urls, _ in
            guard let url = urls.first(where: \.isFileURL) else { return false }
            importFile(url)
            return true
        }
        .fileImporter(
            isPresented: $showingImporter,
            allowedContentTypes: [.json, .har],
            allowsMultipleSelection: false,
            onCompletion: handleImport
        )
        .fileExporter(
            isPresented: $showingExporter,
            document: exportDocument,
            contentType: .json,
            defaultFilename: defaultExportName,
            onCompletion: { _ in exportDocument = nil }
        )
        // D92: a new version's first launch, and Beaver → What's New….
        .sheet(isPresented: Binding(get: { !env.whatsNew.isEmpty },
                                    set: { if !$0 { env.whatsNew = [] } })) {
            WhatsNewView(releases: env.whatsNew)
        }
        // D94: the device menu, the waiting screen and Beaver → Connect a TV….
        .sheet(isPresented: Bindable(env).showingConnectTV) {
            ConnectTVSheet().environment(env).environment(toasts)
        }
    }

    // MARK: - Sidebar

    @ViewBuilder
    private var sidebar: some View {
        List(selection: Bindable(env).selectedTab) {
            Label("Log feed", systemImage: "list.bullet.rectangle")
                .tag(UITab.logs)
            Label("Issues", systemImage: "exclamationmark.triangle")
                .badge(issuesVM?.report.errors ?? 0)
                .tag(UITab.issues)
                .help("The session's problems once each: errors and warnings the app logged, the same error with different numbers or ids counted together. The badge counts distinct errors.")
            Label("Storages",  systemImage: "externaldrive")
                .tag(UITab.storages)
            Label("Network",   systemImage: "network")
                .tag(UITab.network)
            Label("Info",      systemImage: "info.circle")
                .tag(UITab.info)
            Label("Sessions",  systemImage: "clock.arrow.circlepath")
                .tag(UITab.sessions)
            // Tools that don't depend on a session, apart like in zapp-support.
            Section("Tools") {
                Label("Scheme Generator", systemImage: "link")
                    .tag(UITab.schemes)
            }
        }
        .navigationTitle("Beaver")
        // D92: the way to Settings for people who don't look in the app menu.
        .safeAreaInset(edge: .bottom, alignment: .leading) {
            SettingsLink {
                Image(systemName: "gearshape").font(.system(size: 14))
            }
            .buttonStyle(.borderless)
            .help("Settings (⌘,)")
            .accessibilityLabel("Settings")
            .padding(10)
        }
    }

    // MARK: - Detail

    @ViewBuilder
    private var detail: some View {
        Group {
            switch env.selectedTab {
            case .logs:
                if let vm = logFeedVM {
                    // No `.id(sessionId)` here — the VM is replaced
                    // on session change (via the `.task(id:)` above)
                    // which is sufficient to reset all per-session
                    // state. Forcing an additional view rebuild on
                    // session change would just throw away the
                    // selection / scroll position we just restored.
                    LogFeedView(vm: vm)
                        // LogFeedView only listens for `.beaverJumpToTime`
                        // while mounted, so Network's "Show in Log feed"
                        // switches tabs first and posts once it appears.
                        .task(id: pendingLogFeedJump) {
                            guard let date = pendingLogFeedJump else { return }
                            pendingLogFeedJump = nil
                            NotificationCenter.default.post(name: .beaverJumpToTime, object: date)
                        }
                } else {
                    ConnectionPlaceholder(state: env.serverState)
                }
            case .issues:
                if let vm = issuesVM {
                    IssuesView(vm: vm)
                } else {
                    ConnectionPlaceholder(state: env.serverState)
                }
            case .storages:
                // Same pattern as Log feed above: when no session
                // is active the tab shows ConnectionPlaceholder so
                // the visual idiom matches across tabs and there's
                // no centered-vs-top-aligned layout jump when a
                // session arrives.
                if let vm = storagesVM {
                    StoragesView(vm: vm)
                } else {
                    ConnectionPlaceholder(state: env.serverState)
                }
            case .network:
                if let vm = networkVM {
                    NetworkView(vm: vm, onShowInLogFeed: { entry in
                        pendingLogFeedJump = Date(timeIntervalSince1970: Double(entry.startMillis) / 1000)
                        env.selectedTab = .logs
                    })
                } else {
                    ConnectionPlaceholder(state: env.serverState)
                }
            case .info:
                if let sid = env.viewingSessionId {
                    InfoView(sessionId: sid).id(sid)
                } else {
                    ConnectionPlaceholder(state: env.serverState)
                }
            case .sessions:
                SessionsView(onOpenInLogFeed: { _ in
                    // The row already mutated `env.viewingSessionId`
                    // (via the List selection binding). All we have
                    // to do is flip to the Log feed tab.
                    env.selectedTab = .logs
                })
            case .schemes:
                SchemeGeneratorView()
            }
        }
        // No explicit alignment — defaults to center, which is what
        // ContentUnavailableView placeholders want. Fully-populated
        // views (LogFeedContent, StoragesContent) fill the space via
        // their own .frame(maxWidth/maxHeight: .infinity) modifiers
        // with internal top-leading alignment, so they pin correctly
        // regardless of what the parent says.
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        // The Log feed's ⚠ chip (D95).
        .environment(issuesVM)
        // Every Text on every tab can be selected and copied. Table and
        // List rows ignore it (click, drag, ⌘C and their menus still pick
        // rows), and so do buttons. A selectable Text swallows a tap or a
        // right-click aimed at it, so rows that expand on click set
        // `.textSelection(.disabled)`. Popovers and sheets don't inherit
        // this: each one that shows data opts in itself.
        .textSelection(.enabled)
    }

    // MARK: - Toolbar

    @ToolbarContentBuilder
    private var toolbarContent: some ToolbarContent {
        // Leading edge: the viewed device / app. Hidden until there is
        // one. Sits at the same vertical height as the right-side
        // toolbar buttons so the toolbar reads as one consistent
        // strip rather than left-padded space.
        ToolbarItem(placement: .navigation) {
            if let viewed = sessions.first(where: { $0.id == env.viewingSessionId }) {
                ToolbarDeviceBadge(session: viewed, isLive: env.isLive(viewed.id), sessions: sessions)
            }
        }
        ToolbarItem(placement: .primaryAction) {
            Button {
                showingImporter = true
            } label: {
                ToolbarButtonLabel(systemImage: "square.and.arrow.down",
                                   title: "Import")
            }
            .buttonStyle(.plain)
            .help("Load a session from a JSON export or a HAR file")
        }
        ToolbarItem(placement: .primaryAction) {
            // Two explicit choices rather than a single button whose
            // meaning depends on a filter set on another screen — you
            // should be able to tell what a file will hold before
            // writing it. Storage always goes in either way, so an
            // exported session is self-contained.
            //
            // A plain button opening a popover, not a `Menu`: in a macOS
            // toolbar a `Menu` draws its own one-line "icon Export ▾"
            // label, shorter than every button next to it.
            Button {
                showingExportChoice = true
            } label: {
                ToolbarButtonLabel(systemImage: "square.and.arrow.up",
                                   title: "Export")
            }
            .buttonStyle(.plain)
            .help("Save the session to a JSON file — events, network requests and the device storage")
            // A session can hold only network requests (an imported HAR).
            .disabled(!hasEvents && env.viewingNetworkCount == 0)
            .popover(isPresented: $showingExportChoice, arrowEdge: .bottom) {
                VStack(alignment: .leading, spacing: 2) {
                    Button("Export filtered") {
                        showingExportChoice = false
                        Task { await prepareExport(scope: .filtered(env.activeFilter)) }
                    }
                    .disabled(!hasFilter)
                    Button("Export all") {
                        showingExportChoice = false
                        Task { await prepareExport(scope: .everything) }
                    }
                }
                .buttonStyle(.borderless)
                .padding(10)
            }
        }
        ToolbarItem(placement: .primaryAction) {
            Button {
                NotificationCenter.default.post(name: .beaverClearView, object: nil)
            } label: {
                ToolbarButtonLabel(systemImage: "xmark.circle",
                                   title: "Clear")
            }
            .buttonStyle(.plain)
            .keyboardShortcut("k", modifiers: .command)
            // Deliberately non-destructive, like the web viewer's Clear:
            // it hides the backlog so the next reproduction starts on a
            // clean screen. Everything stays in the store — so no
            // confirmation dialog is needed, and ⌘K is safe to hammer.
            // Actually deleting is the Sessions screen's job, where it
            // asks first.
            .help("Hide the events on screen and start fresh — nothing is deleted (⌘K)")
            .disabled(!hasEvents)
        }
        ToolbarItem(placement: .primaryAction) {
            Button {
                Task { await prepareBookmarks() }
            } label: {
                ToolbarButtonLabel(systemImage: "bookmark",
                                   title: "Bookmarks")
            }
            .buttonStyle(.plain)
            .help("Show bookmarked events in this session")
            .disabled(!hasEvents)
            .popover(isPresented: $showingBookmarks, arrowEdge: .bottom) {
                BookmarksPopover(
                    bookmarks: bookmarksSnapshot,
                    onSelect: { eventId in
                        showingBookmarks = false
                        // Tell whichever LogFeedViewModel is active to
                        // jump. We use a NotificationCenter signal so
                        // we don't have to thread the view model up.
                        NotificationCenter.default.post(
                            name: .beaverJumpToBookmark,
                            object: eventId
                        )
                    },
                    onRemove: { eventId, sessionId in
                        Task {
                            try? await env.store.removeBookmark(
                                eventId: eventId,
                                sessionId: sessionId
                            )
                            await prepareBookmarks()
                        }
                    }
                )
            }
        }
        ToolbarItem(placement: .primaryAction) {
            Button {
                showingTimeJump = true
            } label: {
                ToolbarButtonLabel(systemImage: "clock.arrow.circlepath",
                                   title: "Jump To Time")
            }
            .buttonStyle(.plain)
            .help("Scroll to the event closest to a typed time (HH:MM:SS[.mmm])")
            .disabled(!hasEvents)
            .popover(isPresented: $showingTimeJump, arrowEdge: .bottom) {
                JumpToTimePopover { date in
                    showingTimeJump = false
                    NotificationCenter.default.post(
                        name: .beaverJumpToTime,
                        object: date
                    )
                }
            }
        }
        ToolbarItem(placement: .primaryAction) {
            Button {
                copyWebSocketURL()
            } label: {
                ToolbarButtonLabel(systemImage: "rectangle.and.pencil.and.ellipsis",
                                   title: "Copy IP")
            }
            .buttonStyle(.plain)
            .help("Copy ws://<ip>:9080 to the clipboard")
        }
        ToolbarItem(placement: .primaryAction) {
            if let agentActivity {
                // A popover like Bookmarks, not an inspector: an inspector
                // squeezed the feed and the detail pane, and on the split
                // view it swallowed every toolbar item.
                AgentToolbarButton(model: agentActivity, isPresented: $showingAgentPanel)
                    .popover(isPresented: $showingAgentPanel, arrowEdge: .bottom) {
                        AgentActivityView(model: agentActivity) {
                            // Close the popover so the window shows the row.
                            showingAgentPanel = false
                        }
                        .frame(width: 560, height: 640)
                        .textSelection(.enabled)
                    }
            }
        }
        // Centered Connected pill, a menu of devices (D73).
        // `.principal` keeps it anchored in the middle of the title
        // bar so the device badge can sit on the leading edge and the
        // action buttons on the trailing edge — three groups, three
        // positions.
        ToolbarItem(placement: .principal) {
            DeviceSwitcher(sessions: sessions)
        }
    }

    /// Refresh `bookmarksSnapshot` from disk WITHOUT touching the
    /// popover-presented flag. Used by both the toolbar button path
    /// (where we then flip `showingBookmarks = true`) and the
    /// background subscription that listens for `.bookmarksChanged`
    /// broadcasts.
    ///
    /// Splitting the two responsibilities is what fixes the
    /// "first-bookmark-not-shown" bug: previously a single
    /// `prepareBookmarks` did both the read AND the present. When
    /// the user toggled a bookmark and clicked the toolbar button
    /// fast, the toolbar's read raced the write Task — got empty —
    /// and the popover opened with stale data. With a background
    /// subscription continuously updating the snapshot, the popover
    /// always reflects the latest persisted state regardless of
    /// scheduling order. SwiftUI re-renders the popover when
    /// bookmarksSnapshot changes, so even a popover that opened on
    /// stale data updates in place.
    private func refreshBookmarks() async {
        guard let sid = env.viewingSessionId else {
            bookmarksSnapshot = []
            return
        }
        do {
            let bms = try await env.store.bookmarks(sessionId: sid)
            bookmarksSnapshot = bms
        } catch {
            print("[Bookmarks] refresh ERROR: \(error)")
            bookmarksSnapshot = []
        }
    }

    private func prepareBookmarks() async {
        await refreshBookmarks()
        showingBookmarks = true
    }

    /// True iff there's a viewing session AND it has at least one event.
    /// Gates the Export / Clear / Bookmarks toolbar buttons so they
    /// can't fire on an empty session.
    private var hasEvents: Bool {
        env.viewingSessionId != nil && env.viewingEventCount > 0
    }

    /// True iff the user has narrowed the Log feed with any filter.
    /// Drives the Export button's label ("Export" vs "Export (filtered)")
    /// so the user knows what they're about to ship.
    private var hasFilter: Bool {
        !env.activeFilter.isEmpty
    }

    private var navigationTitle: String { env.selectedTab.title }

    private var defaultExportName: String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd_HHmmss"
        formatter.locale = .init(identifier: "en_US_POSIX")
        return "loggernext_\(formatter.string(from: Date()))"
    }

    // MARK: - Toolbar actions

    private func copyWebSocketURL() {
        // Copy the full ws://<ip>:9080 URL. The mobile SDK accepts
        // both forms, but the prefixed form is what users paste into
        // browser address bars / SDK init code, so it's the more
        // useful default.
        guard let url = NetworkInterface.deviceURLs().first else {
            toasts.error(NetworkInterface.noAddressMessage)
            return
        }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(url, forType: .string)
        toasts.success("Copied \(url)")
    }

    private func prepareExport(scope: SessionExport.Scope) async {
        guard let sid = env.viewingSessionId else { return }
        // "Export filtered" (D26) ships exactly the rows on screen;
        // "Export all" ignores the filter. Either way `SessionExport`
        // appends every storage namespace, so both buttons on both
        // screens write the same shape of file.
        guard let data = await SessionExport.make(
            store: env.store,
            sessionId: sid,
            scope: scope
        ) else { return }
        exportDocument = JSONExportDocument(data: data)
        showingExporter = true
    }

    /// Brings Beaver forward on what a note points at, the way
    /// `ui_show(reveal: true)` does (UITools.open).
    private func showAgentLink(_ link: JournalLink) async {
        showingAgentPanel = false
        do {
            try await env.open(link, reveal: true)
        } catch let error as ToolError {
            toasts.error(error.personMessage)
        } catch {
            toasts.error(error.localizedDescription)
        }
    }

    private func handleImport(_ result: Result<[URL], Error>) {
        guard case .success(let urls) = result, let url = urls.first else { return }
        importFile(url)
    }

    /// The Import button and a file dropped on the window (D7).
    private func importFile(_ url: URL) {
        Task {
            // Security-scoped resource access for sandbox.
            let didStart = url.startAccessingSecurityScopedResource()
            defer { if didStart { url.stopAccessingSecurityScopedResource() } }

            do {
                let data = try Data(contentsOf: url)
                guard let imported = try await SessionImport.run(
                    data, label: url.deletingPathExtension().lastPathComponent, store: env.store)
                else {
                    toasts.error("\(url.lastPathComponent) isn't a Beaver, zapp-support or HAR file")
                    return
                }
                // Switch the LogFeed to the newly imported session.
                env.viewingSessionId = imported.session.id
            } catch {
                toasts.error("Couldn't import \(url.lastPathComponent): \(error.localizedDescription)")
            }
        }
    }
}

// MARK: - Subviews

/// ⌘1…⌘9 apply the ★ popover's 1st…9th saved filter from any tab,
/// switching to the Log feed (D82). Invisible buttons, like LogFeedShortcuts.
private struct SavedFilterShortcuts: View {
    @Environment(AppEnvironment.self) private var env

    var body: some View {
        Group {
            ForEach(0..<9, id: \.self) { index in
                Button("Saved Filter \(index + 1)") { env.applySavedFilter(at: index) }
                    .keyboardShortcut(KeyEquivalent(Character("\(index + 1)")), modifiers: .command)
            }
        }
        .opacity(0)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// Compact "what device + app am I looking at" badge on the leading
/// edge of the main toolbar (placement `.navigation`). Reads the
/// viewed session's row, whose fingerprint the SDK's applicaster.v2
/// storage fills (D34), and renders as two stacked lines, vertically
/// matching the right-side toolbar buttons:
///
///     [icon] ● Miami Heat
///            11.0.1 · iPhone 15 Pro Max · iOS 26.4.2
///
/// Click → the device popover (app, Disconnect, default for agents,
/// toolboxes); right-click → Copy device fingerprint.
private struct ToolbarDeviceBadge: View {
    let session: Session
    let isLive: Bool
    /// Every session row — threaded down to `DevicePopover`, which
    /// needs the full list to resolve the one live session a shared
    /// device uid's default actually targets.
    let sessions: [Session]
    @Environment(ToastCenter.self) private var toasts
    @State private var showingDetails = false

    var body: some View {
        Button { showingDetails = true } label: {
            HStack(spacing: 8) {
                Image(systemName: "iphone.gen3")
                    .font(.system(size: 14))
                    .foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 4) {
                        if isLive {
                            Circle().fill(.green).frame(width: 6, height: 6)
                        }
                        Text(Self.title(session))
                            .font(.system(size: 12, weight: .semibold))
                            .lineLimit(1)
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel("\(Self.title(session)), \(isLive ? "connected" : "not connected")")
                    Text(Self.subtitle(session))
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
            }
            // Matches ConnectionIndicator's chrome — same padding, same
            // solid background — so the two toolbar clouds read as
            // siblings at different ends of the bar.
            .padding(.horizontal, 14)
            .padding(.vertical, 5)
            .background(Capsule().fill(Color(.controlBackgroundColor)))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .help(session.contextLine)
        .contextMenu {
            Button("Copy device fingerprint") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(session.fingerprint(capturedAt: Date()), forType: .string)
                toasts.success("Copied device fingerprint")
            }
        }
        .popover(isPresented: $showingDetails, arrowEdge: .bottom) {
            DevicePopover(session: session, isLive: isLive, sessions: sessions, showsToolboxes: false)
                .textSelection(.enabled)
        }
    }

    static func title(_ s: Session) -> String {
        s.appName ?? s.clientLabel ?? (s.source == .imported ? "Imported #\(s.id)" : "Device #\(s.id)")
    }

    /// `<version> · <device> · <OS> <ver>`, each piece skipped if missing.
    static func subtitle(_ s: Session) -> String {
        var parts: [String] = []
        if let v = s.appVersion { parts.append(v) }
        if let d = s.deviceModel { parts.append(d) }
        if let os = s.osVersion { parts.append((s.platform ?? "OS") + " " + os) }
        return parts.joined(separator: " · ")
    }
}

/// The Connected pill, and the device switcher behind it (D73): the
/// connected devices, the recent ones, and a way to all sessions.
/// Choosing one sets `viewingSessionId`.
private struct DeviceSwitcher: View {
    let sessions: [Session]
    @Environment(AppEnvironment.self) private var env

    private var sections: (connected: [Session], recent: [Session]) {
        DeviceMenu.sections(sessions: sessions, live: env.live.sessionIds)
    }
    /// Plain buttons, not an inline Picker: a Picker bound to the
    /// selection wrote to it by itself when a device joined the list,
    /// switching the window away from the viewed device.
    @ViewBuilder
    private func choice(_ s: Session, _ text: String) -> some View {
        Button {
            env.viewingSessionId = s.id
        } label: {
            if s.id == env.viewingSessionId {
                Label(text, systemImage: "checkmark")
            } else {
                Text(text)
            }
        }
    }

    var body: some View {
        Menu {
            if let failure = env.serverState.failure {
                Section("Beaver can't accept devices") { Text(failure) }
            }
            Section("Connected") {
                if sections.connected.isEmpty {
                    Text("No device connected")
                } else {
                    ForEach(sections.connected) { s in
                        choice(s, Self.item(s, suffix: Self.detail(s))
                            // Only the session the default resolves to is
                            // "the" default — not every session sharing its uid.
                            + (env.defaultDevice?.liveSession(in: sessions, live: env.live.sessionIds) == s.id
                                ? " — default for agents" : ""))
                    }
                }
            }
            if !sections.recent.isEmpty {
                Section("Recent") {
                    ForEach(sections.recent) { s in
                        choice(s, Self.item(s, suffix: Self.ended(s)))
                    }
                }
            }
            Divider()
            if let viewed = sections.connected.first(where: { $0.id == env.viewingSessionId }) {
                Button("Disconnect \(ToolbarDeviceBadge.title(viewed))") {
                    Task { await env.disconnect(viewed.id) }
                }
                .help(DevicePopover.disconnectHelp)
            }
            Button("Connect a TV…") { env.showingConnectTV = true }
            Button("All Sessions…") { env.selectedTab = .sessions }
        } label: {
            ConnectionIndicator(state: env.serverState, liveCount: env.live.sessionIds.count, showsChevron: true)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help(env.serverState.failure.map { "Beaver can't accept devices: \($0)" } ?? "Switch device")
    }

    private static func item(_ s: Session, suffix: String) -> String {
        ToolbarDeviceBadge.title(s) + suffix
    }

    private static func detail(_ s: Session) -> String {
        let sub = ToolbarDeviceBadge.subtitle(s)
        return sub.isEmpty ? "" : " — " + sub
    }

    /// When it ended, else when it started: a session Beaver never saw
    /// end (it quit first) has no end time, and a bare repeated name
    /// wouldn't tell sessions apart.
    private static func ended(_ s: Session) -> String {
        s.endedAt.map { " — ended " + $0.formatted(date: .abbreviated, time: .shortened) }
            ?? " — started " + s.startedAt.formatted(date: .abbreviated, time: .shortened)
    }
}

/// Icon + small caption rendered as a toolbar item. Matches the layout
/// of the old Logger app where each toolbar button shows its purpose
/// underneath the symbol. Optional `tint` lets destructive actions
/// (e.g., Clear) render in red so the danger is visible at a glance.
struct ToolbarButtonLabel: View {
    let systemImage: String
    let title: String
    var tint: Color? = nil

    var body: some View {
        VStack(spacing: 2) {
            Image(systemName: systemImage)
                .font(.system(size: 16, weight: .regular))
            Text(title)
                .font(.system(size: 10))
                .lineLimit(1)
        }
        .foregroundStyle(tint ?? .primary)
        // Fixed width (not `minWidth`) so every toolbar button is
        // exactly the same horizontal extent. 76pt comfortably
        // fits the longest current label ("Jump To Time") at 10pt
        // and gives short labels a sensible amount of empty space
        // on either side. If you add a label longer than ~12 chars,
        // bump this.
        .frame(width: 76)
        .contentShape(Rectangle())
    }
}

extension WSServer.State {
    /// Why the listener is down and no device can connect, if it is.
    var failure: String? {
        guard case .failed(let reason) = self else { return nil }
        return reason
    }
}

private struct ConnectionPlaceholder: View {
    let state: WSServer.State
    @Environment(AppEnvironment.self) private var env
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        ContentUnavailableView {
            Label(title, systemImage: iconName)
        } description: {
            VStack(spacing: 10) {
                Text(descriptionText)
                if showsHelp { connectHelp }
            }
        } actions: {
            // D94: a TV has no SDK to connect with; Beaver reads it.
            switch state {
            case .listening, .clientDisconnected:
                Button("TV? Connect a TV…") { env.showingConnectTV = true }
                Button("TV Remote") { openWindow(id: RemoteWindowView.id) }
            case .stopped, .clientConnected, .failed:
                EmptyView()
            }
        }
    }

    private var title: String {
        switch state {
        case .stopped:                "Server not started"
        case .listening:              "Waiting for a client to connect"
        case .clientConnected:        "Loading session…"
        case .clientDisconnected:     "Disconnected"
        case .failed:                 "Beaver can't accept devices"
        }
    }

    private var iconName: String {
        switch state {
        case .listening, .clientConnected:
            "antenna.radiowaves.left.and.right"
        case .clientDisconnected:
            "wifi.slash"
        case .failed, .stopped:
            "exclamationmark.triangle"
        }
    }

    private var descriptionText: String {
        switch state {
        case .stopped:
            return "The WebSocket listener hasn't started."
        case .listening:
            return "Connect a device to begin streaming logs."
        case .clientConnected:
            return "One moment — preparing the session."
        case .clientDisconnected:
            return "Reopen the device app to reconnect."
        case .failed(let reason):
            return reason
        }
    }

    private var showsHelp: Bool {
        switch state {
        case .listening, .clientDisconnected, .failed: true
        case .stopped, .clientConnected: false
        }
    }

    /// Where to connect, what went wrong last, and what usually blocks a
    /// device (also in MCP.md → "Testing without Xcode").
    @ViewBuilder
    private var connectHelp: some View {
        let urls = NetworkInterface.deviceURLs()
        if urls.isEmpty {
            Text(NetworkInterface.noAddressMessage)
        } else {
            Text("The app connects to \(urls.joined(separator: " or "))")
                .textSelection(.enabled)
        }
        if let problem = env.connectionProblems.last {
            Text("Last failed connection at \(problem.at.formatted(date: .omitted, time: .standard)): \(problem.peer) \(problem.reason)")
        }
        Text("Can't connect? Put the device on the same Wi-Fi as this Mac, allow Beaver in System Settings → Network → Firewall, and turn off VPN on both. Guest and office Wi-Fi often keep devices apart (client isolation).")
            .font(.caption)
            .foregroundStyle(.secondary)
            .frame(maxWidth: 440)
    }
}

private struct ConnectionIndicator: View {
    let state: WSServer.State
    /// Connected devices (D73), counted from the live sessions.
    var liveCount = 0
    var showsChevron = false

    var body: some View {
        HStack(spacing: 8) {
            Circle()
                .fill(color)
                .frame(width: 8, height: 8)
            Text(label).font(.caption)
            if showsChevron {
                Image(systemName: "chevron.down")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 5)
        // Solid control background instead of .bar material — the
        // .principal toolbar placement layers its own chrome
        // behind the item which made .bar nearly invisible and
        // the border barely register. controlBackgroundColor +
        // a stronger border opacity reads as a proper pill.
        .background(
            Capsule().fill(Color(.controlBackgroundColor))
        )
    }

    /// A listener failure shows even with devices connected: those stay,
    /// but no new one can connect until it re-binds.
    private var color: Color {
        if state.failure != nil { return .red }
        if liveCount > 0 { return .green }
        return switch state {
        case .clientConnected:       .green
        case .listening:             .yellow
        case .clientDisconnected:    .orange
        case .failed:                .red
        case .stopped:               .gray
        }
    }

    private var label: String {
        if state.failure != nil { return liveCount > 0 ? "Not listening · \(liveCount) connected" : "Not listening" }
        if liveCount > 0 { return liveCount > 1 ? "Connected · \(liveCount)" : "Connected" }
        return switch state {
        case .clientConnected(let count): count > 1 ? "Connected · \(count)" : "Connected"
        case .listening:             "Listening"
        case .clientDisconnected:    "Disconnected"
        case .failed:                "Not listening"
        case .stopped:               "Stopped"
        }
    }
}

// MARK: - Bookmarks popover

extension Notification.Name {
    /// Posted with `object: Int64 (eventId)` when a bookmark is
    /// clicked in the toolbar popover. LogFeedView listens for it and
    /// jumps the active session's view model to the event.
    static let beaverJumpToBookmark = Notification.Name("BeaverJumpToBookmark")

    /// Posted with `object: Date` when the user picks a target time in
    /// the "Jump to Time" toolbar popover. LogFeedView listens for it
    /// and tells the active view model to scroll to the nearest event
    /// (respecting the active filter). See D27.
    static let beaverJumpToTime = Notification.Name("BeaverJumpToTime")

    /// Posted by the toolbar Clear button (⌘K). LogFeedView forwards it
    /// to the active view model, which hides the backlog without
    /// deleting anything.
    static let beaverClearView = Notification.Name("BeaverClearView")

    /// Posted with `object: ClearViewRequest` to hide a session's events up
    /// to an id. MainWindow applies it to the Log feed's view model even
    /// while another tab is showing.
    static let beaverClearViewThrough = Notification.Name("BeaverClearViewThrough")
}

struct ClearViewRequest {
    let sessionId: Int64
    let through: Int64
}

private struct BookmarksPopover: View {
    let bookmarks: [BookmarkedEvent]
    let onSelect: (Int64) -> Void
    let onRemove: (_ eventId: Int64, _ sessionId: Int64) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if bookmarks.isEmpty {
                ContentUnavailableView(
                    "No bookmarks",
                    systemImage: "bookmark",
                    description: Text("Right-click any event → Bookmark.")
                )
                .frame(width: 320, height: 160)
            } else {
                ScrollView {
                    VStack(spacing: 0) {
                        ForEach(bookmarks) { be in
                            BookmarkRow(
                                bookmarked: be,
                                onSelect: { onSelect(be.event.id) },
                                onRemove: { onRemove(be.event.id, be.bookmark.sessionId) }
                            )
                            Divider()
                        }
                    }
                }
                .frame(width: 360, height: 320)
            }
        }
    }
}

// MARK: - Jump-to-Time popover

/// Tiny popover with a typed time field. The user enters a time of
/// day like `14:13:42` or `14:13:42.565` (milliseconds optional but
/// honored when present), hits Jump, and the active
/// LogFeedViewModel scrolls to the event whose timestamp is closest.
/// Date is implicitly "today" — works fine for live debugging, the
/// common case. See D27.
private struct JumpToTimePopover: View {
    let onJump: (Date) -> Void

    @State private var input: String = ""
    @State private var parseError: String? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Jump to time").font(.headline)
            Text("Enter HH:MM:SS or HH:MM:SS.mmm. Matches by time-of-day only — date is ignored, so this works for sessions from any day. Respects the active filter.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            VStack(alignment: .leading, spacing: 6) {
                TextField("14:13:42 or 14:13:42.565", text: $input)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(.body, design: .monospaced))
                    .onSubmit(submit)
                    .onChange(of: input) { _, _ in parseError = nil }
                if let parseError {
                    Text(parseError)
                        .font(.caption)
                        .foregroundStyle(.red)
                }
            }

            HStack {
                Button("Now") { input = JumpToTimePopover.formatNow() }
                    .help("Insert the current time of day")
                Spacer()
                Button("Jump", action: submit)
                    .keyboardShortcut(.defaultAction)
                    .disabled(input.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .padding(16)
        .frame(width: 340)
        .onAppear {
            if input.isEmpty { input = JumpToTimePopover.formatNow() }
        }
    }

    private func submit() {
        let raw = input.trimmingCharacters(in: .whitespaces)
        guard let date = JumpToTimePopover.parse(raw) else {
            parseError = "Couldn't parse \"\(raw)\". Use HH:MM:SS or HH:MM:SS.mmm."
            return
        }
        parseError = nil
        onJump(date)
    }

    // MARK: - Parsing

    /// Parse `HH:MM`, `HH:MM:SS`, or `HH:MM:SS.mmm` into a Date on
    /// today. Returns nil if any field is out of range or the shape
    /// doesn't match. Tolerates leading/trailing whitespace; the
    /// caller already trims.
    static func parse(_ raw: String) -> Date? {
        // Split off the optional .ms suffix from the seconds field.
        var seconds = 0
        var milliseconds = 0
        let timeAndMs = raw.split(separator: ".", maxSplits: 1, omittingEmptySubsequences: false)
        let timePart = String(timeAndMs[0])
        if timeAndMs.count == 2 {
            // Accept 1–4 ms digits; pad / truncate to 3 for nanos.
            let msDigits = String(timeAndMs[1]).prefix(3).padding(toLength: 3, withPad: "0", startingAt: 0)
            guard let m = Int(msDigits), m >= 0, m < 1000 else { return nil }
            milliseconds = m
        }

        let pieces = timePart.split(separator: ":")
        guard pieces.count == 2 || pieces.count == 3 else { return nil }
        guard let h = Int(pieces[0]), h >= 0, h < 24 else { return nil }
        guard let m = Int(pieces[1]), m >= 0, m < 60 else { return nil }
        if pieces.count == 3 {
            guard let s = Int(pieces[2]), s >= 0, s < 60 else { return nil }
            seconds = s
        }

        var comps = Calendar.current.dateComponents([.year, .month, .day], from: Date())
        comps.hour = h
        comps.minute = m
        comps.second = seconds
        comps.nanosecond = milliseconds * 1_000_000
        return Calendar.current.date(from: comps)
    }

    static func formatNow() -> String {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss.SSS"
        f.locale = .init(identifier: "en_US_POSIX")
        return f.string(from: Date())
    }
}

private struct BookmarkRow: View {
    let bookmarked: BookmarkedEvent
    let onSelect: () -> Void
    let onRemove: () -> Void
    @State private var isHovered = false

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "bookmark.fill")
                .foregroundStyle(.yellow)
                .font(.caption)
                .padding(.top, 2)

            VStack(alignment: .leading, spacing: 2) {
                Text(bookmarked.event.message)
                    .font(.caption)
                    .lineLimit(2)
                Text("\(bookmarked.event.shortSubsystem) · \(bookmarked.event.timeOfDayWithMillis)")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }

            Spacer(minLength: 0)

            Button {
                onRemove()
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .opacity(isHovered ? 1 : 0)
            .help("Remove bookmark")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(isHovered ? Color.accentColor.opacity(0.08) : Color.clear)
        .contentShape(Rectangle())
        .onTapGesture { onSelect() }
        .onHover { isHovered = $0 }
    }
}

// MARK: - FileDocument for export

extension UTType {
    /// HAR is JSON; macOS declares no type for it, so this app imports its
    /// own (see Info.plist's UTImportedTypeDeclarations). Falls back to a
    /// dynamic type, then plain JSON, if the declaration is ever missing.
    static let har = UTType("com.applicaster.beaver.har")
        ?? UTType(filenameExtension: "har", conformingTo: .json)
        ?? .json
}

struct JSONExportDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.json, .har] }
    static var writableContentTypes: [UTType] { [.json, .har] }

    let data: Data

    init(data: Data) { self.data = data }

    init(configuration: ReadConfiguration) throws {
        self.data = configuration.file.regularFileContents ?? Data()
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
}
