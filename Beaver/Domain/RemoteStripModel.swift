//
//  RemoteStripModel.swift
//  Beaver
//
//  D101: what the TV remote does in the Log feed's strip and in its own
//  window (D105). Its first state comes from the key store, which touches no
//  network. The TV is reached when the person clicks something, and by the
//  window's quiet question whether it is on (`followPower`, D111);
//  one thing at a time; keys clicked meanwhile wait their turn (D105), and
//  a click while an agent's sequence holds the TV is dropped. Text goes to the
//  TV as it is typed (D105). Nothing here is journaled or logged: the journal is agents' calls, and typed text is often a password
//  (and a pairing code is a one-time secret). D104: the TV's kind of remote
//  (`RemoteDriver`) decides how it pairs and what the strip offers.
//

import AppKit
import Observation

@MainActor @Observable
final class RemoteStripModel {
    /// An error's line offers Retry, or Pair… when only pairing again gets past it (`RemoteStrip.errorAction`).
    /// `codeEntry`: the TV shows a code for the person to type (a `.code` driver).
    /// `turningOn`: waiting for the TV to come on (D111).
    enum State: Equatable { case unpaired, pairing, codeEntry, ready, turningOn, error(String, RemoteStrip.ErrorAction) }

    /// Nil until the key store has been read.
    private(set) var state: State?
    /// "Screenshot copied" and the like, for 2 s.
    private(set) var note: String?
    /// What the person types on the TV; its field follows (`type`).
    private(set) var text = ""
    /// Why the TV didn't take the text (no keyboard open on it). The keys still work: they are how to open one.
    /// In `codeEntry`: why the code typed last can't be the TV's, which still waits for it.
    private(set) var problem: String?
    /// `.pairing` is checking a code the person typed, not waiting on the TV.
    private(set) var checkingCode = false
    /// Whether the TV is on, as `followPower` last heard; nil: not known, and nothing is shown.
    private(set) var power: RemoteStrip.Power?
    /// `followPower` had its first answer, also one that tells nothing: before it a nil `power` is a question still open.
    /// A model drives one TV, so another TV starts anew.
    private(set) var powerAsked = false
    /// Whether Beaver could turn the TV on, as of the last answer.
    private(set) var canTurnOn = false
    /// The kind the TV is paired as, which pairing it as this one would end: the view asks first.
    var replacing: RemoteDriver?
    /// Goes up when the TV should be asked again now: the window starts `followPower` anew.
    private(set) var powerAsks = 0
    /// Not asked before this: it was just told to turn off, and still says it is on. Nil again once that time is over.
    private var powerSettles: ContinuousClock.Instant?
    /// Power On was clicked while something was on its way: it goes next.
    @ObservationIgnored private var turnsOn = false
    let host: String
    let driver: RemoteDriver

    @ObservationIgnored private let remotes: TVRemotes
    /// The click or pairing on its way; nil when idle.
    private var work: Task<Void, Never>?
    @ObservationIgnored private var noteClear: Task<Void, Never>?
    private enum Step {
        case key(RemoteKey), hold(RemoteKey), text(String), enter, power
        /// What is typed after it is another text, for wherever it leads.
        var endsText: Bool {
            switch self { case .key(let key), .hold(let key): RemoteStrip.endsText(key); case .text: false; case .enter, .power: true }
        }
    }
    /// What waits while something is on its way, in order (D105). Newer text replaces text that still waits.
    @ObservationIgnored private var queue: [Step] = []
    /// What the TV's field took of `text`.
    @ObservationIgnored private var onTV = ""
    /// The TV refused `text`: it stays for another try, whatever keys are pressed meanwhile.
    private var kept = false
    /// A part of `text` went out and the TV never confirmed it. Said until the text ends: in a password field nobody can
    /// see what is missing.
    @ObservationIgnored private var unsure: String?
    @ObservationIgnored private var lastKey: ContinuousClock.Instant?
    /// The key a finger is on (D109): `wait` ends in its long press, `began` once that is on its way, `clicked` if
    /// its click came before its up. `byReturn`: the finger is on the Mac's Return (D110).
    @ObservationIgnored private var down: (key: RemoteKey, wait: Task<Void, Never>, began: Bool, clicked: Bool, byReturn: Bool)?
    /// The long press on its way: cancelling it lets go of the key on the TV.
    @ObservationIgnored private var holding: Task<LongPress, any Error>?
    /// The long press that just ended: the click its finger makes may still come.
    @ObservationIgnored private var ended: (key: RemoteKey, until: ContinuousClock.Instant)?
    @ObservationIgnored private let holds: Holds

