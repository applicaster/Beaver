//
//  RemoteControlsView.swift
//  Beaver
//
//  D105: the TV remote's keys, text field and camera, and the line that
//  says why they don't work yet (not paired, a code to type, an error).
//  Two layouts of one view: the Log feed's strip (D101) and the TV Remote
//  window. D104: the TV's driver says how it pairs, and what its remote
//  can't do isn't shown.
//

import SwiftUI

struct RemoteControlsView: View {
    enum Layout { case strip, window }

    let model: RemoteStripModel
    let layout: Layout
    /// What the window calls the TV: the power button names it.
    var title = ""
    /// The window's list of Mac keys is open: Esc closes it, and isn't the TV's Back.
    var showsKeyList = Binding.constant(false)
    /// The code the TV shows while pairing; cleared once sent or cancelled.
    @State private var code = ""
    @State private var showsMore = false
    @State private var asksPower = false
    @FocusState private var keysFocused: Bool
    @FocusState private var textFocused: Bool
    @FocusState private var codeFocused: Bool

    var body: some View {
        switch layout {
        case .strip:
            if model.state == .ready { stripKeys } else { statusLine }
        case .window:
            VStack(spacing: 14) {
                // The keys stay in place while a line explains why they don't work, so the window keeps its size.
                pad.disabled(model.state != .ready)
                if model.state != .ready { statusLine }
            }
        }
    }

    private var statusLine: some View {
        let name = title.isEmpty ? "the TV at \(model.host)" : title
        return statusText
            .confirmationDialog("Pair \(name) as \(model.driver.name)?", isPresented: .init(
                get: { model.replacing != nil }, set: { if !$0 { model.replacing = nil } }), presenting: model.replacing) { _ in
                Button("Pair as \(model.driver.name)", role: .destructive) { model.pair() }
                Button("Cancel", role: .cancel) {}
            } message: { Text(RemoteStrip.replaceWarning($0, by: model.driver, tv: name)) }
    }

    @ViewBuilder
    private var statusText: some View {
        switch model.state {
        case .unpaired:
            line("\(model.driver.name) at \(model.host) isn't paired", button: "Pair…",
                 help: "Pair with the TV: \(Self.pairHow(model))") { Task { await model.askToPair() } }
        case .pairing:
            line(model.checkingCode ? "Checking the code…" : model.driver.texts.pairingLine, button: "Cancel",
                 help: model.driver.pairing == .prompt ? "Stop waiting for the TV's prompt" : "Stop pairing with the TV") {
                model.cancelPairing()
            }
        case .codeEntry:
            codeLine(model)
        case .error(let reason, .pair):
            line(reason, button: "Pair…", help: "Pair with the TV again: \(Self.pairHow(model))") { Task { await model.askToPair() } }
        case .error(let reason, .retry):
            line(reason, button: "Retry", help: "Dismiss this and try again") { Task { await model.refresh() } }
        case .turningOn:
            line("Turning on…", button: "Cancel", help: "Stop waiting for the TV to come on") { model.cancelPowerOn() }
        case .ready, nil:
            EmptyView()
        }
    }

