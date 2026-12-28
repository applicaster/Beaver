//
//  RemoteStrip.swift
//  Beaver
//
//  D101: the rules of the Log feed's TV remote strip that a test can reach.
//  The strip itself is `Features/Remote/`.
//

import Foundation

public enum RemoteStrip {
    /// View → TV Remote in Log Feed; on by default.
    public static let visibleKey = "tvRemoteVisible"

    /// The viewed session is a live app on a kind of TV Beaver drives (its platform, from the handshake and
    /// `applicaster.v2`, is a driver's) on another machine. `host` is its peer address; none, or this Mac's own,
    /// means no TV to drive.
    public static func isShown(enabled: Bool, isLive: Bool, platform: String?, host: String?) -> Bool {
        guard enabled, isLive, RemoteDriver.forPlatform(platform) != nil, let host else { return false }
        return !RemoteHost.isThisMac(host)
    }

    /// What the strip's error line offers.
    public enum ErrorAction: Sendable { case retry, pair }

    /// A changed certificate fails again on Retry, and a code the TV didn't take ended its pairing: only pairing
    /// again (from scratch) gets past them.
    public static func errorAction(for error: any Error) -> ErrorAction {
        switch error as? TVRemoteError {
        case .certificateChanged?, .wrongCode?, .noPairingWaiting?: .pair
        default: .retry
        }
    }

    // MARK: - Is it on (D111)

    /// What the window shows beside a dot: whether the TV is on.
    public enum Power: String, Sendable { case on = "On", off = "Off", noAnswer = "No answer" }

    /// What it shows once the TV was asked quietly; nil: nothing. `answer` nil: another call held the TV, so nothing was
    /// learned. A port that answers doesn't overrule the TV's own word, or Beaver's own power off; neither does a TV that
    /// can't be asked now (over ADB, once the connection is gone), which shows nothing only where "On" or nothing stood.
    public static func power(_ shown: Power?, after answer: TVPower?) -> Power? {
        switch answer {
        case .on: .on
        case .off: .off
        case .noAnswer: .noAnswer
        case .answers: shown == .off ? .off : .on
        case .unknown: shown == .off ? .off : nil
        case nil: shown
        }
    }

    /// How long until the TV is asked again: longer where asking connects and nothing answered.
    public static func nextPowerCheck(_ driver: RemoteDriver, after answer: TVPower?) -> Duration {
        .seconds(driver.quietCheckConnects && answer == .noAnswer ? 30 : 10)
    }

    /// How long a TV gets to say that it is off, once it was told to turn off.
    public static let powerOffSettles = Duration.seconds(3)

    /// How often the window's list asks the TVs that aren't chosen (D113), and how long what they said is shown.
    public static let listCheck = Duration.seconds(30), listFresh = Duration.seconds(60)

    /// The TV can say whether its field took a text, and didn't (D107). The cause seen on a TV: NVIDIA's SHIELD TV app,
    /// open on a phone, holds the TV's keyboard and its reports.
    public static let textNotConfirmed = "The TV didn't confirm the text. A remote app open on a phone may hold the TV's keyboard: close it there."

    /// What the list knows of a TV, and since when.
    public struct ListEntry: Equatable, Sendable {
        enum State: Equatable, Sendable { case notPaired, otherNetwork, power(Power?) }
        let state: State
        let at: ContinuousClock.Instant

        func isFresh(at now: ContinuousClock.Instant) -> Bool { at.duration(to: now) <= listFresh }
    }

    /// The TV's next entry. One that taught nothing (the TV was held, or can't be asked now) doesn't make an old answer new.
    public static func listEntry(_ last: ListEntry?, after listed: TVRemotes.TVListed, at now: ContinuousClock.Instant) -> ListEntry? {
        switch listed {
        case .notPaired: return ListEntry(state: .notPaired, at: now)
        case .otherNetwork: return ListEntry(state: .otherNetwork, at: now)
        case .asked(nil): return last
        case .asked(let answer):
            var shown: Power?
            if let last, last.isFresh(at: now), case .power(let power) = last.state { shown = power }
            let next = power(shown, after: answer)
            return ListEntry(state: .power(next), at: answer == .unknown && next != nil ? last?.at ?? now : now)
        }
    }