    /// D109's times; tests shorten them.
    struct Holds {
        /// How long a key is down before it is a long press.
        var begins = Duration.milliseconds(500)
        var longest = Duration.seconds(5)
        /// For a remote that can't end a long press early (`RemoteDriver.endsHolds`): long enough to be one, and no longer
        /// than a finger that just wanted one.
        var fixed = Duration.seconds(1)
        /// How long after a long press its own click still counts as part of it. Both come with one mouse-up.
        var clickFollows = Duration.milliseconds(250)
    }

    /// Like `remote_pair`'s longest wait: the person walks to the TV.
    static let pairTimeout: Duration = .seconds(50)
    static let mostQueued = 5
    // ponytail: one pace for every TV; older LGs lose keys sent faster than they redraw, so raise it if a held arrow skips.
    static let repeatPause: Duration = .milliseconds(200)

    init(remotes: TVRemotes, host: String, driver: RemoteDriver, holds: Holds = Holds()) {
        self.remotes = remotes
        self.host = host
        self.driver = driver
        self.holds = holds
    }

    deinit {
        down?.wait.cancel()
        holding?.cancel()
    }

    var sending: Bool { work != nil }
    /// The TV is taking `text`: ⌫ and Return belong to it. Not while the TV refuses it: then Return is OK, which opens
    /// the TV's keyboard.
    var typing: Bool { !text.isEmpty && !kept }

    /// From the key store alone; also the error line's Retry.
    func refresh() async {
        state = await remotes.isPaired(host, driver: driver.id) ? .ready : .unpaired
        if state != .ready { letGo() }
    }

    /// Follows pairings made or dropped elsewhere: the other view of this TV, an agent. Runs until cancelled.
    func watch() async {
        for await _ in remotes.changes() where work == nil && (state == .ready || state == .unpaired) { await refresh() }
    }

    /// `repeated`: the Mac's key is held down. It never queues, so the TV stops when the finger does.
    func press(_ key: RemoteKey, repeated: Bool = false) {
        returnUp()
        guard state == .ready, queue.count < Self.mostQueued else { return }
        if repeated, work != nil || lastKey.map({ $0.duration(to: .now) < Self.repeatPause }) == true { return }
        queue.append(.key(key))
        // What the TV took stays in its field; the next letters are for wherever the key leads.
        if !kept, RemoteStrip.endsText(key) { text = "" }
        next()
    }

    // MARK: - A key held down (D109)

    /// A finger went down on `key` (a mouse button on it): held long enough, it is a long press. Its up is `keyUp`; a
    /// short press stays the caller's to send, with `click`.
    func keyDown(_ key: RemoteKey) {
        returnUp()
        letGo()
        ended = nil
        guard state == .ready, driver.canHold(key) else { return }
        let wait = Task { [weak self, begins = holds.begins] in
            try? await Task.sleep(for: begins)
            if !Task.isCancelled { self?.hold(key) }
        }
        down = (key, wait, false, false, false)
    }

    /// The finger is off `key`, wherever it was let go. True when its long press had begun, which ends now.
    @discardableResult
    func keyUp(_ key: RemoteKey) -> Bool {
        guard let was = down, was.key == key else { return false }
        letGo()
        if was.began, !was.clicked { ended = (key, .now.advanced(by: holds.clickFollows)) }
        return was.began
    }

