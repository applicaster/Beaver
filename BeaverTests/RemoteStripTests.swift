import Testing
@testable import BeaverCore

@Suite("TV remote strip: when it shows, which keys it takes (D101)")
struct RemoteStripTests {

    @Test func shown() {
        #expect(RemoteStrip.isShown(enabled: true, isLive: true, platform: "lg_tv", host: "192.168.1.68"))
        #expect(!RemoteStrip.isShown(enabled: false, isLive: true, platform: "lg_tv", host: "192.168.1.68"))
        #expect(!RemoteStrip.isShown(enabled: true, isLive: false, platform: "lg_tv", host: "192.168.1.68"))
        #expect(!RemoteStrip.isShown(enabled: true, isLive: true, platform: "vidaa", host: "192.168.1.68"))
        #expect(!RemoteStrip.isShown(enabled: true, isLive: true, platform: nil, host: "192.168.1.68"))
        #expect(!RemoteStrip.isShown(enabled: true, isLive: true, platform: "lg_tv", host: nil))
        #expect(!RemoteStrip.isShown(enabled: true, isLive: true, platform: "lg_tv", host: "127.0.0.1"))
    }

    @Test("A changed certificate offers Pair… (Retry would fail again); other errors offer Retry")
    func errorAction() {
        #expect(RemoteStrip.errorAction(for: TVRemoteError.certificateChanged(host: "192.168.1.68")) == .pair)
        #expect(RemoteStrip.errorAction(for: TVRemoteError.unreachable(host: "192.168.1.68", reason: "x")) == .retry)
        #expect(RemoteStrip.errorAction(for: TVRemoteError.busy(host: "192.168.1.68")) == .retry)
    }

    @Test func keyboard() {
        #expect(RemoteStrip.key(for: .left) == .left)
        #expect(RemoteStrip.key(for: .right) == .right)
        #expect(RemoteStrip.key(for: .up) == .up)
        #expect(RemoteStrip.key(for: .down) == .down)
        #expect(RemoteStrip.key(for: .returnKey) == .ok)
        #expect(RemoteStrip.key(for: .escape) == .back)
        #expect(RemoteStrip.key(for: .delete) == .back)
    }

    @Test("The TV's field follows the Mac's (D105): only what changed is erased and added, whatever the edit")
    func typing() {
        #expect(RemoteStrip.typing(from: "", to: "") == nil)
        #expect(RemoteStrip.typing(from: "news", to: "news") == nil)
        #expect(RemoteStrip.typing(from: "", to: "n") == .add("n", giving: "n"))
        #expect(RemoteStrip.typing(from: "news", to: "new") == .erase(1, leaving: "new"))
        // Whatever the person did in between (typed on, pasted, changed the middle), the steps end at the newest text.
        for (from, to) in [("", "привет"), ("helo", "hello"), ("hello", ""), ("ab👍🏽", "ab"), ("e", "e\u{301}t"), ("news", "sport")] {
            var field = "before " + from, onTV = from, steps = 0
            while let step = RemoteStrip.typing(from: onTV, to: to), steps < 5 {
                switch step {
                case .erase(let count, _): field = String(field.dropLast(count))
                case .add(let added, _): field += added
                }
                onTV = step.result
                steps += 1
            }
            #expect(field == "before " + to)
            #expect(steps <= 2)
        }
    }

    @Test("Letters start text on the TV; arrows, Return, Esc, Backspace and a lone space don't")
    func typedKeys() {
        #expect(RemoteStrip.typed("a", after: "") == "a")
        #expect(RemoteStrip.typed("ж", after: "") == "ж")
        #expect(RemoteStrip.typed("7", after: "") == "7")
        #expect(RemoteStrip.typed(" ", after: "a") == " ")
        for none in ["", " ", "\r", "\u{1B}", "\u{7F}", "\t", "\u{F700}", "\u{F704}"] {
            #expect(RemoteStrip.typed(none, after: "") == nil, "\(none.debugDescription)")
        }
    }

    // MARK: - The window's other keys (D110)