    private var stripKeys: some View {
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
            if let note = model.problem ?? model.note {
                Text(note).font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private static func pairHow(_ model: RemoteStripModel) -> String {
        model.driver.pairing == .prompt ? "accept the prompt it shows" : "type the code it shows"
    }

    /// The TV shows a code: the person types it here. It goes to the TV once, and nowhere else.
    private func codeLine(_ model: RemoteStripModel) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text("Type the code the TV shows").font(.caption).lineLimit(2)
                Spacer(minLength: 8)
                TextField("Code", text: $code)
                    .textFieldStyle(.roundedBorder)
                    .controlSize(.small)
                    .frame(width: 80)
                    .focused($codeFocused)
                    // The person clicked Pair…, or the code they typed was wrong: they type here next.
                    .onAppear { codeFocused = true }
                    .onSubmit { sendCode(model) }
                    .accessibilityLabel("The code the TV shows")
                Button("Pair") { sendCode(model) }
                    .controlSize(.small).disabled(code.isEmpty).help("Pair with the code the TV shows")
                Button("Cancel") {
                    code = ""
                    model.cancelPairing()
                }
                .controlSize(.small).help("Stop pairing with the TV")
            }
            // The window says it under its keys, right above this.
            if layout == .strip, let problem = model.problem { Text(problem).font(.caption).foregroundStyle(.secondary) }
        }
    }

    private func sendCode(_ model: RemoteStripModel) {
        let typed = code.trimmingCharacters(in: .whitespaces)
        code = ""
        model.pair(code: typed)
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
            .modifier(RemoteKeyboard(model: model, focused: keysFocused, inWindow: false, showsKeyList: showsKeyList))
            .help("Click, then use the arrow keys, Return (OK) and Esc or ⌫ (Back) to drive the TV; letters type on it")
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
            if model.driver.keys.contains(.ok) {
                keyButton(.ok) { Text("OK").font(.caption.weight(.semibold)).frame(minWidth: 24, minHeight: 22) }
                    .help("OK").accessibilityLabel("OK")
            }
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

    /// The text goes to the TV as it is typed, into the field its keyboard is open for; Return is that keyboard's Enter.
    /// Only what the driver's remote can do: no text field without `text`, no camera without `screenshot`.
    private func textRow(_ model: RemoteStripModel) -> some View {
        HStack(spacing: 4) {
            if model.driver.capabilities.contains(.text) { textField(model) }
            if model.driver.capabilities.contains(.screenshot) {
                button("camera", "Copy a screenshot of the TV", model.sending) { model.screenshot() }
            }
        }
    }

    @ViewBuilder
    private func textField(_ model: RemoteStripModel) -> some View {
        TextField("Type on the TV…", text: .init(get: { model.text }, set: { model.type($0) }))
            .textFieldStyle(.roundedBorder)
            .controlSize(layout == .strip ? .small : .regular)
            .frame(minWidth: 120, idealWidth: 180)
            .focused($textFocused)
            .onSubmit {
                model.enter()
                keysFocused = true
            }
            .onKeyPress(keys: [.upArrow, .downArrow, .escape], phases: .down) { press in
                // ⌘↑ and ⌘↓ move the cursor (D110).
                guard !press.modifiers.contains(.command) else { return .ignored }
                if press.key == .escape, showsKeyList.wrappedValue {
                    showsKeyList.wrappedValue = false
                    return .handled
                }
                // Up and Down go on to the TV: from a search to its results. Esc only leaves the text.
                keysFocused = true
                if press.key != .escape { model.press(press.key == .upArrow ? .up : .down) }
                return .handled
            }
            .help("Types into the field the TV's on-screen keyboard is open for, as you type. Return is its Enter")
            .accessibilityLabel("Text to type on the TV")
        if model.driver.hasEnter { button("return", "Enter on the TV's keyboard", model.sending) { model.enter() } }
    }

    /// A key the driver's remote lacks isn't shown.
    @ViewBuilder
    private func key(_ key: RemoteKey, _ symbol: String, _ help: String, _ model: RemoteStripModel) -> some View {
        if model.driver.keys.contains(key) {
            keyButton(key) { Image(systemName: symbol).frame(width: 22, height: 22) }.help(help).accessibilityLabel(help)
        }
    }

    /// Every key of the TV is one of these: a click is a short press, and a mouse button kept down is a long one where the
    /// TV can hold the key (D109). In the window a Mac key clicks it too (D110).
    private func keyButton(_ key: RemoteKey, @ViewBuilder label: () -> some View) -> some View {
        Button { model.click(key, repeated: Self.isKeyRepeat) } label: { label() }
            .keyboardShortcut(layout == .window
                ? RemoteStrip.buttonShortcut(for: key, textFocused: textFocused || codeFocused).map(KeyboardShortcut.init) : nil)
            // Every key, also one this TV can't hold (the model ignores a mouse kept down on it): one look for the whole pad.
            .buttonStyle(HeldKeyStyle(model: model, key: key, bordered: layout == .window))
    }

    /// SwiftUI presses a button again for every repeat of its shortcut, and only the event says so.
    private static var isKeyRepeat: Bool {
        guard let event = NSApp.currentEvent, event.type == .keyDown else { return false }
        return event.isARepeat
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

    // MARK: - The window's layout

    private var pad: some View {
        VStack(spacing: 14) {
            HStack(alignment: .center, spacing: 18) {
                Grid(horizontalSpacing: 6, verticalSpacing: 6) {
                    GridRow { gap; big(.up, "chevron.up", "Up"); gap }
                    GridRow {
                        big(.left, "chevron.left", "Left")
                        keyButton(.ok) { Text("OK").fontWeight(.semibold).frame(width: 44, height: 36) }
                            .help(windowHelp("OK", .ok))
                        big(.right, "chevron.right", "Right")
                    }
                    GridRow { gap; big(.down, "chevron.down", "Down"); gap }
                }
                Grid(horizontalSpacing: 6, verticalSpacing: 6) {
                    GridRow { word(.back, "Back"); word(.home, "Home", help: "Home (leaves the app)") }
                    GridRow { word(.menu, "Menu"); word(.info, "Info") }
                    GridRow { word(.exit, "Exit", help: "Exit (leaves the app)"); word(.mute, "Mute") }
                    GridRow {
                        word(.input, "Input", help: "Input: the TV's next source (leaves the app)")
                        if model.driver.capabilities.contains(.power) { powerButton(model.powerButton(title)) }
                    }
                }
            }
            HStack(spacing: 6) {
                big(.rewind, "backward.fill", "Rewind")
                big(.play, "play.fill", "Play")
                big(.pause, "pause.fill", "Pause")
                big(.stop, "stop.fill", "Stop")
                big(.fastForward, "forward.fill", "Fast forward")
            }
            HStack(spacing: 6) {
                big(.volumeDown, "speaker.minus.fill", "Volume down")
                big(.volumeUp, "speaker.plus.fill", "Volume up")
                big(.channelDown, "minus.rectangle", "Channel down")
                big(.channelUp, "plus.rectangle", "Channel up")
            }
            textRow(model)
            if has(.digit0) || has(.red) {
                DisclosureGroup("Digits and colors", isExpanded: $showsMore) { more.padding(.top, 8) }
            }
            Text(model.problem ?? model.note ?? (textFocused || model.typing
                ? "Return \(model.driver.hasEnter ? "= Enter on the TV" : "ends the text") · ⌫ erases · ↑↓ go on"
                : "Arrows, Return, Esc or ⌫, letters · all keys: ⓘ"))
                .font(.caption)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .foregroundStyle(model.problem != nil ? .red : keysFocused ? Color.accentColor : .secondary)
                .help("The Mac's keys drive the TV while this is highlighted: click an empty part of the window")
        }
        .buttonStyle(.bordered)
        .frame(maxWidth: .infinity)
        .contentShape(.rect)
        .focusable()
        .focused($keysFocused)
        .focusEffectDisabled()
        .onTapGesture { keysFocused = true }
        .modifier(RemoteKeyboard(model: model, focused: keysFocused, inWindow: true, showsKeyList: showsKeyList))
        // The window opened, the TV got paired or an error passed: the keyboard works without a click.
        .onChange(of: model.state, initial: true) { if model.state == .ready, !textFocused { keysFocused = true } }
        // The list may have taken the keyboard.
        .onChange(of: showsKeyList.wrappedValue) { _, shown in if !shown, model.state == .ready, !textFocused { keysFocused = true } }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("TV remote")
        .confirmationDialog("Turn off \(title)?", isPresented: $asksPower) {
            Button("Turn Off", role: .destructive) { model.powerOff() }
            Button("Cancel", role: .cancel) {}
        } message: { Text(RemoteStrip.powerOffWarning(for: model.driver, canTurnOn: model.canTurnOn)) }
    }

    /// A click does what the title it was made with says, whatever the model has learned since.
    private func powerButton(_ power: RemoteStrip.PowerButton) -> some View {
        Button {
            switch power.action {
            case .off: asksPower = true
            case .on: model.powerOn()
            case nil: break
            }
        } label: {
            // As wide as the other keys whatever the title: "Power Off" goes over the key's own side padding.
            Text(power.title).fixedSize().frame(width: 44, height: 24)
        }
        .buttonStyle(HeldKeyStyle(model: model, key: nil, bordered: true))
        .disabled(power.action == nil)
        .help(power.help).accessibilityLabel(power.help)
    }

    private var more: some View {
        VStack(spacing: 6) {
            Grid(horizontalSpacing: 6, verticalSpacing: 6) {
                GridRow { digit(.digit1); digit(.digit2); digit(.digit3); digit(.digit4); digit(.digit5) }
                GridRow { digit(.digit6); digit(.digit7); digit(.digit8); digit(.digit9); digit(.digit0) }
            }
            HStack(spacing: 6) {
                color(.red, .red, "Red"); color(.green, .green, "Green")
                color(.yellow, .yellow, "Yellow"); color(.blue, .blue, "Blue")
            }
        }
        .frame(maxWidth: .infinity)
    }

    private var gap: some View { Color.clear.frame(width: 44, height: 36).gridCellUnsizedAxes([.horizontal, .vertical]) }

    private func has(_ key: RemoteKey) -> Bool { model.driver.keys.contains(key) }

    private func windowHelp(_ text: String, _ key: RemoteKey) -> String {
        RemoteStrip.help(text, for: key, holds: model.driver.canHold(key))
    }

    @ViewBuilder
    private func big(_ key: RemoteKey, _ symbol: String, _ help: String) -> some View {
        if has(key) {
            keyButton(key) { Image(systemName: symbol).frame(width: 44, height: 36) }
                .help(windowHelp(help, key)).accessibilityLabel(help)
        }
    }

    @ViewBuilder
    private func word(_ key: RemoteKey, _ title: String, help: String? = nil) -> some View {
        if has(key) {
            keyButton(key) { Text(title).frame(width: 44, height: 24) }.help(windowHelp(help ?? title, key))
        }
    }

    @ViewBuilder
    private func digit(_ key: RemoteKey) -> some View {
        if has(key) { keyButton(key) { Text(key.rawValue).monospacedDigit().frame(width: 28) } }
    }

    @ViewBuilder
    private func color(_ key: RemoteKey, _ color: Color, _ name: String) -> some View {
        if has(key) {
            keyButton(key) { Circle().fill(color).frame(width: 12, height: 12).frame(width: 28) }
                .help(name).accessibilityLabel(name)
        }
    }
}

/// Tells the model when the mouse goes down on a key and when it is off it (D109). Only a `ButtonStyle` of our own sees
/// that: the system's say nothing, so this one is drawn to look like `.bordered` and `.borderless`.
private struct HeldKeyStyle: ButtonStyle {
    let model: RemoteStripModel
    /// Nil: a button of the pad that is no key of the TV (the power button), which only shares the look.
    let key: RemoteKey?
    let bordered: Bool

    func makeBody(configuration: Configuration) -> some View {
        Face(configuration: configuration, bordered: bordered)
            .onChange(of: configuration.isPressed) { _, pressed in
                guard let key else { return }
                if pressed { model.keyDown(key) } else { model.keyUp(key) }
            }
            // A button that goes away under the mouse (the strip lays out anew, the view closes) never says it came up.
            .onDisappear { if let key { model.keyUp(key) } }
    }

    private struct Face: View {
        let configuration: Configuration
        let bordered: Bool
        @Environment(\.isEnabled) private var enabled

        var body: some View {
            if bordered {
                HStack(spacing: 0) { side; configuration.label.padding(.vertical, 4); side }
                    .foregroundStyle(Color(nsColor: enabled ? .controlTextColor : .disabledControlTextColor))
                    .background(Color(nsColor: .systemFill).opacity(configuration.isPressed ? 1 : 0), in: shape)
                    .background(Color(nsColor: .secondarySystemFill).opacity(enabled ? 1 : 0.5), in: shape)
                    .contentShape(shape)
            } else {
                configuration.label
                    .foregroundStyle(configuration.isPressed ? .primary : .secondary)
                    .opacity(enabled ? 1 : 0.5)
                    .contentShape(.rect)
            }
        }

        private var shape: RoundedRectangle { RoundedRectangle(cornerRadius: 6) }
        /// The system's side padding gives way in a row that is short of room.
        private var side: some View { Color.clear.frame(minWidth: 4, idealWidth: 12, maxWidth: 12).frame(height: 0) }
    }
}

/// What ⓘ in the window shows (D110): the Mac keys this TV's remote answers to.
struct RemoteKeyList: View {
    let driver: RemoteDriver

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 16, verticalSpacing: 5) {
                ForEach(RemoteStrip.keyList(for: driver), id: \.self) { group in
                    Text(group.title).font(.headline).padding(.top, 4).accessibilityAddTraits(.isHeader)
                    ForEach(group.rows, id: \.self) { row in
                        GridRow {
                            Text(row.keys)
                            Text(row.action).foregroundStyle(.secondary)
                        }
                        .accessibilityElement(children: .combine)
                    }
                }
            }
            ForEach(RemoteStrip.keyNotes(for: driver), id: \.self) { note in
                Text(note).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(14)
        .frame(width: 320, alignment: .leading)
    }
}