    /// A key's button was activated: one short press, unless this is the click that ends a long press. It comes before
    /// or after `keyUp`, as SwiftUI likes. `repeated`: its Mac shortcut is held down (D110), which only the volume
    /// follows, as the focus follows a held arrow: nobody holds Home for ten of them.
    func click(_ key: RemoteKey, repeated: Bool = false) {
        if repeated {
            if [.volumeUp, .volumeDown].contains(key) { press(key, repeated: true) }
            return
        }
        returnUp()
        if let was = down, was.key == key {
            letGo()
            if was.began {
                // Its `keyUp` is still to come, and says that there was a long press.
                down = (key, was.wait, true, true, false)
                return
            }
        } else if let was = ended, was.key == key {
            ended = nil
            if .now < was.until { return }
        }
        press(key)
    }

    // MARK: - Return (D110)

    /// Return went down on the remote's keys. It is the TV keyboard's Enter while a text is being typed, else OK. Where the
    /// remote can hold OK nothing goes out yet: this may be a long press.
    func returnDown() {
        if typing { return enter() }
        guard driver.canHold(.ok) else { return press(.ok) }
        keyDown(.ok)
        down?.byReturn = true
    }

    /// Return came up: one short OK, unless its long press had begun, which ends. Whatever else is pressed or typed while
    /// Return is down ends it too, so that OK goes out before what came after it. `dropped`: the keys lost the keyboard
    /// with Return down, so nobody will hear it come up, and no OK is sent. Does nothing when Return isn't waited for.
    func returnUp(dropped: Bool = false) {
        guard down?.byReturn == true else { return }
        // No click follows Return, so a mouse's click right after it is its own.
        if keyUp(.ok) { ended = nil } else if !dropped { press(.ok) }
    }

    private func hold(_ key: RemoteKey) {
        guard state == .ready, down?.key == key, queue.count < Self.mostQueued else { return }
        queue.append(.hold(key))
        if !kept, RemoteStrip.endsText(key) { text = "" }
        next()
    }

    /// Ends the long press on its way, or the wait for one.
    private func letGo() {
        down?.wait.cancel()
        down = nil
        queue.removeAll { if case .hold = $0 { true } else { false } }
        holding?.cancel()
        holding = nil
    }

    /// The text field changed: the TV's field follows, a step at a time, always towards the newest text.
    func type(_ new: String) {
        guard new != text else { return }
        returnUp()
        text = new
        if new.isEmpty { (kept, unsure, problem) = (false, nil, nil) }
        sync()
        next()
    }

    /// The TV keyboard's Enter, after whatever of the text the TV hasn't taken yet.
    func enter() {
        guard state == .ready, !text.isEmpty || queue.count < Self.mostQueued else { return }
        if !text.isEmpty { sync() }
        queue.append(.enter)
        // At once, as with a key: a second Return and the next letters are for wherever Enter leads, not this text again.
        text = ""
        next()
    }

    /// The person confirmed it (D108). What still waits is dropped: it was for a TV that is on.
    func powerOff() {
        guard state == .ready else { return }
        queue = [.power]
        (text, kept) = ("", false)
        next()
    }

    // MARK: - Turning it on (D111)

    /// The window's power button; `tv`: what the window calls it.
    func powerButton(_ tv: String) -> RemoteStrip.PowerButton {
        RemoteStrip.powerButton(power: power, asked: powerAsked, turningOn: state == .turningOn, settling: powerSettles != nil,
                                canTurnOn: canTurnOn, tv: tv, keysWork: state == .ready)
    }

    /// Also without a pairing, or when the TV can't be reached: that is what a TV that is off looks like. What waits is
    /// dropped: it was for a TV that is on.
    func powerOn() {
        switch state {
        case .ready, .unpaired, .error: break
        case nil, .pairing, .codeEntry, .turningOn: return
        }
        letGo()
        queue = []
        (text, kept) = ("", false)
        if work == nil { turnOn() } else { turnsOn = true }
    }

    /// Stops waiting for the TV. What went out went out.
    func cancelPowerOn() {
        if state == .turningOn { work?.cancel() }
    }