    @Test("Each key's Mac key, and which of them a text field with the focus leaves on")
    func shortcuts() {
        let table: [(RemoteKey, String, inText: Bool)] = [
            (.home, "⇧⌘H", true), (.menu, "⇧⌘M", true), (.info, "⌘I", true), (.input, "⇧⌘I", true), (.mute, "⌥⌘↓", true),
            (.volumeUp, "⌘↑", false), (.volumeDown, "⌘↓", false), (.rewind, "⌘←", false), (.fastForward, "⌘→", false),
        ]
        for (key, label, inText) in table {
            #expect(RemoteStrip.buttonShortcut(for: key, textFocused: false)?.label == label)
            #expect(RemoteStrip.buttonShortcut(for: key, textFocused: true)?.label == (inText ? label : nil))
        }
        // The buttons never take a space: it belongs to a text.
        for (key, label) in [(RemoteKey.play, "Space"), (.pause, "⇧Space")] {
            #expect(RemoteStrip.shortcuts[key]?.label == label)
            for focused in [true, false] { #expect(RemoteStrip.buttonShortcut(for: key, textFocused: focused) == nil) }
        }
        #expect(Set(RemoteStrip.shortcuts.keys) == Set(table.map(\.0) + [.play, .pause]), "the digits and colors have none")
    }

    @Test("No Mac key is there twice, and none is Beaver's or macOS's")
    func shortcutsAreFree() {
        let labels = RemoteStrip.shortcuts.values.map(\.label)
        #expect(Set(labels).count == labels.count)
        // Every `.keyboardShortcut` in the app. A new one belongs here too.
        let beaver = ["⌘F", "⌘G", "⇧⌘G", "⌘K", "⌘R", "⇧⌘C", "⌥⌘R", "⌥⌘F", "⌥⌘P", "⌥⌘N", "⌥⌘←", "⌥⌘→"] + (1...9).map { "⌘\($0)" }
        let macOS = ["⌘H", "⌥⌘H", "⌘M", "⌥⌘M", "⌘W", "⌥⌘W", "⇧⌘W", "⌘Q", "⌥⌘Q", "⇧⌘Q", "⌘,", "⌘?", "⇧⌘/", "⌘`", "⌘Space", "⌥⌘Space",
                     "⌘Z", "⇧⌘Z", "⌘X", "⌘C", "⌘V", "⌥⇧⌘V", "⌘A", "⇧⌘3", "⇧⌘4", "⇧⌘5", "⌥⌘D"]
        #expect(Set(labels).isDisjoint(with: beaver + macOS))
    }

    @Test("Space is Play and ⇧Space is Pause until a text begins; only in the window, and only where the remote has the key")
    func space() {
        func key(_ shift: Bool, _ text: String = "", _ keys: [RemoteKey] = RemoteKey.allCases, window: Bool = true) -> RemoteKey? {
            RemoteStrip.spaceKey(shift: shift, after: text, keys: keys, inWindow: window)
        }
        #expect(key(false) == .play)
        #expect(key(true) == .pause)
        for shift in [false, true] {
            #expect(key(shift, "a") == nil)
            #expect(RemoteStrip.typed(" ", after: "a") == " ")
            #expect(key(shift, window: false) == nil)
        }
        #expect(key(false, "", [.pause]) == nil)
        #expect(key(true, "", [.play]) == nil)
    }

    @Test("A window button's tooltip ends with its Mac key")
    func help() {
        #expect(RemoteStrip.help("Home (leaves the app)", for: .home, holds: true) == "Home (leaves the app) · ⇧⌘H")
        #expect(RemoteStrip.help("Pause", for: .pause, holds: false) == "Pause · ⇧Space")
        #expect(RemoteStrip.help("Back", for: .back, holds: true) == "Back · Esc or ⌫")
        #expect(RemoteStrip.help("OK", for: .ok, holds: false) == "OK · Return")
        #expect(RemoteStrip.help("OK", for: .ok, holds: true) == "OK · Return, hold for a long press")
        #expect(RemoteStrip.help("Stop", for: .stop, holds: true) == "Stop")
    }

    private func rows(_ driver: RemoteDriver) -> [String] {
        RemoteStrip.keyList(for: driver).flatMap(\.rows).map { "\($0.keys): \($0.action)" }
    }

    @Test("The list of keys (ⓘ) has a row for everything a Samsung TV's remote answers to")
    func wholeKeyList() {
        #expect(RemoteStrip.keyList(for: .samsung()).map(\.title) == ["Moving", "Playback and volume", "The rest"])
        #expect(rows(.samsung()) == [
            "↑ ↓ ← →: Move (hold to repeat)", "Return: OK", "Hold Return: Long press of OK", "Esc or ⌫: Back",
            "Space: Play", "⇧Space: Pause", "⌘←: Rewind", "⌘→: Fast forward", "⌘↑: Volume up", "⌘↓: Volume down", "⌥⌘↓: Mute",
            "⇧⌘H: Home", "⇧⌘M: Menu", "⌘I: Info", "⇧⌘I: Input",
            "Letters: Type on the TV", "⌫ while typing: Erase", "Return while typing: Enter on the TV",
        ])
        #expect(RemoteStrip.keyNotes(for: .samsung()).count == 3)
    }

    @Test("What a TV's remote lacks has no row, and no shortcut is missing from the list", arguments: RemoteDriver.all.map(\.id))
    func keyListFollowsTheRemote(_ id: String) throws {
        let driver = try #require(RemoteDriver.named(id))
        let rows = rows(driver), keys = RemoteStrip.keyList(for: driver).flatMap(\.rows).map(\.keys)
        for (key, shortcut) in RemoteStrip.shortcuts { #expect(keys.contains(shortcut.label) == driver.keys.contains(key), "\(key)") }
        #expect(rows.contains("Hold Return: Long press of OK") == (id != "lg"))
        #expect(rows.contains("⇧⌘I: Input") == (id != "appletv"))
        #expect(rows.contains("Return while typing: Enter on the TV") == driver.hasEnter)
    }

    @Test("A remote with two keys and nothing else: two rows, no empty group, and only the window's note")
    func shortKeyList() {
        let driver = FakeRemoteDriver.driver(id: "x", capabilities: [.keys], keys: [.up, .play], log: .init())
        #expect(rows(driver) == ["↑: Move (hold to repeat)", "Space: Play"])
        #expect(RemoteStrip.keyList(for: driver).map(\.title) == ["Moving", "Playback and volume"])
        #expect(RemoteStrip.keyNotes(for: driver) == ["A line around the window: the Mac's keys go to the TV."])
    }
}