/// The Mac's arrows, Return and Esc or ⌫ as the TV's keys, while `focused`; plain ones only (D101). A held arrow
/// repeats. Letters type on the TV, and then ⌫ erases them and Return is its keyboard's Enter (D105), so a person
/// goes from arrows to text and back without touching the mouse. In the window Space and ⇧Space are Play and Pause
/// until a text begins (D110).
private struct RemoteKeyboard: ViewModifier {
    let model: RemoteStripModel
    let focused: Bool
    let inWindow: Bool
    @Binding var showsKeyList: Bool

    private static let keys: [KeyEquivalent: RemoteStrip.Keyboard] = [
        .leftArrow: .left, .rightArrow: .right, .upArrow: .up, .downArrow: .down,
        // ⌫ is 0x08 to SwiftUI and 0x7F to AppKit.
        .return: .returnKey, .escape: .escape, .delete: .delete, KeyEquivalent("\u{7F}"): .delete,
    ]

    func body(content: Content) -> some View {
        content.onKeyPress(phases: .all) { press in
            if press.phase == .up {
                guard press.key == .return else { return .ignored }
                model.returnUp()
                return .handled
            }
            if focused, press.key == .escape, showsKeyList {
                showsKeyList = false
                return .handled
            }
            // A pairing code is never the TV's text: the keys work only once the TV is paired.
            guard focused, model.state == .ready, press.modifiers.isDisjoint(with: [.command, .control]) else { return .ignored }
            let held = press.phase == .repeat
            if let keyboard = Self.keys[press.key], !press.modifiers.contains(.option) {
                if keyboard == .delete, !model.text.isEmpty {
                    model.type(String(model.text.dropLast()))
                    return .handled
                }
                let key = RemoteStrip.key(for: keyboard)
                guard model.driver.keys.contains(key) || keyboard == .returnKey && model.typing else { return .ignored }
                // A held Return or Esc would press OK or leave screen after screen.
                if keyboard == .returnKey {
                    if !held { model.returnDown() }
                } else if !held { model.press(key) } else if [.up, .down, .left, .right].contains(key) { model.press(key, repeated: true) }
                return .handled
            }
            if press.key == .space, !press.modifiers.contains(.option),
               let key = RemoteStrip.spaceKey(shift: press.modifiers.contains(.shift), after: model.text,
                                              keys: model.driver.keys, inWindow: inWindow) {
                if !held { model.press(key) }
                return .handled
            }
            guard model.driver.capabilities.contains(.text),
                  let typed = RemoteStrip.typed(press.characters, after: model.text) else { return .ignored }
            if !held { model.type(model.text + typed) }
            return .handled
        }
        // Return's up goes to whoever has the keyboard then. Only the key window has it, so any window that stops being
        // the key one while Return is down here is this one.
        .onChange(of: focused) { if !focused { model.returnUp(dropped: true) } }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { _ in model.returnUp(dropped: true) }
        .onDisappear { model.returnUp(dropped: true) }
    }
}

private extension KeyboardShortcut {
    init(_ shortcut: RemoteStrip.Shortcut) {
        var modifiers: EventModifiers = []
        for modifier in shortcut.modifiers {
            switch modifier {
            case .option: modifiers.insert(.option)
            case .shift: modifiers.insert(.shift)
            case .command: modifiers.insert(.command)
            }
        }
        self.init(KeyEquivalent(shortcut.key), modifiers: modifiers)
    }
}
