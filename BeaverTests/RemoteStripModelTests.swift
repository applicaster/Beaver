import Foundation
import Synchronization
import Testing
@testable import BeaverCore

/// D105: what the strip and the TV Remote window do with quick clicks and with typing. Against `FakeRemoteDriver`: no
/// network. Every TV here is its own kind of remote, so its log holds what reached that TV and nothing else.
@Suite("TV remote: keys wait their turn, text follows the keyboard (D105)")
@MainActor
struct RemoteStripModelTests {

    private struct TV {
        let host: String
        let log: FakeRemoteDriver.Log
        let driver: RemoteDriver
        var presses: [String] { log.calls.filter { $0.hasPrefix("press") || $0 == "enter" } }

        init(_ id: String, _ host: String, hasEnter: Bool = true) {
            let log = FakeRemoteDriver.Log()
            // Long enough for a burst of clicks to land behind the first.
            log.update { $0.pressDelay = .milliseconds(60) }
            (self.host, self.log) = (host, log)
            driver = FakeRemoteDriver.driver(id: id, hasEnter: hasEnter, log: log)
        }
    }

    private let a = TV("a", "192.0.2.1"), b = TV("b", "192.0.2.2"), noEnter = TV("c", "192.0.2.3", hasEnter: false)
    private let keys = MemoryRemoteKeyStore()
    private let remotes: TVRemotes

    init() {
        for tv in [a, b, noEnter] { keys.save(RemoteCredential(driver: tv.driver.id, clientKey: "K"), for: tv.host) }
        remotes = TVRemotes(keys: keys, drivers: [a.driver, b.driver, noEnter.driver])
    }

    private func model(_ tv: TV) async -> RemoteStripModel {
        let model = RemoteStripModel(remotes: remotes, host: tv.host, driver: tv.driver)
        await model.refresh()
        return model
    }

    private func idle(_ model: RemoteStripModel) async throws {
        for _ in 0..<500 where model.sending { try await Task.sleep(for: .milliseconds(10)) }
        #expect(!model.sending)
    }

    @Test("Pair… on a TV paired as another kind asks first; nothing reaches the TV before the yes, and no other TV is asked about")
    func replacingAsks() async throws {
        // b's address, driven as a's kind.
        let model = RemoteStripModel(remotes: remotes, host: b.host, driver: a.driver)
        await model.refresh()
        #expect(model.state == .unpaired)
        await model.askToPair()
        #expect(model.replacing?.id == "b" && model.state == .unpaired && a.log.calls.isEmpty)
        #expect(keys.load(b.host)?.driver == "b")
        model.pair()
        try await idle(model)
        #expect(model.state == .ready && keys.load(b.host)?.driver == "a")

        let closed = RemoteStripModel(remotes: remotes, host: b.host, driver: b.driver)
        await closed.refresh()
        closed.stop()
        await closed.askToPair()
        #expect(closed.replacing == nil && !closed.sending)

        let fresh = RemoteStripModel(remotes: remotes, host: "192.0.2.9", driver: a.driver)
        await fresh.refresh()
        await fresh.askToPair()
        #expect(fresh.replacing == nil)
        try await idle(fresh)
        #expect(fresh.state == .ready)
    }

