//
//  RemoteStripView.swift
//  Beaver
//
//  D101: a TV remote pinned in the Log feed's detail pane, above the
//  player block, while the viewed live app is an LG TV app on another
//  machine (View → TV Remote turns it off). A fixed set of keys for one
//  job, like D99's player block — not a runner for anything (D91).
//

import SwiftUI

struct RemoteStripView: View {
    @Environment(AppEnvironment.self) private var env
    @AppStorage(RemoteStrip.visibleKey) private var enabled = true
    @State private var platform: String?
    @State private var host: String?
    @State private var model: RemoteStripModel?
    @State private var text = ""
    @FocusState private var keysFocused: Bool

    private var liveSessionId: Int64? {
        env.viewingSessionId.flatMap { env.isLive($0) ? $0 : nil }
    }

    /// The TV the strip drives; nil when it doesn't show.
    private var shownHost: String? {
        RemoteStrip.isShown(enabled: enabled, isLive: liveSessionId != nil, platform: platform, host: host) ? host : nil
    }

    /// The Mac keys the strip takes while its "TV" label has focus; plain ones only.
    private static let keyboard: [KeyEquivalent: RemoteStrip.Keyboard] = [
        .leftArrow: .left, .rightArrow: .right, .upArrow: .up, .downArrow: .down,
        .return: .returnKey, .escape: .escape, .delete: .delete,
    ]

    var body: some View {
        // A VStack, not a Group: a hidden Group's .task never runs (see PlayerControlsView).
        VStack(spacing: 0) {
            if let model, model.host == shownHost, let state = model.state {
                Divider()
                strip(model, state).padding(.horizontal, 12).padding(.vertical, 8)
            }
        }
        // The viewed session's platform (the storage harvest may change it) and address.
        .task(id: liveSessionId) {
            platform = nil
            host = nil
            guard let id = liveSessionId else { return }
            let changes = await env.store.changes()
            host = await env.host(of: id)
            platform = try? await env.store.sessions().first { $0.id == id }?.platform
            for await change in changes {
                if case .sessionUpdated(let session) = change, session.id == id { platform = session.platform }
            }
        }
        // Showing touches no network: the first state is the key store's.
        .task(id: shownHost) {
            model?.stop()
            model = nil
            text = ""  // typed for another TV (often a password): it doesn't follow to this one
            guard let shownHost else { return }
            let m = RemoteStripModel(remotes: env.remotes, host: shownHost)
            model = m
            await m.refresh()
        }
        .onDisappear { model?.stop() }
    }

    @ViewBuilder
    private func strip(_ model: RemoteStripModel, _ state: RemoteStripModel.State) -> some View {
        switch state {
        case .unpaired:
            line("LG TV at \(model.host) isn't paired", button: "Pair…",
                 help: "Pair with the TV: accept the prompt it shows") { model.pair() }
        case .pairing:
            line("Accept the prompt on the TV…", button: "Cancel",
                 help: "Stop waiting for the TV's prompt") { model.cancelPairing() }
        case .error(let reason, .pair):
            line(reason, button: "Pair…", help: "Pair with the TV again: accept the prompt it shows") { model.pair() }
        case .error(let reason, .retry):
            line(reason, button: "Retry", help: "Dismiss this and try again") { Task { await model.refresh() } }
        case .ready:
            VStack(alignment: .leading, spacing: 6) {
                // Two rows in the usual pane; one when it's wide enough, three when it's narrowest.
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) { label(model); nav(model); media(model); textRow(model) }
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 8) { label(model); nav(model); media(model) }
                        textRow(model)
                    }
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 8) { label(model); nav(model) }
                        media(model)
                        textRow(model)
                    }
                }
                if let note = model.note {
                    Text(note).font(.caption).foregroundStyle(.secondary)
                }
            }
        }
    }

    private func line(_ text: String, button: String, help: String, action: @escaping () -> Void) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(text).font(.caption).lineLimit(3).help(text)
            Spacer(minLength: 8)
            Button(button, action: action).controlSize(.small).help(help)
        }
    }

    // MARK: - Keys

    /// Click it, then the Mac's arrows, Return and Esc/⌫ drive the TV. Only
    /// this label takes them: the text field and the Log feed keep their keys.
    private func label(_ model: RemoteStripModel) -> some View {
        Text("TV")
            .font(.caption.weight(.semibold))
            .foregroundStyle(keysFocused ? Color.accentColor : .secondary)
            .padding(.horizontal, 4)
            .focusable()
            .focused($keysFocused)
            .onTapGesture { keysFocused = true }
            .onKeyPress(keys: Set(Self.keyboard.keys), phases: .down) { press in
                guard keysFocused, press.modifiers.isDisjoint(with: [.command, .option, .control]),
                      let key = Self.keyboard[press.key] else { return .ignored }
                model.press(RemoteStrip.key(for: key))
                return .handled
            }
            .help("Click, then use the arrow keys, Return (OK) and Esc or ⌫ (Back) to drive the TV")
            .accessibilityLabel("TV remote keyboard")
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { keysFocused = true }
    }

    private func nav(_ model: RemoteStripModel) -> some View {
        HStack(spacing: 2) {
            key(.left, "chevron.left", "Left", model)
            key(.up, "chevron.up", "Up", model)
            key(.down, "chevron.down", "Down", model)
            key(.right, "chevron.right", "Right", model)
            Button { model.press(.ok) } label: {
                Text("OK").font(.caption.weight(.semibold)).frame(minWidth: 24, minHeight: 22)
            }
            .buttonStyle(.borderless).disabled(model.sending).help("OK").accessibilityLabel("OK")
            key(.back, "arrow.uturn.backward", "Back", model)
            key(.home, "house", "Home (leaves the app)", model)
        }
    }

    private func media(_ model: RemoteStripModel) -> some View {
        HStack(spacing: 2) {
            key(.rewind, "backward.fill", "Rewind", model)
            key(.play, "play.fill", "Play", model)
            key(.pause, "pause.fill", "Pause", model)
            key(.fastForward, "forward.fill", "Fast forward", model)
        }
    }

    /// Return sends the text into the field the TV's keyboard is open for; it clears once sent.
    private func textRow(_ model: RemoteStripModel) -> some View {
        HStack(spacing: 4) {
            TextField("Type text…", text: $text)
                .textFieldStyle(.roundedBorder)
                .controlSize(.small)
                .frame(minWidth: 120, idealWidth: 180)
                .onSubmit {
                    // Cleared only once the TV took it, and only if the person hasn't typed on
                    // meanwhile: a dropped or failed send keeps the text (often a password).
                    let typed = text
                    model.send(text: typed) { if text == typed { text = "" } }
                }
                .help("Return types this into the field the TV's on-screen keyboard is open for")
                .accessibilityLabel("Text to type on the TV")
            button("return", "Enter on the TV's keyboard", model.sending) { model.enter() }
            button("camera", "Copy a screenshot of the TV", model.sending) { model.screenshot() }
        }
    }

    private func key(_ key: RemoteKey, _ symbol: String, _ help: String, _ model: RemoteStripModel) -> some View {
        button(symbol, help, model.sending) { model.press(key) }
    }

    private func button(_ symbol: String, _ help: String, _ busy: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).frame(width: 22, height: 22)
        }
        .buttonStyle(.borderless)
        .disabled(busy)
        .help(help)
        .accessibilityLabel(help)
    }
}
