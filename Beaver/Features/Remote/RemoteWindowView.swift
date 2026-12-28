//
//  RemoteWindowView.swift
//  Beaver
//
//  D105: the TV Remote window. A list of TVs, the selected one's remote,
//  and nothing about sessions: it works with no app connected. While it
//  shows, it asks the TVs now and then whether they are on, in a way
//  nobody at a TV sees (the selected one D111, the list D113). Nothing
//  else reaches a TV without the person's click, but for one probe (never
//  a prompt) of a connected Android TV app's TV that isn't on the list:
//  which kind it is (D107).
//

import AppKit
import SwiftUI

struct RemoteWindowView: View {
    static let id = "tv-remote"
    /// The selected TV's address.
    static let selectedKey = "tvRemoteSelected"
    static let onTopKey = "tvRemoteOnTop"
    /// The width the person dragged the window to (D105). The system keeps no frame for a window it doesn't restore.
    static let widthKey = "tvRemoteWidth"
    static let narrowest: CGFloat = 380, widest: CGFloat = 760
    /// The width the window opens with: as it was left, 380 the first time.
    static var openingWidth: CGFloat { min(max(UserDefaults.standard.double(forKey: widthKey), narrowest), widest) }
    /// `selected` when the TV left its address: matches none, and isn't empty, which lets an only TV be chosen by itself.
    private static let gone = "gone"
    private static let corner: CGFloat = if #available(macOS 26, *) { 16 } else { 10 }

    @Environment(AppEnvironment.self) private var env
    @AppStorage(Self.selectedKey) private var selected = ""
    @AppStorage(Self.onTopKey) private var onTop = false
    @AppStorage(Self.widthKey) private var width = Double(Self.narrowest)
    /// The content's height at the window's width.
    @State private var fits: CGFloat?
    /// Nil until the list has been read.
    @State private var tvs: [SavedTV]?
    /// Connected apps' TVs that aren't on the list.
    @State private var connected: [SavedTV] = []
    @State private var model: RemoteStripModel?
    @State private var editing: RemoteTVSheet.Edit?
    @State private var forgetting: SavedTV?
    @State private var problem: String?
    @State private var showsKeyList = false
    @State private var isVisible = false
    @State private var isKey = false
    /// What the list says of the TVs that aren't chosen (D113), by `key(_:_:)`.
    @State private var listed: [String: RemoteStrip.ListEntry] = [:]
    /// Goes up when the window becomes the key one: the list is asked anew.
    @State private var timesKey = 0