    private func turnOn() {
        turnsOn = false
        (onTV, unsure, problem) = ("", nil, nil)
        state = .turningOn
        work = Task {
            defer { work = nil }
            let result: Result<TVRemotes.PowerOn, any Error>
            do { result = .success(try await remotes.powerOn(host, driver: driver.id)) } catch { result = .failure(error) }
            guard state == .turningOn else { return }   // stopped meanwhile
            await refresh()
            powerSettles = nil
            askPower()
            guard !Task.isCancelled else { return }
            switch result {
            case .success(let on):
                switch on.outcome { case .on, .alreadyOn: power = .on; case .sent, .noAnswerYet: break }
                let note = RemoteStrip.powerOnNote(on, for: driver)
                if note.lasts { problem = note.text } else { say(note.text) }
            case .failure(let error): problem = error.localizedDescription
            }
        }
    }

    /// Asks the TV whether it is on, now and then, until cancelled: the window runs it while it shows. Quiet on the TV
    /// (`TVRemotes.power`).
    func followPower() async {
        let settles = powerSettles
        var wait = settles.map { ContinuousClock.now.duration(to: $0) } ?? .zero
        while true {
            if wait > .zero { try? await Task.sleep(for: wait) }
            guard !Task.isCancelled else { return }
            // Unless it was told again meanwhile.
            if powerSettles == settles { powerSettles = nil }
            let answer = await remotes.power(of: host, driver: driver.id)
            // From memory: asks no TV. A busy TV (nil) told nothing new, so what is shown still holds.
            let answering = RemoteStrip.power(power, after: answer) != .noAnswer
            let canTurnOn = await remotes.canTurnOn(host, driver: driver.id, answering: answering)
            // Another TV was chosen, or something happened that this answer is older than.
            guard !Task.isCancelled else { return }
            power = RemoteStrip.power(power, after: answer)
            self.canTurnOn = canTurnOn
            powerAsked = true
            wait = RemoteStrip.nextPowerCheck(driver, after: answer)
        }
    }

    private func askPower() { powerAsks += 1 }

    private func sync() {
        guard state == .ready else { return }
        if case .text? = queue.last { queue.removeLast() }
        queue.append(.text(text))
    }

    /// Sends what waits, one thing at a time; `perform` comes back here after each.
    private func next() {
        guard work == nil, state == .ready, let step = queue.first else { return }
        switch step {
        case .key(let key):
            queue.removeFirst()
            if RemoteStrip.endsText(key) { (onTV, unsure, problem) = ("", nil, nil) }
            lastKey = .now
            perform { try await $0.press(key) }
        case .hold(let key):
            queue.removeFirst()
            if RemoteStrip.endsText(key) { (onTV, unsure, problem) = ("", nil, nil) }
            lastKey = .now
            down?.began = true
            // A task of its own, so that letting go ends the key and not what comes after it.
            let press = Task { [remotes, host, id = driver.id, time = driver.endsHolds ? holds.longest : holds.fixed] in
                try await remotes.longPress(key, on: host, driver: id, for: time, wait: false)
            }
            holding = press
            run({
                do {
                    return try await withTaskCancellationHandler { try await press.value } onCancel: { press.cancel() }
                } catch where press.isCancelled && Self.neverReached(error) {
                    // Its connecting was cut short: no trouble with the TV.
                    throw CancellationError()
                }
            })
        case .text(let wanted):
            guard let edit = RemoteStrip.typing(from: onTV, to: wanted) else {
                queue.removeFirst()
                // The field is empty again: a letter that was on its way when it was cleared has nothing left to doubt.
                if wanted.isEmpty, unsure == RemoteStrip.textNotConfirmed { unsure = nil; problem = nil }
                // What the TV refused was erased again.
                if kept { (kept, problem) = (false, unsure) }
                return next()
            }
            perform(typing: (wanted, onTV), { tv -> (doubt: String?, held: Bool?) in
                do {
                    var held: Bool?
                    do {
                        switch edit {
                        case .erase(let count, _): try await tv.erase(count)
                        case .add(let added, _): held = try await tv.type(added, replace: false)
                        }
                    } catch TVRemoteError.unsupported {
                        // A TV that takes only a field's whole text, and Beaver can't see what this one holds.
                        held = try await tv.type(edit.result, replace: true)
                    }
                    return (nil, held)
                } catch let error as TVRemoteError {
                    // It went out and may be in the field: sending it again could type it twice.
                    guard case .unconfirmed = error else { throw error }
                    return (error.localizedDescription, nil)
                }
            }) { [self] sent in
                onTV = edit.result
                kept = false
                // A TV that says whether its field took a text, and said it didn't (D107): said until it confirms one.
                if sent.held == false { unsure = unsure ?? RemoteStrip.textNotConfirmed }
                if sent.held == true, unsure == RemoteStrip.textNotConfirmed { unsure = nil }
                unsure = sent.doubt ?? unsure
                problem = unsure
            }
        case .enter:
            queue.removeFirst()
            let entered = onTV
            onTV = ""
            // Without one, Return only ends the text; the TV's own Done key is a few arrows away.
            guard driver.hasEnter else {
                unsure = nil
                return next()
            }
            perform(typing: (entered, entered), { try await $0.enter() }) { [self] in (unsure, problem) = (nil, nil) }
        case .power:
            queue.removeFirst()
            (onTV, unsure, problem) = ("", nil, nil)
            // Unlike a key, it waits for an agent's sequence, and says so when the TV stays busy: the person said yes to it.
            run({ [remotes, host, id = driver.id] () -> TVRemotes.PowerOff? in
                do { return try await remotes.powerOff(host, driver: id) } catch TVRemoteError.busy { return nil }
            }) { [self] outcome in
                switch outcome {
                case nil: problem = TVRemoteError.busy(host: host).localizedDescription
                case .sent?:
                    power = .off
                    powerSettles = .now.advanced(by: RemoteStrip.powerOffSettles)
                    askPower()
                    say("Told the TV to turn off")
                case .alreadyOff?:
                    power = .off
                    say("The TV is off already")
                case .toldJustNow?: say("Told the TV to turn off a moment ago: a second command could turn it back on")
                }
            }
        }
    }