    @Test("The question names the TV, both kinds and what is lost")
    func replaceWarning() {
        let toADB = RemoteStrip.replaceWarning(.googleTV(), by: .androidTV(), tv: "Living room")
        #expect(toADB == "Beaver keeps one pairing per TV, and Living room is paired as Google TV. Pairing it as Android TV ends that, and "
            + "with it: a long press that holds the key for real, typing more than plain ASCII, working with no developer mode on the TV. "
            + "To go back, pair it as Google TV again.")
        #expect(RemoteDriver.androidTV().lost(to: .googleTV())
            == ["screenshots", "launching any app by its package id", "the list of apps", "closing an app"])
        // Another TV at that address: what its remote has and this one hasn't, and nothing of Android's two kinds.
        #expect(RemoteDriver.googleTV().lost(to: .lg()) == ["long presses"])
        #expect(RemoteDriver.lg().lost(to: .lg()).isEmpty)
        #expect(RemoteStrip.replaceWarning(.samsung(), by: .appleTV(), tv: "it").contains("ends that. To go back"))
    }

    @Test("Quick presses all arrive, in order; past five waiting they are dropped")
    func queue() async throws {
        let model = await model(a)
        for key in [RemoteKey.down, .down, .down, .right] { model.press(key) }
        try await idle(model)
        #expect(a.presses == ["press DOWN", "press DOWN", "press DOWN", "press RIGHT"])
        for _ in 0..<10 { model.press(.up) }
        try await idle(model)
        #expect(a.presses.count == 4 + 1 + RemoteStripModel.mostQueued)
    }

    @Test("Another TV chosen, or the window closed, with keys and text waiting: none of it is sent, there or anywhere else")
    func queueEndsWithItsTV() async throws {
        let first = await model(a)
        for key in [RemoteKey.down, .down, .right, .ok] { first.press(key) }
        first.type("late")
        first.enter()
        // What the window does when the person picks another TV: the old model stops, a new one starts.
        first.stop()
        let second = await model(b)
        second.press(.home)
        // The view is gone, but an event may still be on its way to it.
        first.press(.back)
        first.type("later")
        first.enter()
        try await idle(first)
        try await idle(second)
        try await Task.sleep(for: .milliseconds(200))
        #expect(a.presses.count <= 1, "only the key already on its way may arrive: \(a.presses)")
        #expect(a.log.texts.isEmpty)
        #expect(b.presses == ["press HOME"])
        #expect(b.log.texts.isEmpty)
    }

    @Test("A key that doesn't go takes the waiting ones with it")
    func failureEndsTheQueue() async throws {
        let model = await model(a)
        keys.remove(a.host)
        for key in [RemoteKey.down, .down, .ok] { model.press(key) }
        try await idle(model)
        #expect(model.state == .unpaired)
        keys.save(RemoteCredential(driver: "a", clientKey: "K"), for: a.host)
        await model.refresh()
        try await Task.sleep(for: .milliseconds(150))
        #expect(a.presses.isEmpty)
    }

    @Test("A held arrow never waits behind another key")
    func heldKey() async throws {
        let model = await model(a)
        model.press(.down)
        for _ in 0..<5 { model.press(.down, repeated: true) }
        try await idle(model)
        #expect(a.presses == ["press DOWN"])
    }

    // MARK: - A key held down (D109)

    /// Long presses that only letting go ends in time: the key's down is followed by its up long before the minute.
    private static let minute = KeyHold.Limits(shortest: .zero, longest: .seconds(60))
    private static let quick = RemoteStripModel.Holds(begins: .milliseconds(20), longest: .seconds(60), clickFollows: .seconds(60))

    private func holder(_ holds: RemoteStripModel.Holds = quick, _ change: (inout RemoteDriver) -> Void = { _ in }) async -> RemoteStripModel {
        var driver = a.driver
        change(&driver)
        let model = RemoteStripModel(remotes: remotes, host: a.host, driver: driver, holds: holds)
        await model.refresh()
        return model
    }

    /// What reached the TV: "down OK", "up OK", "press OK".
    private var sent: [String] { a.log.calls.filter { $0.contains(" ") } }

    private func until(_ what: [String]) async throws {
        for _ in 0..<1000 where sent != what { try await Task.sleep(for: .milliseconds(10)) }
        #expect(sent == what)
    }

    @Test("Held and let go: one long press, and its click sends nothing, whichever of the two comes first", arguments: [true, false])
    func longPressSwallowsItsClick(_ clickFirst: Bool) async throws {
        try await KeyHold.$limits.withValue(Self.minute) {
            let model = await holder()
            model.keyDown(.ok)
            try await until(["down OK"])
            if clickFirst { model.click(.ok) }
            #expect(model.keyUp(.ok))
            if !clickFirst { model.click(.ok) }
            try await until(["down OK", "up OK"])
            // Idle: a short press wrongly sent would be in by now.
            try await idle(model)
            #expect(sent == ["down OK", "up OK"])
            // The memory of it is used up, or ends with the next key down: the next activation is its own.
            if clickFirst { model.click(.ok) } else {
                model.keyDown(.ok)
                #expect(!model.keyUp(.ok))
                model.click(.ok)
            }
            try await until(["down OK", "up OK", "press OK"])
            #expect(model.state == .ready)
        }
    }

    @Test("Let go before the half second: one short press and no long one, in either order", arguments: [true, false])
    func shortPressStaysShort(_ clickFirst: Bool) async throws {
        let model = await holder(.init(begins: .milliseconds(150)))
        model.keyDown(.ok)
        if clickFirst { model.click(.ok) }
        #expect(!model.keyUp(.ok))
        if !clickFirst { model.click(.ok) }
        try await idle(model)
        // Past when the long press would have begun.
        try await Task.sleep(for: .milliseconds(300))
        #expect(sent == ["press OK"])
    }

    @Test("Let go outside the button: no click comes, and a later one isn't taken for it")
    func releasedOutside() async throws {
        try await KeyHold.$limits.withValue(Self.minute) {
            var holds = Self.quick
            holds.clickFollows = .zero
            let model = await holder(holds)
            model.keyDown(.ok)
            try await until(["down OK"])
            #expect(model.keyUp(.ok))
            try await until(["down OK", "up OK"])
            model.click(.ok)
            try await until(["down OK", "up OK", "press OK"])
        }
    }

    @Test("Never let go: the longest time ends it, and the up that comes at last still says it was a long press")
    func longestTimeEndsIt() async throws {
        try await KeyHold.$limits.withValue(.init(shortest: .zero, longest: .milliseconds(50))) {
            let model = await holder()
            model.keyDown(.ok)
            try await until(["down OK", "up OK"])
            try await idle(model)
            #expect(model.keyUp(.ok))
            model.click(.ok)
            try await Task.sleep(for: .milliseconds(100))
            #expect(sent == ["down OK", "up OK"])
        }
    }

    enum End: CaseIterable { case stopped, unpaired, released, anotherKey }

    @Test("The view gone, the TV unpaired, the model released, another key down: each lets go of the key", arguments: End.allCases)
    func otherEnds(_ end: End) async throws {
        try await KeyHold.$limits.withValue(Self.minute) {
            var model: RemoteStripModel? = await holder()
            weak let released = model
            model?.keyDown(.ok)
            try await until(["down OK"])
            switch end {
            case .stopped: model?.stop()
            case .unpaired:
                keys.remove(a.host)
                await model?.refresh()
                #expect(model?.state == .unpaired)
            case .released:
                model = nil
                #expect(released == nil)
            case .anotherKey: model?.keyDown(.left)
            }
            try await until(["down OK", "up OK"])
            model?.stop()
        }
    }

    @Test("Stopped or unpaired in the half second: no long press begins")
    func neverBegins() async throws {
        let first = await holder(.init(begins: .milliseconds(100)))
        first.keyDown(.ok)
        first.stop()
        let second = await holder(.init(begins: .milliseconds(100)))
        second.keyDown(.ok)
        keys.remove(a.host)
        await second.refresh()
        try await Task.sleep(for: .milliseconds(300))
        #expect(sent.isEmpty)
    }

    @Test("Behind another key a long press waits its turn; let go meanwhile, it is a click. A key pressed during one comes after it")
    func holdsAndTheQueue() async throws {
        try await KeyHold.$limits.withValue(Self.minute) {
            a.log.update { $0.pressDelay = .milliseconds(300) }
            let model = await holder()
            model.press(.down)
            model.keyDown(.ok)
            try await Task.sleep(for: .milliseconds(100))
            #expect(!model.keyUp(.ok))
            model.click(.ok)
            try await until(["press DOWN", "press OK"])
            try await idle(model)
            model.keyDown(.ok)
            try await until(["press DOWN", "press OK", "down OK"])
            model.press(.right)
            model.keyUp(.ok)
            try await until(["press DOWN", "press OK", "down OK", "up OK", "press RIGHT"])
        }
    }

    @Test("Let go before the TV was reached: nothing is sent, and the note says so")
    func letGoTooSoon() async throws {
        a.log.update { $0.pressDelay = .seconds(60) }
        let model = await holder()
        model.keyDown(.ok)
        for _ in 0..<500 where !model.sending { try await Task.sleep(for: .milliseconds(10)) }
        #expect(model.keyUp(.ok))
        try await idle(model)
        #expect(sent.isEmpty && model.state == .ready)
        #expect(model.note?.contains("nothing was sent") == true)
    }

    /// The driver reports its cut connecting as a TV it can't reach.
    @Test("Let go while a real driver was still asking the TV: the note, not an error, whatever the driver made of it")
    func letGoOfARealTV() async throws {
        let fake = try await FakeADB.start()
        defer { fake.stop() }
        let question = "getprop ro.build.version.sdk"
        fake.reply(question, .output(Data("30\n".utf8), delay: .milliseconds(500)))
        let driver = RemoteDriver.androidTV(port: fake.port)
        let model = RemoteStripModel(remotes: TVRemotes(keys: try fake.pairedKeys(), drivers: [driver]), host: "127.0.0.1", driver: driver,
                                     holds: Self.quick)
        await model.refresh()
        model.keyDown(.ok)
        for _ in 0..<500 where !fake.commands.contains(question) { try await Task.sleep(for: .milliseconds(10)) }
        #expect(model.keyUp(.ok))
        try await idle(model)
        #expect(fake.commands == [question])
        #expect(model.state == .ready && model.note?.contains("nothing was sent") == true, "\(String(describing: model.state))")
    }

    @Test("A key the TV can't act on now is said on its own line: the remote stays, what waited behind the key goes nowhere, the next key works")
    func unsupportedKey() async throws {
        a.log.update { $0.unsupportedKey = .input }
        let model = await model(a)
        model.press(.input)
        model.press(.down)
        try await idle(model)
        #expect(a.presses.isEmpty)
        #expect(model.state == .ready && model.problem?.contains("can't do INPUT") == true, "\(String(describing: model.state))")
        model.press(.ok)
        try await idle(model)
        #expect(a.presses == ["press OK"] && model.problem == nil)
    }

    @Test("A release that didn't go out is said, and the next key works")
    func lostRelease() async throws {
        try await KeyHold.$limits.withValue(Self.minute) {
            a.log.update { $0.losesReleases = true }
            let model = await holder()
            model.keyDown(.ok)
            try await until(["down OK"])
            model.keyUp(.ok)
            try await idle(model)
            guard case .error(let text, .retry)? = model.state else { Issue.record("\(String(describing: model.state))"); return }
            #expect(text.contains("may still be down"))
            await model.refresh()
            model.keyDown(.ok)
            model.keyUp(.ok)
            model.click(.ok)
            try await until(["down OK", "press OK"])
        }
    }

    @Test("A key the remote can't hold stays a click, however long it is down; a remote that can't end one gets a short time")
    func whatCannotBeHeld() async throws {
        let model = await holder { $0.unheldKeys = [.play] }
        model.keyDown(.play)
        try await Task.sleep(for: .milliseconds(100))
        #expect(!model.keyUp(.play))
        model.click(.play)
        try await until(["press PLAY"])

        let asked = Mutex<[Duration]>([])
        try await KeyHold.$limits.withValue(.init(wait: { time in asked.withLock { $0.append(time) } })) {
            let timed = await holder { $0.endsHolds = false }
            timed.keyDown(.ok)
            try await until(["press PLAY", "down OK", "up OK"])
        }
        #expect(asked.withLock { $0 } == [.seconds(1)])
    }

    // MARK: - Return and held shortcuts (D110)

    /// Return always comes up before a long press would begin.
    private static let slow = RemoteStripModel.Holds(begins: .seconds(60))

    @Test("Return let go before the half second: one short OK, sent as it comes up")
    func returnIsAClick() async throws {
        let model = await holder(Self.slow)
        model.returnDown()
        #expect(!model.sending)
        model.returnUp()
        #expect(model.sending)
        // A second up is nobody's.
        model.returnUp()
        try await idle(model)
        #expect(sent == ["press OK"])
    }

    @Test("Return held: one long press that ends as it comes up, with no short OK, and a mouse's click right after it counts")
    func returnHeld() async throws {
        try await KeyHold.$limits.withValue(Self.minute) {
            let model = await holder()
            model.returnDown()
            try await until(["down OK"])
            model.returnUp()
            try await until(["down OK", "up OK"])
            try await idle(model)
            #expect(sent == ["down OK", "up OK"])
            // `clickFollows` is a minute here: Return's long press must not wait for a click.
            model.click(.ok)
            try await until(["down OK", "up OK", "press OK"])
        }
    }

    @Test("The keys lose the keyboard with Return down: no OK if its long press hadn't begun, else that ends", arguments: [true, false])
    func returnDropped(_ began: Bool) async throws {
        try await KeyHold.$limits.withValue(Self.minute) {
            let model = await holder(began ? Self.quick : Self.slow)
            model.returnDown()
            if began { try await until(["down OK"]) }
            model.returnUp(dropped: true)
            if began { try await until(["down OK", "up OK"]) }
            // The up arrives after all.
            model.returnUp()
            #expect(began || !model.sending)
            try await idle(model)
            #expect(sent == (began ? ["down OK", "up OK"] : []))
        }
    }

    @Test("Something else pressed or typed before Return is up: OK goes out first, once")
    func returnRollsOver() async throws {
        let model = await holder(Self.slow)
        model.returnDown()
        model.press(.down)
        model.returnUp()
        model.returnDown()
        model.click(.home)
        model.returnUp()
        try await idle(model)
        // The mouse goes down on a key: OK doesn't wait for its click.
        model.returnDown()
        model.keyDown(.right)
        model.returnUp()
        model.keyUp(.right)
        model.click(.right)
        try await idle(model)
        model.returnDown()
        model.type("a")
        model.returnUp()
        #expect(model.text == "a")
        try await idle(model)
        #expect(sent == ["press OK", "press DOWN", "press OK", "press HOME", "press OK", "press RIGHT", "press OK"])
        #expect(a.log.texts == ["+a"])
    }

    @Test("A remote that can't hold OK gets it as Return goes down, and its up sends nothing", arguments: [true, false])
    func returnWithoutHold(_ noneHeld: Bool) async throws {
        var driver = noneHeld ? FakeRemoteDriver.driver(id: "a", capabilities: [.keys, .text], log: a.log) : a.driver
        if !noneHeld { driver.unheldKeys = [.ok] }
        let model = RemoteStripModel(remotes: remotes, host: a.host, driver: driver)
        await model.refresh()
        model.returnDown()
        #expect(model.sending)
        model.returnUp()
        try await idle(model)
        #expect(sent == ["press OK"])
    }

    @Test("While a text is being typed Return is the TV keyboard's Enter as it goes down, and nothing more")
    func returnIsEnter() async throws {
        let model = await holder()
        model.type("news")
        model.returnDown()
        #expect(model.text.isEmpty)
        // Past when a long press would have begun.
        try await Task.sleep(for: .milliseconds(100))
        model.returnUp()
        try await idle(model)
        #expect(steps(a) == ["type", "enter"])
    }

    @Test("A shortcut held down: the volume goes on without piling up, any other key is pressed once")
    func heldShortcut() async throws {
        let model = await holder(Self.slow)
        model.click(.home)
        for _ in 0..<5 { model.click(.home, repeated: true) }
        try await idle(model)
        model.click(.volumeUp)
        for _ in 0..<5 { model.click(.volumeUp, repeated: true) }
        try await idle(model)
        #expect(sent == ["press HOME", "press VOLUMEUP"])
        // The pace of a held arrow.
        try await Task.sleep(for: RemoteStripModel.repeatPause)
        model.click(.home, repeated: true)
        model.click(.volumeUp, repeated: true)
        try await idle(model)
        #expect(sent == ["press HOME", "press VOLUMEUP", "press VOLUMEUP"])
    }

    // MARK: - Text

    @Test("Text goes out as typed: letters typed meanwhile go together, an erased one is erased, Enter comes last")
    func typing() async throws {
        let model = await model(a)
        for text in ["n", "ne", "new", "news"] { model.type(text) }
        try await idle(model)
        #expect(a.log.texts == ["+n", "+ews"])
        model.type("new")
        model.type("newt")
        model.enter()
        try await idle(model)
        #expect(a.log.field == "newt")
        #expect(a.log.calls.last == "enter")
        #expect(model.text.isEmpty)
    }

    @Test("A key after the text comes after it on the TV too, and the next letters start afresh")
    func keyEndsTheText() async throws {
        let model = await model(a)
        model.type("ab")
        model.press(.down)
        #expect(model.text.isEmpty)
        model.type("c")
        try await idle(model)
        #expect(a.log.calls.filter { $0 != "hold" && $0 != "make" } == ["type", "press DOWN", "type"])
        #expect(a.log.texts == ["+ab", "+c"])
    }

    /// What reached the TV after it was reached: texts, keys and Enter in order.
    private func steps(_ tv: TV) -> [String] { tv.log.calls.filter { !["hold", "make"].contains($0) } }

    @Test("Return ends the text before the TV answers: a second one is OK, and the next letters are only themselves")
    func returnEndsTheText() async throws {
        let model = await model(a)
        model.type("user")
        model.enter()
        #expect(model.text.isEmpty)
        #expect(!model.typing, "Return is OK now")
        model.press(.ok)
        model.type("pw")
        try await idle(model)
        #expect(a.log.texts == ["+user", "+pw"])
        #expect(steps(a) == ["type", "enter", "press OK", "type"])

        let other = await self.model(noEnter)
        other.type("abc")
        other.enter()
        other.type("d")
        try await idle(other)
        #expect(noEnter.log.texts == ["+abc", "+d"])
        #expect(other.text == "d")
    }

    @Test("A text refused after Return comes back to the Mac's field, and Return never goes alone")
    func refusedAfterReturn() async throws {
        a.log.update { $0.refusesText = true }
        let model = await model(a)
        model.type("ne")
        model.enter()
        try await idle(model)
        #expect(model.text == "ne")
        #expect(model.problem != nil)
        #expect(steps(a).isEmpty)
        a.log.update { $0.refusesText = false }
        model.enter()
        try await idle(model)
        #expect(a.log.texts == ["+ne"])
        #expect(steps(a) == ["type", "enter"])
        #expect(model.problem == nil)
    }

    @Test("Erasing the character the TV refused ends the refusal: Return is Enter again, a key starts another text")
    func refusedCharacter() async throws {
        a.log.update { $0.refusedCharacter = "é" }
        let model = await model(a)
        for text in ["caf", "café"] { model.type(text); try await idle(model) }
        #expect(model.problem != nil)
        model.type("caf")
        #expect(model.problem == nil)
        #expect(model.typing)
        model.press(.right)
        model.type("e")
        try await idle(model)
        #expect(a.log.texts == ["+caf", "+e"])
    }

    @Test("A step the TV never confirmed is said until the text ends, not until the next letter")
    func unconfirmedStaysSaid() async throws {
        a.log.update { $0.lostText = "b" }
        let model = await model(a)
        for text in ["a", "ab", "abc"] { model.type(text); try await idle(model) }
        #expect(a.log.texts == ["+a", "+c"], "never sent twice")
        #expect(model.problem != nil)
        model.press(.down)
        try await idle(model)
        #expect(model.problem == nil)
    }

    @Test("A text the TV says its field didn't take is said until the TV confirms one or the text ends; a TV that never says shows nothing")
    func notConfirmedIsSaid() async throws {
        let model = await model(a)
        model.type("a")
        try await idle(model)
        #expect(model.problem == nil, "a TV that never says")

        a.log.update { $0.typeSays = false }
        for text in ["ab", "abc", "ab"] {
            model.type(text)
            try await idle(model)
            #expect(model.problem == RemoteStrip.textNotConfirmed, "after \(text)")
        }
        a.log.update { $0.typeSays = true }
        model.type("abc")
        try await idle(model)
        #expect(model.problem == nil, "the TV confirmed a text")

        a.log.update { $0.typeSays = false }
        model.type("abcd")
        try await idle(model)
        #expect(model.problem == RemoteStrip.textNotConfirmed)
        model.press(.down)
        try await idle(model)
        #expect(model.problem == nil, "the text ended")
        #expect(a.log.texts == ["+a", "+b", "+c", "-1", "+c", "+d"], "\(a.log.texts)")

        // Cleared while its letter is on its way: the answer comes to an empty field.
        model.type("x")
        model.type("")
        try await idle(model)
        #expect(model.problem == nil && a.log.texts.suffix(2) == ["+x", "-1"], "\(model.problem ?? "") \(a.log.texts)")
    }

    @Test("The volume doesn't end the text")
    func volumeKeepsTheText() async throws {
        a.log.update { $0.wholeTextOnly = true }
        let model = await model(a)
        model.type("abc")
        model.press(.volumeUp)
        model.type(model.text + "d")  // as the window's keyboard does
        try await idle(model)
        #expect(model.text == "abcd")
        #expect(a.log.texts == ["=abc", "=abcd"])
        #expect(a.presses == ["press VOLUMEUP"])
    }

    @Test("Letters typed after a key that didn't go are never taken for an edit of the text before it")
    func failureBetweenTexts() async throws {
        let model = await model(a)
        model.type("ab")
        try await idle(model)
        model.type("abc")
        model.press(.down)
        model.type("x")
        // The TV forgets Beaver while "c" waits its turn.
        keys.remove(a.host)
        try await idle(model)
        keys.save(RemoteCredential(driver: "a", clientKey: "K"), for: a.host)
        await model.refresh()
        model.type("xy")
        try await idle(model)
        #expect(!a.log.texts.contains { $0.hasPrefix("-") }, "\(a.log.texts)")
        #expect(a.log.texts.last == "+xy")
    }

    @Test("A refused text stays, the keys go on working, and once the TV takes text it goes whole")
    func refusedText() async throws {
        a.log.update { $0.refusesText = true }
        let model = await model(a)
        model.type("ne")
        try await idle(model)
        #expect(model.state == .ready)
        #expect(model.problem?.contains("no keyboard is open") == true)
        #expect(!model.typing)
        model.press(.ok)
        try await idle(model)
        #expect(a.presses == ["press OK"])
        #expect(model.problem == nil)
        #expect(model.text == "ne")
        a.log.update { $0.refusesText = false }
        model.type("new")
        try await idle(model)
        #expect(a.log.field == "new")
        #expect(model.typing)
    }

    @Test("A mistyped code is typed again: the code field stays, a line says why without the code, and the right one pairs")
    func mistypedCode() async throws {
        let log = FakeRemoteDriver.Log(), host = "192.0.2.4"
        log.update { $0.code = "04A1F3"; $0.mistyped = "04A1FE" }
        let driver = FakeRemoteDriver.driver(id: "strip-coded", pairing: .code, log: log)
        let model = RemoteStripModel(remotes: TVRemotes(keys: keys, drivers: [driver]), host: host, driver: driver)
        await model.refresh()
        func mistype() async throws {
            model.pair()
            try await idle(model)
            #expect(model.state == .codeEntry && model.problem == nil)
            model.pair(code: "04A1FE")
            try await idle(model)
            #expect(model.state == .codeEntry)
            #expect(model.problem == TVRemoteError.codeMistyped(host: host).localizedDescription)
            #expect(model.problem?.contains("04A1FE") == false)
        }
        // Given up: the line goes with the pairing.
        try await mistype()
        model.cancelPairing()
        try await idle(model)
        #expect(model.state == .unpaired && model.problem == nil)

        try await mistype()
        model.pair(code: "04A1F3")
        #expect(model.problem == nil)
        try await idle(model)
        #expect(model.state == .ready)
        #expect(log.calls.filter { $0 == "pair" }.count == 2, "only Pair… starts a pairing")
    }

    // MARK: - Power off (D108)

    @Test("Power off goes after the key on its way, what waited behind it is dropped, and the TV is let go")
    func powerOff() async throws {
        let model = await model(a)
        for key in [RemoteKey.down, .down, .ok] { model.press(key) }
        model.type("late")
        model.powerOff()
        #expect(model.text.isEmpty)
        try await idle(model)
        #expect(steps(a) == ["press DOWN", "power off", "disconnect"])
        #expect(model.state == .ready)
        #expect(model.note == "Told the TV to turn off")

        model.powerOff()
        try await idle(model)
        #expect(steps(a) == ["press DOWN", "power off", "disconnect"])
        #expect(model.state == .ready && model.note?.contains("a moment ago") == true, "\(model.note ?? "")")

        b.log.update { $0.isOff = true }
        let off = await self.model(b)
        off.powerOff()
        try await idle(off)
        #expect(steps(b) == ["disconnect"])
        #expect(off.note == "The TV is off already")
    }

    @Test("A text the TV refuses meanwhile doesn't take the confirmed power off with it")
    func powerOffAfterARefusal() async throws {
        a.log.update { $0.refusesText = true }
        let model = await model(a)
        model.type("n")
        model.powerOff()
        try await idle(model)
        #expect(steps(a) == ["power off", "disconnect"])
    }

    @Test("Power off waits for an agent's sequence, and says so when the TV stays busy; in no other state than ready does it send")
    func powerOffWhenNotReady() async throws {
        let slow = TVRemotes(keys: keys, drivers: [a.driver], busyWait: .milliseconds(50))
        let model = RemoteStripModel(remotes: slow, host: a.host, driver: a.driver)
        model.powerOff()   // the key store hasn't been read yet
        #expect(!model.sending)
        await model.refresh()
        let (held, isHeld) = AsyncStream.makeStream(of: Void.self), (end, ends) = AsyncStream.makeStream(of: Void.self)
        let agent = Task { [host = a.host] in
            try await slow.withRemote(host) { _ in
                isHeld.yield()
                try await next(of: end, "the agent's sequence wasn't ended")
            }
        }
        try await next(of: held, "the agent's sequence didn't start")
        model.powerOff()
        try await idle(model)
        #expect(model.problem?.contains("busy") == true)
        ends.yield()
        try await agent.value

        keys.remove(a.host)
        model.powerOff()   // the TV's key is gone: this one fails, and nothing waits for later
        try await idle(model)
        #expect(model.state == .unpaired)
        model.powerOff()
        #expect(!model.sending)
        model.stop()
        model.powerOff()
        #expect(!model.sending)
        #expect(!a.log.calls.contains("power off"))
    }

    @Test("A TV that takes only a whole text gets the whole text at every step")
    func wholeText() async throws {
        a.log.update { $0.wholeTextOnly = true }
        let model = await model(a)
        model.type("ab")
        try await idle(model)
        model.type("a")
        try await idle(model)
        #expect(a.log.texts == ["=ab", "=a"])
        #expect(model.problem == nil)
    }
}
