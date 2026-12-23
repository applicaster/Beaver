import Foundation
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

        a.log.update { $0.isOff = true }
        model.powerOff()
        try await idle(model)
        #expect(steps(a) == ["press DOWN", "power off", "disconnect", "disconnect"])
        #expect(model.note == "The TV is off already")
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