    private var tv: SavedTV? { tvs?.first { $0.host == selected } }
    /// Changes when the window drives another TV, or the same address as another kind of TV.
    private var shownKey: String? { tv.map { Self.key($0.driver, $0.host) } }
    private static func key(_ driver: String, _ host: String) -> String { "\(driver) \(host)" }
    /// `model` once it is the selected TV's.
    private var current: RemoteStripModel? {
        model.flatMap { $0.host == tv?.host && $0.driver.id == tv?.driver && $0.state != nil ? $0 : nil }
    }
    /// Changes when the TV should be asked whether it is on from now on, or no longer (nil).
    private var asksPower: String? {
        guard isVisible, let current, let shownKey else { return nil }
        return "\(shownKey) \(current.powerAsks)"
    }
    /// Changes when the list should be asked anew, or no longer (nil).
    private var asksList: [String]? {
        isVisible ? ["\(timesKey)"] + (tvs ?? []).map { Self.key($0.driver, $0.host) }.sorted() : nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            header
            if let tv {
                HStack(spacing: 8) {
                    Text(subtitle(tv)).textSelection(.enabled)
                    if let power = current?.power { indicator(power) }
                }
                .font(.caption).foregroundStyle(.secondary)
                if let model = current {
                    // Another TV is another view: text typed for the last one (often a password) doesn't follow.
                    RemoteControlsView(model: model, layout: .window, title: tv.title, showsKeyList: $showsKeyList).id(shownKey)
                }
            } else if tvs != nil {
                ContentUnavailableView {
                    Label(tvs?.isEmpty == true ? "No TVs yet" : "Choose a TV", systemImage: "av.remote")
                } description: {
                    Text(tvs?.isEmpty == true
                        ? "Add a TV by its IP address (its network settings show it), then pair it once."
                        : "Only the TV you choose gets the keys.")
                } actions: {
                    if tvs?.isEmpty == true { Button("Add TV…") { editing = .add } }
                }
                .frame(height: 220)  // It shrinks to nothing in a window sized by its content.
            }
            if let problem { Text(problem).font(.caption).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true) }
        }
        .padding(14)
        // The width is the person's, between these two; the pad keeps its size, what holds text takes the rest.
        .frame(minWidth: Self.narrowest, maxWidth: Self.widest, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
        // A window sized by its content follows a height that is said outright; left to itself it keeps the one it had
        // when a new width needs fewer lines, with the content and the border adrift in the middle.
        .onGeometryChange(for: CGSize.self) { $0.size } action: { (width, fits) = (Double($0.width), $0.height) }
        .frame(height: fits, alignment: .top)
        .background(WindowWatch(isVisible: $isVisible, isKey: $isKey))
        .overlay {
            // The Mac's keys go to the TV now.
            if isKey {
                // ponytail: a guess at the window's own corners (no toolbar: 16 pt on macOS 26, 10 before). SwiftUI documents no
                // container shape for a window, so nothing gives the number; change it if the line and a corner part.
                RoundedRectangle(cornerRadius: Self.corner)
                    .strokeBorder(Color.accentColor, lineWidth: 1.5)
                    .ignoresSafeArea()
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
        .task {
            // Subscribed before the first read, so nothing falls between them.
            let changes = env.remotes.changes()
            await load()
            for await _ in changes { await load() }
        }
        .task(id: env.live.sessionIds) {
            let changes = await env.store.changes()
            await loadConnected()
            // The platform comes with the handshake, and the storage harvest may change it.
            for await change in changes { if case .sessionUpdated = change { await loadConnected() } }
        }
        .task(id: shownKey) {
            // The one chosen until now goes on in the list with what its indicator said.
            if let model, let power = model.power {
                listed[Self.key(model.driver.id, model.host)] = .init(state: .power(power), at: .now)
            }
            model?.stop()
            model = nil
            problem = nil
            guard let tv, let driver = RemoteDriver.named(tv.driver) else { return }
            let m = RemoteStripModel(remotes: env.remotes, host: tv.host, driver: driver)
            model = m
            await m.refresh()
            await m.watch()
        }
        .task(id: asksPower) { if asksPower != nil { await current?.followPower() } }
        .onChange(of: isKey) { if isKey { timesKey += 1 } }
        .task(id: asksList) { if asksList != nil { await followList() } }
        .onDisappear { model?.stop() }
        .sheet(item: $editing) { edit in RemoteTVSheet(edit: edit) { selected = $0.host } }
        .confirmationDialog("Forget \(forgetting?.title ?? "this TV")?", isPresented: .init(
            get: { forgetting != nil }, set: { if !$0 { forgetting = nil } }), presenting: forgetting) { tv in
            Button("Forget", role: .destructive) { change { try await env.remotes.forget(tv.host) } }
        } message: { _ in Text("Beaver deletes its key for this TV. To use it again, pair it again.") }
    }

    private var header: some View {
        // Read here, not in the menu's content: a menu opened once wouldn't hear of a state that changed since.
        let rows = (tvs ?? []).map { (tv: $0, title: listTitle($0)) }
        return HStack(spacing: 8) {
            Menu {
                ForEach(rows, id: \.tv.id) { row in
                    Toggle(row.title, isOn: .init(get: { row.tv.host == selected }, set: { _ in selected = row.tv.host }))
                }
                if !connected.isEmpty {
                    Section("Connected now") {
                        ForEach(connected) { item in
                            Button(item.title) {
                                change {
                                    try await env.remotes.save(item.host, driver: item.driver)
                                    selected = item.host
                                }
                            }
                        }
                    }
                }
                Divider()
                Button("Add TV…") { editing = .add }
            } label: {
                Text(tv?.title ?? "Choose a TV").font(.headline).lineLimit(1)
            }
            .help(tv?.title ?? "Choose a TV")  // A long name is cut.
            .accessibilityLabel("TV")
            Menu {
                if let tv {
                    // The power button is disabled with the keys while the TV isn't paired or can't be reached, which is
                    // what one that is off looks like.
                    Button("Power On") { model?.powerOn() }
                    Divider()
                    Button("Rename…") { editing = .rename(tv) }
                    // A simulator's address is its UDID, which never changes (D106).
                    if RemoteHost.simulatorUDID(tv.host) == nil { Button("Change Address…") { editing = .move(tv) } }
                    Divider()
                    Button("Forget…", role: .destructive) { forgetting = tv }
                }
            } label: { Image(systemName: "ellipsis.circle") }
                .menuIndicator(.hidden).fixedSize().disabled(tv == nil)
                .help("Power on, rename, change the address of or forget this TV").accessibilityLabel("This TV")
            let driver = tv.flatMap { RemoteDriver.named($0.driver) }
            Button { showsKeyList.toggle() } label: { Image(systemName: "info.circle") }
                .disabled(driver == nil)
                .help("Keyboard shortcuts").accessibilityLabel("Keyboard shortcuts")
                .popover(isPresented: $showsKeyList, arrowEdge: .bottom) { if let driver { RemoteKeyList(driver: driver) } }
            Toggle(isOn: $onTop) { Image(systemName: onTop ? "pin.fill" : "pin") }
                .toggleStyle(.button)
                .help("Keep this window above other windows").accessibilityLabel("Keep on top")
        }
    }

    /// "Living Room · On". The chosen TV's row says what its indicator says.
    private func listTitle(_ tv: SavedTV) -> String {
        let word = tv.host == selected ? current?.power?.rawValue
            : RemoteStrip.listWord(listed[Self.key(tv.driver, tv.host)], at: .now)
        return [tv.title, word].compactMap { $0 }.joined(separator: " · ")
    }

    /// Asks the TVs that aren't chosen, all at once, now and then until cancelled.
    private func followList() async {
        while !Task.isCancelled {
            // A row of a TV that wasn't heard goes by itself.
            listed = listed.filter { RemoteStrip.listWord($0.value, at: .now) != nil }
            await withTaskGroup(of: (String, TVRemotes.TVListed).self) { group in
                for tv in tvs ?? [] where tv.host != selected {
                    let key = Self.key(tv.driver, tv.host)
                    group.addTask { [remotes = env.remotes] in (key, await remotes.listed(tv.host, driver: tv.driver)) }
                }
                // Each as it comes: an address where nothing answers holds up no other. A cancelled question tells nothing.
                for await (key, answer) in group where !Task.isCancelled {
                    listed[key] = RemoteStrip.listEntry(listed[key], after: answer, at: .now)
                }
            }
            try? await Task.sleep(for: RemoteStrip.listCheck)
        }
    }

    private func indicator(_ power: RemoteStrip.Power) -> some View {
        HStack(spacing: 4) {
            Circle().fill(power == .on ? Color.green : Color.gray).frame(width: 7, height: 7).accessibilityHidden(true)
            Text(power.rawValue).fixedSize()
        }
        .accessibilityElement(children: .combine)
    }

    private func subtitle(_ tv: SavedTV) -> String {
        [tv.kind, tv.host, model?.state == .ready ? "Paired" : nil].compactMap { $0 }.joined(separator: " · ")
    }

    private func load() async {
        let list = await env.remotes.tvs()
        tvs = list
        connected.removeAll { live in list.contains { $0.host == live.host } }
        // With one TV there is nothing to choose. A TV that went (forgotten, moved by an agent) leaves none chosen:
        // the keys never go on to another TV by themselves.
        // Its address isn't kept either: the next TV there isn't the person's choice.
        // ponytail: a TV that moved and another that took its address between two reads go unseen; a `SavedTV` id of its
        // own would tell them apart.
        if selected.isEmpty {
            if list.count == 1 { selected = list[0].host }
        } else if !list.contains(where: { $0.host == selected }) {
            selected = Self.gone
        }
    }

    private func loadConnected() async {
        let sessions = (try? await env.store.sessions()) ?? []
        var found: [SavedTV] = []
        for id in env.live.sessionIds {
            let platform = sessions.first(where: { $0.id == id })?.platform
            guard RemoteDriver.forPlatform(platform) != nil,
                  let host = await env.host(of: id).flatMap(RemoteHost.normalize), !RemoteHost.isThisMac(host),
                  tvs?.contains(where: { $0.host == host }) != true, !found.contains(where: { $0.host == host }),
                  let driver = await env.remotes.driver(forSession: platform, at: host) else { continue }
            found.append(SavedTV(host: host, driver: driver.id))
        }
        guard !Task.isCancelled else { return }
        // Again: a probe takes a while, and the TV may be on the list by now.
        connected = found.filter { live in tvs?.contains { $0.host == live.host } != true }
    }

    private func change(_ body: @escaping () async throws -> Void) {
        problem = nil
        Task { do { try await body() } catch { problem = error.localizedDescription } }
    }
}

/// Whether the view's window can be seen (not closed, minimized, hidden or covered), and whether it is the key window: the
/// one the Mac's keys go to. From the window itself: a sheet over it, or the list of keys if it takes the keyboard, is
/// another window, which `appearsActive` doesn't tell apart.
private struct WindowWatch: NSViewRepresentable {
    @Binding var isVisible: Bool
    @Binding var isKey: Bool

    func makeNSView(context: Context) -> Watcher {
        let view = Watcher()
        view.changed = { [_isVisible, _isKey] window in
            _isVisible.wrappedValue = window?.occlusionState.contains(.visible) == true
            _isKey.wrappedValue = window?.isKeyWindow == true
        }
        return view
    }

    func updateNSView(_ view: Watcher, context: Context) {}

    final class Watcher: NSView {
        var changed: (NSWindow?) -> Void = { _ in }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            NotificationCenter.default.removeObserver(self)
            if let window {
                for name in [NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification,
                             NSWindow.didChangeOcclusionStateNotification,
                             NSWindow.didMiniaturizeNotification, NSWindow.didDeminiaturizeNotification] {
                    NotificationCenter.default.addObserver(self, selector: #selector(windowChanged), name: name, object: window)
                }
            }
            // Not while SwiftUI is still laying the view out.
            DispatchQueue.main.async { [weak self] in self?.windowChanged() }
        }

        @objc private func windowChanged() { changed(window) }
    }
}

/// Add TV, Rename and Change Address: the same few fields.
struct RemoteTVSheet: View {
    enum Edit: Identifiable {
        case add, rename(SavedTV), move(SavedTV)
        var id: String {
            switch self {
            case .add: "add"
            case .rename(let tv): "rename \(tv.host)"
            case .move(let tv): "move \(tv.host)"
            }
        }
    }

    let edit: Edit
    let done: (SavedTV) -> Void
    @Environment(AppEnvironment.self) private var env
    @Environment(\.dismiss) private var dismiss
    @State private var host = ""
    @State private var name = ""
    /// Empty: Beaver asks the TV.
    @State private var driver = ""
    @State private var problem: String?
    @State private var work: Task<Void, Never>?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title).font(.title3.weight(.semibold))
            if let hint { Text(hint).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) }
            Form {
                if asksHost { TextField("IP address", text: $host, prompt: Text("192.168.1.40")) }
                if asksName { TextField("Name", text: $name, prompt: Text("Optional, e.g. Living room")) }
                if case .add = edit {
                    Picker("Kind", selection: $driver) {
                        Text("Automatic").tag("")
                        ForEach(RemoteDriver.all, id: \.id) { Text($0.name).tag($0.id) }
                    }
                }
            }
            .disabled(work != nil)
            if let problem { Text(problem).font(.callout).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true) }
            HStack {
                if work != nil { ProgressView().controlSize(.small) }
                Spacer()
                Button("Cancel") { work?.cancel(); dismiss() }.keyboardShortcut(.cancelAction)
                Button(action) { submit() }.keyboardShortcut(.defaultAction)
                    .disabled(work != nil || asksHost && host.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 340)
        .onAppear {
            switch edit {
            case .add: break
            case .rename(let tv): name = tv.name ?? ""
            case .move(let tv): host = tv.host
            }
        }
    }

    private var title: String {
        switch edit {
        case .add: "Add a TV"
        case .rename: "Rename TV"
        case .move: "Change Address"
        }
    }

    private var hint: String? {
        switch edit {
        case .add: "Turn the TV on. Beaver asks it what kind of TV it is; nothing shows on its screen. "
            + "A tvOS simulator on this Mac goes by its UDID."
        case .rename: nil
        case .move: "The TV stays paired. A fixed address in the router saves doing this again."
        }
    }

    private var action: String {
        if case .add = edit { "Add" } else { "Save" }
    }

    private var asksHost: Bool { if case .rename = edit { false } else { true } }
    private var asksName: Bool { if case .move = edit { false } else { true } }

    // Adding a TV as another kind than it is paired as keeps that key: Pair… is what replaces it, and asks (D107).
    private func submit() {
        problem = nil
        work = Task {
            defer { work = nil }
            do {
                let tv: SavedTV
                switch edit {
                case .add: tv = try await env.remotes.save(host, name: name.isEmpty ? nil : name, driver: driver.isEmpty ? nil : driver)
                case .rename(let old): tv = try await env.remotes.save(old.host, name: name, driver: old.driver)
                case .move(let old): tv = try await env.remotes.move(old.host, to: host)
                }
                guard !Task.isCancelled else { return }
                done(tv)
                dismiss()
            } catch TVRemoteError.noneAnswers {
                problem = "No TV Beaver can drive answers there. Check the address and that the TV is on, or choose its kind to add it anyway."
            } catch TVRemoteError.severalAnswer {
                problem = "More than one kind of TV answers there. Choose its kind."
            } catch {
                problem = error.localizedDescription
            }
        }
    }
}