    func screenshot() {
        perform({ try await $0.screenshot() }) { [self] image in
            guard let picture = NSImage(data: image.data) else {
                state = .error("The TV sent a screenshot Beaver can't read. Try again.", .retry)
                return
            }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.writeObjects([picture])
            say("Screenshot copied")
        }
    }

    private func say(_ text: String) {
        note = text
        noteClear?.cancel()
        noteClear = Task {
            try? await Task.sleep(for: .seconds(2))
            if !Task.isCancelled { note = nil }
        }
    }

    /// The person clicked Pair…: it pairs, unless that would end the TV's pairing as another kind (`replacing`).
    func askToPair() async {
        let old = await remotes.credentialDriver(host)
        guard state != nil else { return }   // stopped meanwhile
        if let old, old.id != driver.id { replacing = old } else { pair() }
    }

    /// The only path that lets the TV prompt or show a code; the person clicked Pair…, and said yes if it was asked.
    func pair() {
        guard work == nil else { return }
        pairing(code: nil)
    }

    /// The code the TV shows, typed by the person: it finishes the pairing `pair()` started.
    func pair(code: String) {
        guard work == nil, state == .codeEntry, !code.isEmpty else { return }
        pairing(code: code)
    }

    /// Cancelling the pairing's task takes the TV's call back; a code on the TV is taken off it.
    func cancelPairing() {
        if state == .pairing {
            work?.cancel()
        } else if state == .codeEntry, work == nil {
            problem = nil
            work = Task {
                defer { work = nil }
                await remotes.cancelPairing(host)
                await refresh()
            }
        }
    }

    private func pairing(code: String?) {
        state = .pairing
        problem = nil
        checkingCode = code != nil
        work = Task {
            defer { work = nil }
            do {
                let outcome = try await remotes.pair(host, driver: driver.id, code: code, timeout: Self.pairTimeout)
                if Task.isCancelled {
                    // Cancelled as the TV answered: a code it shows now finishes nothing.
                    if case .codeNeeded = outcome { await remotes.cancelPairing(host) }
                    await refresh()
                } else if case .codeNeeded = outcome { state = .codeEntry } else { state = .ready }
            } catch {
                if Task.isCancelled {
                    await refresh()
                } else if case .codeMistyped? = error as? TVRemoteError {
                    // Nothing was sent, so the TV goes on showing its code: only the typing is done again.
                    (state, problem) = (.codeEntry, error.localizedDescription)
                } else {
                    state = Self.failed(error)
                }
            }
        }
    }