    /// What the list says after the TV's name; nil: nothing.
    public static func listWord(_ entry: ListEntry?, at now: ContinuousClock.Instant) -> String? {
        guard let entry, entry.isFresh(at: now) else { return nil }
        switch entry.state {
        case .notPaired: return "Not paired"
        case .otherNetwork: return "Other network"
        case .power(let power): return power?.rawValue
        }
    }

    /// The window's one power button: its title follows the TV's state, and a click does what the title said.
    public struct PowerButton: Equatable, Sendable {
        /// `off` asks the person first.
        public enum Action: Sendable { case off, on }
        public let title: String
        /// Nil: the button is disabled.
        public let action: Action?
        /// Its tooltip and VoiceOver label: they name the TV.
        public let help: String
    }

    /// `power` and `asked`: what the TV said last, and whether it was asked at all. `settling`: it was told to turn off, and
    /// has had no time to say so. `tv`: what the window calls it. `keysWork` false: the window has its keys disabled (the
    /// TV isn't paired, or a key failed), this button with them, and says where the way on is.
    public static func powerButton(power: Power?, asked: Bool, turningOn: Bool, settling: Bool, canTurnOn: Bool, tv: String,
                                   keysWork: Bool = true) -> PowerButton {
        if turningOn { return PowerButton(title: "Power On", action: nil, help: "Turning \(tv) on…") }
        if settling { return PowerButton(title: "Power Off", action: nil, help: "\(tv) was just told to turn off") }
        if !asked { return PowerButton(title: "Power", action: nil, help: "Asking \(tv) whether it is on…") }
        switch power {
        case .on, nil: return PowerButton(title: "Power Off", action: .off, help: "Turn \(tv) off")
        case .off, .noAnswer:
            guard keysWork || !canTurnOn else {
                return PowerButton(title: "Power On", action: nil, help: "To turn \(tv) on now: Power On in the ⋯ menu")
            }
            return canTurnOn ? PowerButton(title: "Power On", action: .on, help: "Turn \(tv) on")
                : PowerButton(title: "Power Off", action: nil, help: "Beaver can't turn \(tv) on: turn it on with its own remote")
        }
    }

    /// What the person reads before the TV is turned off.
    public static func powerOffWarning(for driver: RemoteDriver, canTurnOn: Bool) -> String {
        "The app on it disconnects" + (canTurnOn ? ". Power On turns it back on, if the TV allows it."
            : ", and Beaver can't turn the TV back on: someone presses its remote.")
            + (driver.drivesItsScreen ? " The TV it is plugged into may turn off with it." : "")
    }

    /// What the person reads before a pairing that ends the TV's pairing as another kind (D107). `tv`: what the window calls it.
    public static func replaceWarning(_ old: RemoteDriver, by new: RemoteDriver, tv: String) -> String {
        let lost = old.lost(to: new)
        return "Beaver keeps one pairing per TV, and \(tv) is paired as \(old.name). Pairing it as \(new.name) ends that"
            + (lost.isEmpty ? "." : ", and with it: " + lost.joined(separator: ", ") + ".") + " To go back, pair it as \(old.name) again."
    }

    /// What became of a power on. `lasts`: it stays until the next key, and isn't gone in 2 s.
    public static func powerOnNote(_ result: TVRemotes.PowerOn, for driver: RemoteDriver) -> (text: String, lasts: Bool) {
        switch result.outcome {
        case .alreadyOn: ("The TV is on already", false)
        case .on(let after): ("On after \(Int(after / .seconds(1))) s", false)
        case .sent: ("Sent. This TV doesn't say whether it is on", false)
        case .noAnswerYet: ("Sent; no answer yet: check \(driver.texts.wakeCheck).", true)
        }
    }

    /// One step towards the TV's field holding what the Mac's does (D105).
    public enum Typing: Equatable, Sendable {
        case erase(Int, leaving: String)
        case add(String, giving: String)

        /// What the field holds of the person's text after it.
        public var result: String {
            switch self { case .erase(_, let text), .add(_, let text): text }
        }
    }

