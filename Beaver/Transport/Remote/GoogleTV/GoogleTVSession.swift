//
//  GoogleTVSession.swift
//  Beaver
//
//  D107: a command connection the TV took Beaver on: the TV's half of the
//  conversation. It answers what the TV asks (the features, its pings) for
//  as long as the connection is open, also between calls, and keeps what the
//  TV says unasked: the app in front and the text field that has focus.
//  Ported from tronikos/androidtvremote2 0.3.3 (Apache-2.0), `remote.py`.
//

import Foundation

actor GoogleTVSession {
    /// A TV pings every 5 s or so when nothing else goes on; one silent this long lost power or the network. The
    /// reference's figure.
    static let silence = Duration.seconds(16)

    private let link: GoogleTVLink
    private let silence: Duration
    private let requestTimeout: Duration
    private let keyTime: Duration
    /// When the TV is through the keys sent so far (`keyTime` each): text sent sooner overtakes them (`insert`).
    private var keysDone = ContinuousClock.now

    /// Something came from the TV: it knows Beaver's certificate.
    private(set) var heard = false
    private var started = false
    /// Whether the TV is on, as it last said.
    private(set) var isOn = false
    /// When the TV said it takes commands.
    private(set) var ready = ContinuousClock.now
    /// The last word either way.
    private var active = ContinuousClock.now
    /// Beaver's own until the TV says what it supports, then what both do.
    private(set) var features = GoogleTVWire.Features.asked
    private(set) var model: String?
    /// The app in front, as the TV last named it.
    private(set) var app: String?

    private var counter = 0, fieldCounter = 0
    private var hasCounter = false, hasFieldCounter = false
    /// What the focused field holds. Nil once it may hold something else: Beaver changed it, or the TV says it changed.
    private var fieldText: String?
    /// The text the TV last told of since Beaver sent something, and what the field held before the last `insert`.
    private var said: String?, before: String?

    init(_ link: GoogleTVLink, silence: Duration, requestTimeout: Duration, keyTime: Duration) {
        self.keyTime = keyTime
        self.link = link
        self.silence = silence
        self.requestTimeout = requestTimeout
    }

    var isOpen: Bool { get async { await link.isOpen } }
    func close() async { await link.close() }

    /// Returns once the TV takes commands (`remote_start`); from then on it is listened to until the connection ends.
    func start(by deadline: ContinuousClock.Instant) async throws {
        while !started { try await hear(by: deadline) }
        ready = .now
        Task { await self.listen() }
    }

    private func listen() async {
        while true {
            do {
                try await hear(by: active.advanced(by: silence))
            } catch GoogleTVLink.Failure.timedOut where active.advanced(by: silence) > .now {
                // The TV doesn't ping while keys keep coming.
            } catch {
                return await link.close()
            }
        }
    }

    private func hear(by deadline: ContinuousClock.Instant) async throws {
        let data = try await link.next(by: deadline)
        heard = true
        active = .now
        // One that can't be read costs only itself: the frame's end is known.
        guard let message = try? GoogleTVWire.message(data), let answer = answer(to: message) else { return }
        try await link.send([answer], by: .now.advanced(by: requestTimeout))
    }

    private func answer(to message: GoogleTVWire.Message) -> Data? {
        switch message {
        case .configure(let offered, let model):
            features.formIntersection(offered)
            self.model = model.isEmpty ? nil : TVText.clean(model)
            return GoogleTVWire.configure(features)
        case .setActive: return GoogleTVWire.setActive(features)
        case .ping(let value): return GoogleTVWire.pong(value)
        case .start(let on): (started, isOn) = (true, on)
        case .app(let package, let counter, let field):
            // Only what can be a package: the TV's words could be anything, typed text too.
            if AndroidRemote.isAppId(package) { app = package }
            // It replaces all that was known: with no counter in it, `edit` may fill it in.
            (self.counter, hasCounter) = (counter, counter != 0)
            fieldCounter = field?.counter ?? 0
            hasFieldCounter = fieldCounter != 0
            fieldText = hasFieldCounter ? field?.text : nil
            hear(field?.text)
        case .keyboard(let field):
            guard let field else { break }
            (fieldCounter, hasFieldCounter, fieldText) = (field.counter, true, field.text)
            hear(field.text)
        case .edit(let counter, let fieldCounter, let text):
            if !hasCounter { self.counter = counter }
            if !hasFieldCounter { self.fieldCounter = fieldCounter }
            fieldText = nil
            hear(text)
        case .other: break
        }
        return nil
    }

    /// An empty text counts as not said, as for `backspaces`.
    private func hear(_ text: String?) { if let text, !text.isEmpty { said = text } }

    // MARK: - Sent, never acknowledged

    /// Backspaces that empty the field; nil when the TV described no field, or it may have changed since. One a Unicode
    /// scalar: never too few, and one too many finds the field empty.
    // ponytail: a field described with no text is taken to be empty (none to send), since a SHIELD tells the text of one
    // that holds any (D107). A TV that never tells a field's text would keep what was there on `replace`.
    var backspaces: Int? { fieldText?.unicodeScalars.count }

    func press(_ codes: [Int], _ direction: GoogleTVWire.Direction = .short) async throws {
        try await send(codes.map { GoogleTVWire.key($0, direction) })
        keysDone = max(keysDone, .now).advanced(by: keyTime * codes.count)
    }

    /// Returns once the TV has had time for the keys sent so far. A call cancelled meanwhile only waits less.
    func keysSettle() async { try? await Task.sleep(until: keysDone) }

    func launch(_ link: String) async throws { try await send([GoogleTVWire.launch(link)]) }

    /// The TV named the field text goes into.
    var namesField: Bool { hasFieldCounter || fieldCounter != 0 }

    /// Into the field the TV last named; false when it named none.
    func insert(_ text: String) async throws -> Bool {
        // A TV takes text at once and keys one by one: 200 backspaces sent just before would delete it (seen on a SHIELD).
        // So does a text sent early because its call was cancelled: that one isn't sent.
        await keysSettle()
        guard ContinuousClock.now >= keysDone else { throw CancellationError() }
        let named = namesField
        before = fieldText
        try await send([GoogleTVWire.insert(text, counter: counter, fieldCounter: fieldCounter)])
        return named
    }

    // ponytail: a field that shows its text as dots, cuts it or changes it reads as one that doesn't hold it. Whether a TV
    // tells of its field after an insert at all is not known (D107).
    /// Whether the text of the last `insert` is in the field, as the TV told since; nil when it told nothing. `alone`: it
    /// replaced what was there, so the field holds nothing else (a field taken to be empty that wasn't shows here).
    func holds(_ text: String, alone: Bool = false) -> Bool? { said.map { alone ? $0 == text : $0 != before && $0.contains(text) } }

    private func send(_ messages: [Data]) async throws {
        // Any key can type (a digit, OK on the on-screen keyboard).
        (fieldText, said) = (nil, nil)
        active = .now
        try await link.send(messages, by: .now.advanced(by: requestTimeout))
    }
}