    /// The view went away or shows another TV: nothing it started keeps running, what waits is never sent, and this
    /// model takes nothing more. A model drives one TV for its whole life, so its keys can't reach another.
    func stop() {
        queue = []
        turnsOn = false
        replacing = nil
        letGo()
        work?.cancel()
        noteClear?.cancel()
        if state == .codeEntry { Task { [remotes, host] in await remotes.cancelPairing(host) } }
        state = nil
    }

    /// `typing`: the text a refusal gives back to the Mac's field, and what the TV's holds of it then.
    private func perform<T: Sendable>(typing: (text: String, onTV: String)? = nil, _ body: @escaping @Sendable (any TVRemote) async throws -> T,
                                      then done: @escaping @MainActor (T) -> Void = { _ in }) {
        run(typing: typing, { [remotes, host, id = driver.id] in
            try await remotes.withRemote(host, driver: id, wait: false, body)
        }, then: done)
    }

    private func run<T: Sendable>(typing: (text: String, onTV: String)? = nil, _ call: @escaping @Sendable () async throws -> T,
                                  then done: @escaping @MainActor (T) -> Void = { _ in }) {
        guard work == nil, state == .ready else { return }
        // Not kept alive by a call on its way: a model let go ends its long press (`deinit`).
        work = Task { [weak self] in
            let result: Result<T, any Error>
            do { result = .success(try await call()) } catch { result = .failure(error) }
            self?.finish(result, typing: typing, then: done)
        }
    }

    /// Still inside `work`: cancelled means stopped meanwhile (the strip is gone or shows another TV).
    private func finish<T: Sendable>(_ result: Result<T, any Error>, typing: (text: String, onTV: String)?, then done: @MainActor (T) -> Void) {
        var sent = false, given = false
        do {
            let value = try result.get()
            if !Task.isCancelled {
                done(value)
                sent = true
            }
        } catch let error as TVRemoteError where typing != nil && Self.isAboutText(error) {
            if let typing, text.isEmpty { (text, onTV, given) = (typing.text, typing.onTV, true) }
            kept = !text.isEmpty && onTV != text
            problem = error.localizedDescription
        } catch TVRemoteError.busy {
            // An agent's sequence holds the TV: the click is dropped.
        } catch TVRemoteError.notPaired {
            // The TV no longer knows the key: pairing again gets past it.
            state = .unpaired
        } catch TVRemoteError.unsupported(let what, let instead) {
            // Not this key, or not now (an LG with no other input): the other keys still work.
            if !Task.isCancelled { problem = TVRemoteError.unsupported(what: what, instead: instead).localizedDescription }
        } catch is CancellationError {
            // A long press let go of before the TV was reached.
            if !Task.isCancelled { say("Let go before Beaver reached the TV: nothing was sent") }
        } catch {
            if !Task.isCancelled {
                state = Self.failed(error)
                askPower()   // Off, or away: the window says which it looks like.
            }
        }
        work = nil
        holding = nil
        if turnsOn { return turnOn() }
        // Keys that waited for one that didn't go would move the focus somewhere nobody expects.
        if sent, state == .ready { return next() }
        // Text typed after a key or Enter that now won't go is no edit of the text before it: nothing to erase.
        if !given, queue.contains(where: \.endsText) { onTV = "" }
        if text.isEmpty { kept = false }
        // A power off the person confirmed meanwhile still goes, but only now: never later, behind another click.
        queue = state == .ready ? queue.filter { if case .power = $0 { true } else { false } } : []
        next()
    }

    /// What is left of a call cancelled before the TV took anything. Any other error is news of the TV itself, or says that
    /// something did go out.
    private nonisolated static func neverReached(_ error: any Error) -> Bool {
        switch error as? TVRemoteError { case .unreachable, .noAnswer, .noRemote: true; default: false }
    }

    private static func isAboutText(_ error: TVRemoteError) -> Bool {
        switch error { case .refused, .unsupported, .busy: true; default: false }
    }

    private static func failed(_ error: any Error) -> State {
        .error(error.localizedDescription, RemoteStrip.errorAction(for: error))
    }
}