    /// `onTV`: what the TV took so far. Nil when that is `wanted`. Text the field held before is never touched.
    public static func typing(from onTV: String, to wanted: String) -> Typing? {
        let same = zip(onTV, wanted).prefix { $0 == $1 }.count
        if same < onTV.count { return .erase(onTV.count - same, leaving: String(onTV.prefix(same))) }
        if same < wanted.count { return .add(String(wanted.dropFirst(same)), giving: wanted) }
        return nil
    }

    /// Whether a key may take the TV's focus off the field being typed into. The volume doesn't: the text goes on after it.
    public static func endsText(_ key: RemoteKey) -> Bool { ![.volumeUp, .volumeDown, .mute].contains(key) }

    /// What a key pressed while the remote's keys have the keyboard types on the TV; nil for a key that types nothing
    /// (an arrow, Return, Esc). A space alone starts no text.
    public static func typed(_ characters: String, after text: String) -> String? {
        let types = !characters.isEmpty && characters.unicodeScalars.allSatisfy {
            // F700–F8FF: AppKit's function keys (arrows, F1, Page Up).
            !CharacterSet.controlCharacters.contains($0) && !(0xF700...0xF8FF).contains($0.value)
        }
        return types && !(text.isEmpty && characters == " ") ? characters : nil
    }

    /// The Mac keys the strip takes while it has keyboard focus. Nothing else.
    public enum Keyboard: CaseIterable, Sendable {
        case left, right, up, down, returnKey, escape, delete

        var label: String {
            switch self {
            case .left: "←"
            case .right: "→"
            case .up: "↑"
            case .down: "↓"
            case .returnKey: "Return"
            case .escape: "Esc"
            case .delete: "⌫"
            }
        }
    }

    public static func key(for keyboard: Keyboard) -> RemoteKey {
        switch keyboard {
        case .left: .left
        case .right: .right
        case .up: .up
        case .down: .down
        case .returnKey: .ok
        case .escape, .delete: .back
        }
    }

    // MARK: - The TV Remote window's other keys (D110)

    /// The Mac key of a key of the TV.
    public struct Shortcut: Hashable, Sendable {
        /// In the order a Mac's menu shows them.
        public enum Modifier: CaseIterable, Sendable { case option, shift, command }

        /// An arrow is AppKit's function key, which is also what SwiftUI calls it.
        public let key: Character
        public let modifiers: Set<Modifier>
        /// Whether it works while the window's text field has the focus. ⌘ with an arrow moves the cursor there, and the
        /// window's buttons get a key before the field does, so Beaver has to take it off them.
        public let inText: Bool

        init(_ key: Character, _ modifiers: Set<Modifier>, inText: Bool = true) {
            (self.key, self.modifiers, self.inText) = (key, modifiers, inText)
        }

        static let up: Character = "\u{F700}", down: Character = "\u{F701}"
        static let left: Character = "\u{F702}", right: Character = "\u{F703}"

        /// "⇧⌘H"
        public var label: String {
            let signs: [Modifier: String] = [.option: "⌥", .shift: "⇧", .command: "⌘"]
            let names: [Character: String] = [Self.up: "↑", Self.down: "↓", Self.left: "←", Self.right: "→", " ": "Space"]
            return Modifier.allCases.filter(modifiers.contains).compactMap { signs[$0] }.joined() + (names[key] ?? key.uppercased())
        }
    }

    /// Power, the digits and the colors have none. Nor do EXIT, STOP and the channels.
    public static let shortcuts: [RemoteKey: Shortcut] = [
        .home: .init("h", [.shift, .command]),
        .menu: .init("m", [.shift, .command]),
        .info: .init("i", [.command]),
        .input: .init("i", [.shift, .command]),
        .mute: .init(Shortcut.down, [.option, .command]),
        .volumeUp: .init(Shortcut.up, [.command], inText: false),
        .volumeDown: .init(Shortcut.down, [.command], inText: false),
        .rewind: .init(Shortcut.left, [.command], inText: false),
        .fastForward: .init(Shortcut.right, [.command], inText: false),
        .play: .init(" ", [], inText: false),
        .pause: .init(" ", [.shift], inText: false),
    ]

    /// What the key's button in the window answers to; nil while that key belongs to the text field. Never Space: a button
    /// would take it out of any text (`spaceKey`).
    public static func buttonShortcut(for key: RemoteKey, textFocused: Bool) -> Shortcut? {
        shortcuts[key].flatMap { $0.modifiers.contains(.command) && ($0.inText || !textFocused) ? $0 : nil }
    }

    /// The key Space or ⇧Space is while the window's keys have the keyboard, until a text begins: then it is a space.
    /// `keys` are the remote's.
    public static func spaceKey(shift: Bool, after text: String, keys: [RemoteKey], inWindow: Bool) -> RemoteKey? {
        guard inWindow, text.isEmpty else { return nil }
        return keys.first { shortcuts[$0] == Shortcut(" ", shift ? [.shift] : [], inText: false) }
    }

    /// What a person presses on the Mac for `key`: the tooltips and the list both say it.
    static func macKey(for key: RemoteKey) -> String? {
        let plain = Keyboard.allCases.filter { self.key(for: $0) == key }.map(\.label)
        return plain.isEmpty ? shortcuts[key]?.label : plain.joined(separator: " or ")
    }

    /// A window button's tooltip: what it does, and its Mac key if it has one. `holds`: the remote can hold this key.
    public static func help(_ text: String, for key: RemoteKey, holds: Bool) -> String {
        guard let mac = macKey(for: key) else { return text }
        return "\(text) · \(mac)" + (key == .ok && holds ? ", hold for a long press" : "")
    }

    public struct KeyRow: Hashable, Sendable { public let keys: String; public let action: String }
    public struct KeyGroup: Hashable, Sendable { public let title: String; public let rows: [KeyRow] }

    /// The window's list of Mac keys (ⓘ): only what this kind of remote has.
    public static func keyList(for driver: RemoteDriver) -> [KeyGroup] {
        func row(_ key: RemoteKey, _ action: String) -> KeyRow? {
            driver.keys.contains(key) ? macKey(for: key).map { KeyRow(keys: $0, action: action) } : nil
        }
        let arrows = [RemoteKey.up, .down, .left, .right].filter(driver.keys.contains).compactMap(macKey).joined(separator: " ")
        let types = driver.capabilities.contains(.text), enter = Keyboard.returnKey.label
        let groups: [(String, [KeyRow?])] = [
            ("Moving", [
                arrows.isEmpty ? nil : KeyRow(keys: arrows, action: "Move (hold to repeat)"),
                row(.ok, "OK"),
                driver.canHold(.ok) ? KeyRow(keys: "Hold \(enter)", action: "Long press of OK") : nil,
                row(.back, "Back"),
            ]),
            ("Playback and volume", [
                row(.play, "Play"), row(.pause, "Pause"), row(.rewind, "Rewind"), row(.fastForward, "Fast forward"),
                row(.volumeUp, "Volume up"), row(.volumeDown, "Volume down"), row(.mute, "Mute"),
            ]),
            ("The rest", [
                row(.home, "Home"), row(.menu, "Menu"), row(.info, "Info"), row(.input, "Input"),
                types ? KeyRow(keys: "Letters", action: "Type on the TV") : nil,
                types ? KeyRow(keys: "\(Keyboard.delete.label) while typing", action: "Erase") : nil,
                types && driver.hasEnter ? KeyRow(keys: "\(enter) while typing", action: "Enter on the TV") : nil,
            ]),
        ]
        return groups.map { KeyGroup(title: $0.0, rows: $0.1.compactMap { $0 }) }.filter { !$0.rows.isEmpty }
    }

    /// What the list can't say in a row.
    public static func keyNotes(for driver: RemoteDriver) -> [String] {
        var notes: [String] = []
        if driver.capabilities.contains(.text) { notes.append("While the cursor is in the text field, ⌘ with an arrow moves it, and Space is a space.") }
        if driver.capabilities.contains(.power) {
            notes.append("Power Off and Power On have no key on purpose. "
                + "Power On is also in the ⋯ menu, for a TV that isn't paired or can't be reached.")
        }
        notes.append("A line around the window: the Mac's keys go to the TV.")
        return notes
    }
}
