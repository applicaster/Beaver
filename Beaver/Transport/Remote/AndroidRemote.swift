//
//  AndroidRemote.swift
//  Beaver
//
//  D104: an Android TV or Fire TV driven over ADB on TCP 5555 (`ADB.swift`),
//  with the commands design §5.4 lists. This is a shell on someone's TV, so
//  only those commands go in, and only two things a caller supplies: an app
//  id that passed `isAppId`, and text inside single quotes. Nothing the TV
//  says is ever put into a command.
//

import Foundation
import ImageIO
import SystemConfiguration

actor AndroidRemote: RemoteConnection {
    nonisolated let capabilities: Set<RemoteCapability> = Set(RemoteCapability.allCases)
    /// Android has no EXIT key (BACK or HOME instead).
    nonisolated let keys: [RemoteKey] = RemoteKey.allCases.filter { $0 != .exit }

    static let id = "androidtv"
    // ponytail: 10 s. On a TV whose adbd stops serving after a dropped connection, a status call no pairing follows by then
    // still drops one; raising it holds an unauthenticated connection open longer.
    /// How long a connection a probe opened waits for the sign-in that follows, before it is closed.
    static let waitsForSignIn = Duration.seconds(10)
    static let textLimit = 1 << 20, screenshotLimit = 32 << 20, clearCount = 200

    /// The label the TV lists the key under: `beaver@<this Mac's local host name>`. The local host name is already
    /// `[A-Za-z0-9-]`; the filter keeps it so whatever the system returns.
    static let keyLabel: String = {
        let name = (SCDynamicStoreCopyLocalHostName(nil) as String?) ?? ""
        let kept = String(name.unicodeScalars.filter { $0.isASCII && (CharacterSet.alphanumerics.contains($0) || $0 == "-") }
            .prefix(63).map(Character.init))
        return "beaver@" + (kept.isEmpty ? "mac" : kept)
    }()

    private let host: String
    private let credentials: any RemoteKeyStore
    private let port: UInt16
    private let timing: RemoteDriver.Timing
    private let requestTimeout: Duration
    private let label: String
    private let textLimit: Int
    private let screenshotLimit: Int
    private let idleLimit: Duration
    private let waitsForSignIn: Duration
    private let room: ADBWaitingRoom

    private var link: ADBConnection?
    /// When `link` last answered: past `idleLimit` it is checked before a command goes out on it.
    private var lastUsed = ContinuousClock.now
    /// When getting ready must be done in the current hold (as `LGRemote`'s).
    private var holdReady: ContinuousClock.Instant?

    /// `textLimit`, `screenshotLimit`, `idleLimit` (how long a kept connection may be idle before a command checks it) and
    /// `waitsForSignIn` are tests' seams. `room`: the driver's, shared by the remotes it makes; a remote made alone has its own.
    init(host: String, keys: any RemoteKeyStore, port: UInt16 = 5555, timing: RemoteDriver.Timing,
         requestTimeout: Duration = .seconds(10), label: String = AndroidRemote.keyLabel,
         textLimit: Int = AndroidRemote.textLimit, screenshotLimit: Int = AndroidRemote.screenshotLimit,
         idleLimit: Duration = .seconds(1), waitsForSignIn: Duration = AndroidRemote.waitsForSignIn,
         room: ADBWaitingRoom = ADBWaitingRoom()) {
        self.host = host
        credentials = keys
        self.port = port
        self.timing = timing
        self.requestTimeout = requestTimeout
        self.label = label
        self.textLimit = textLimit
        self.screenshotLimit = screenshotLimit
        self.idleLimit = idleLimit
        self.waitsForSignIn = waitsForSignIn
        self.room = room
    }

    // MARK: - The pure parts

    /// `KEYCODE_SLEEP` does nothing to a TV that is asleep; `KEYCODE_POWER` (26) would wake it (D108).
    static let sleepKey = 223
    /// `KEYCODE_WAKEUP` does nothing to a TV that is awake (D111).
    static let wakeKey = 224
    /// Android 15: `input keyevent` takes how long a key is down.
    static let timedKeysSDK = 35

    /// Android's keycodes (KeyEvent.java). MUTE is the speaker's (164): 91 is the microphone's.
    static func keyCode(_ key: RemoteKey) -> Int? {
        switch key {
        case .up: 19
        case .down: 20
        case .left: 21
        case .right: 22
        case .ok: 23
        case .back: 4
        case .home: 3
        case .menu: 82
        case .info: 165
        case .exit: nil
        case .play: 126
        case .pause: 127
        case .stop: 86
        case .rewind: 89
        case .fastForward: 90
        case .red: 183
        case .green: 184
        case .yellow: 185
        case .blue: 186
        case .digit0: 7
        case .digit1: 8
        case .digit2: 9
        case .digit3: 10
        case .digit4: 11
        case .digit5: 12
        case .digit6: 13
        case .digit7: 14
        case .digit8: 15
        case .digit9: 16
        case .volumeUp: 24
        case .volumeDown: 25
        case .mute: 164
        case .channelUp: 166
        case .channelDown: 167
        case .input: 178
        }
    }

    /// `^[A-Za-z][A-Za-z0-9_]*(\.[A-Za-z][A-Za-z0-9_]*)+$`, at most 223 bytes: a subset of Android's own rule in
    /// which no character means anything to a shell, so an id that passes goes into a command as it is.
    static func isAppId(_ id: String) -> Bool {
        func letter(_ b: UInt8) -> Bool { (65...90).contains(b) || (97...122).contains(b) }
        let parts = id.utf8.split(separator: UInt8(ascii: "."), omittingEmptySubsequences: false)
        return id.utf8.count <= 223 && parts.count >= 2 && parts.allSatisfy { part in
            guard let first = part.first, letter(first) else { return false }
            return part.allSatisfy { letter($0) || (48...57).contains($0) || $0 == UInt8(ascii: "_") }
        }
    }

    // ponytail: design §8 item 6 — that `input text` types nothing for a character without a key is AOSP's source.
    /// `input text` for `text`, single-quoted (each `'` written `'\''`; nothing else is special inside the quotes).
    /// `input` reads `%s` as a space and has no escape for it, so a literal `%s` is split across two commands. Every
    /// space goes as `%s` (after a `%` too: `input` reads `%%s` as "% "): Android 5–6's `input` script splits its
    /// arguments again, and would type only what comes before a space.
    /// Nil for "". Text with a character outside printable ASCII throws: `input` would type none of it.
    static func textCommand(_ text: String) throws -> String? {
        guard !text.isEmpty else { return nil }
        let other = text.filter { !$0.unicodeScalars.allSatisfy { (0x20...0x7E).contains($0.value) } }.count
        guard other == 0 else {
            // The count only: what was typed is in no error.
            throw TVRemoteError.unsupported(what: "ADB types ASCII only; this text has \(other) other character(s)",
                                            instead: "Type it with the TV's on-screen keyboard through remote_press")
        }
        // NUL can't be in the text (checked above), so it marks where to split.
        return text.replacingOccurrences(of: "%s", with: "%\u{0}s").split(separator: "\u{0}")
            .map { "input text '" + $0.replacingOccurrences(of: "'", with: "'\\''").replacingOccurrences(of: " ", with: "%s") + "'" }
            .joined(separator: "; ")
    }

    // ponytail: design §8 item 3 — `topResumedActivity` on Android 12+ is from memory; seen: `mResumedActivity` on 11.
    /// The package of the first `ActivityRecord{<hash> u<user> <package>/…` in `dumpsys activity activities`.
    static func foreground(in output: String) -> String? {
        for record in output.components(separatedBy: "ActivityRecord{").dropFirst() {
            let fields = record.split(separator: " ", maxSplits: 3)
            guard fields.count >= 3, fields[1].hasPrefix("u"), let slash = fields[2].firstIndex(of: "/") else { continue }
            if isAppId(String(fields[2][..<slash])) { return String(fields[2][..<slash]) }
        }
        return nil
    }

    /// `mWakefulness=` in `dumpsys power`; nil for a state this doesn't know.
    static func isAwake(in output: String) -> Bool? {
        switch output.firstMatch(of: /mWakefulness=(\w+)/)?.1 {
        case "Awake", "Dreaming": true
        case "Asleep", "Dozing": false
        default: nil
        }
    }

    /// The packages in `cmd package query-activities --brief` (`  <package>/<activity>` lines) or in
    /// `pm list packages` (`package:<package>`), in order, once each. Android prints no labels cheaply: the title
    /// is the id.
    static func launchable(in output: String) -> [RemoteApp] {
        var seen: Set<String> = []
        var apps: [RemoteApp] = []
        for line in output.split(whereSeparator: \.isNewline) {
            let line = line.trimmingCharacters(in: .whitespaces)
            let id = line.hasPrefix("package:") ? String(line.dropFirst(8))
                : line.firstIndex(of: "/").map { String(line[..<$0]) } ?? ""
            guard isAppId(id), seen.insert(id).inserted else { continue }
            apps.append(RemoteApp(id: id, title: id))
            if apps.count == 500 { break }
        }
        return apps
    }

    /// `ro.product.model` from the CNXN banner (`device::ro.product.name=…;ro.product.model=…;…`).
    static func model(inBanner banner: String) -> String? {
        let properties = banner.range(of: "::").map { banner[$0.upperBound...] } ?? banner[...]
        let model = properties.split(separator: ";").first { $0.hasPrefix("ro.product.model=") }?.dropFirst(17)
        return model.map { TVText.clean(String($0)) }.flatMap { $0.isEmpty ? nil : $0 }
    }

    /// A `screencap -p` PNG. Its pixel size comes from the PNG's own header, before anything decodes it: a side over
    /// 8192 px is refused. Up to 1920 px wide and 2 MB it is returned as it is; bigger, it is scaled to 1920 px wide
    /// and sent as JPEG, so a result never carries tens of megabytes.
    static func image(png: Data) throws -> RemoteImage {
        func refused(_ why: String) -> TVRemoteError { .refused(what: "the screenshot", text: why) }
        let head = [UInt8](png.prefix(24))
        guard head.count == 24, head[0..<8] == [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A],
              head[12..<16] == Array("IHDR".utf8)[...] else { throw refused("the TV sent something that isn't a PNG") }
        let width = head[16..<20].reduce(0) { $0 << 8 | Int($1) }, height = head[20..<24].reduce(0) { $0 << 8 | Int($1) }
        guard (1...8192).contains(width), (1...8192).contains(height) else {
            throw refused("the picture claims \(width)×\(height) px; Beaver takes at most 8192 on a side")
        }
        // A `screencap` killed mid-write leaves a good header: a whole PNG ends in an empty IEND chunk.
        guard png.suffix(12).elementsEqual([0, 0, 0, 0, 0x49, 0x45, 0x4E, 0x44, 0xAE, 0x42, 0x60, 0x82]) else {
            throw refused("the picture is cut short")
        }
        if width <= 1920, png.count <= 2 << 20 {
            return RemoteImage(data: png, mimeType: "image/png", width: width, height: height)
        }
        // ponytail: design §8 item 5 — a 4K UI's screenshot (its size, its time) not yet seen on a TV.
        let longest = width > 1920 ? (max(width, height) * 1920 + width / 2) / width : max(width, height)
        let jpeg = NSMutableData()
        guard let source = CGImageSourceCreateWithData(png as CFData, nil),
              let scaled = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                  kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: longest,
                  kCGImageSourceCreateThumbnailWithTransform: true] as CFDictionary),
              let destination = CGImageDestinationCreateWithData(jpeg, "public.jpeg" as CFString, 1, nil)
        else { throw refused("the picture can't be read") }
        CGImageDestinationAddImage(destination, scaled, [kCGImageDestinationLossyCompressionQuality: 0.8] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { throw refused("the picture can't be read") }
        return RemoteImage(data: jpeg as Data, mimeType: "image/jpeg", width: scaled.width, height: scaled.height)
    }

    /// Port 5555 answered `STLS`.
    static func wirelessDebugging(_ host: String) -> TVRemoteError {
        .unsupported(what: "The TV at \(host) answers port 5555 with Android 11's Wireless debugging (TLS and a pairing code), "
                         + "which Beaver doesn't speak",
                     instead: "On the TV turn on Developer options → Network debugging (Fire TV: ADB debugging), "
                         + "or run `adb tcpip 5555` once from a computer that is already paired")
    }

    // MARK: - TVRemote

    func press(_ key: RemoteKey) async throws {
        guard let code = Self.keyCode(key) else { throw Self.noKey(key) }
        // Finished at the stream's CLSE: here a key is confirmed sent. Up to Android 11 each `input` starts a JVM
        // (0.74 s on a SHIELD); the tools stop a sequence at 45 s.
        let what = "the \(key.rawValue) key"
        try check(try await run("input keyevent \(code)", what: what, acts: true), what: what)
    }

    /// One command, and Android sends the up itself, so there is nothing to cut short: a cancelled call still waits for it.
    /// Before Android 15 the length is the TV's (D109): its long-press time, or on 12 and older none, only the mark of one.
    func longPress(_ key: RemoteKey, for time: Duration) async throws -> LongPress {
        guard let code = Self.keyCode(key) else { throw Self.noKey(key) }
        let what = "the \(key.rawValue) key", time = KeyHold.clamped(time)
        let sdk = Int(try await text("getprop ro.build.version.sdk", what: "the Android version").trimmingCharacters(in: .whitespacesAndNewlines))
        guard let sdk, sdk >= Self.timedKeysSDK else {
            let release = try await text("getprop ro.build.version.release", what: "the Android version")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            try await hold("input keyevent --longpress \(code)", what: what, for: .seconds(1))
            return .timedByTV(system: release.isEmpty ? "an Android that doesn't say its version" : TVText.clean("Android " + release))
        }
        try await hold("input keyevent --duration \(Int(time / .milliseconds(1))) \(code)", what: what, for: time)
        return .held(time)
    }

    /// In a task of its own: cancelling a command closes the connection, and says nothing to the key.
    private func hold(_ command: String, what: String, for time: Duration) async throws {
        try Task.checkCancellation()
        let output = try await Task { try await self.run(command, what: what, acts: true, timeout: self.requestTimeout + time) }.value
        try check(output, what: what)
    }

    private static func noKey(_ key: RemoteKey) -> TVRemoteError {
        .unsupported(what: "Android has no \(key.rawValue) key", instead: "Press BACK, or HOME to leave the app")
    }

    /// The text is in no error: not the command, not what `input` printed (an exception may quote it).
    @discardableResult
    func type(_ text: String, replace: Bool) async throws -> Bool? {
        let typing = try Self.textCommand(text)
        let command: String? = replace ? ([Self.clearCommand] + [typing].compactMap { $0 }).joined(separator: "; ") : typing
        guard let command else { return nil }
        let output = try await run(command, what: "the text", acts: true,
                                   timeout: Self.typingTimeout(requestTimeout, characters: text.count, clearing: replace))
        do {
            try check(output, what: "the text", echo: false)
        } catch where command.contains("; input text ") {
            // One part failing doesn't undo the others.
            throw TVRemoteError.unconfirmed(what: "the text")
        }
        return nil
    }

    func erase(_ count: Int) async throws {
        guard count > 0 else { return }
        let output = try await run("input keyevent" + String(repeating: " 67", count: count), what: "Backspace", acts: true,
                                   timeout: Self.typingTimeout(requestTimeout, characters: count, clearing: false))
        try check(output, what: "Backspace", echo: false)
    }

    /// Like `type`'s, its error never quotes the TV: it follows a `type`, and a confused `input` may still echo the text.
    func enter() async throws {
        try check(try await run(Self.enterCommand, what: "Enter", acts: true), what: "Enter", echo: false)
    }

    func foregroundApp() async throws -> String? {
        Self.foreground(in: try await text(Self.foregroundCommand, what: "the foreground app"))
    }

    func apps() async throws -> [RemoteApp] {
        let launchable = Self.launchable(in: try await text(Self.appsCommand, what: "the app list"))
        guard launchable.isEmpty else { return launchable }
        // ponytail: design §8 item 4 — Fire OS 6 may lack `query-activities --brief`: every third-party package then.
        return Self.launchable(in: try await text("pm list packages -3", what: "the app list"))
    }

    @discardableResult
    func launch(_ appId: String) async throws -> LaunchSeen? {
        try checkId(appId)
        let what = TVRemoteError.launch(of: appId)
        for category in ["LEANBACK_LAUNCHER", "LAUNCHER"] {
            // ponytail: `--pct-syskeys 0` keeps monkey from aborting on a TV without physical system keys ("SYS_KEYS has
            // no physical keys"); AOSP's source, not yet seen on a device.
            let output = try await text("monkey -p \(appId) -c android.intent.category.\(category) --pct-syskeys 0 1", what: what, acts: true)
            if output.contains("Events injected: 1") { return nil }
            // A phone-style app has no TV launcher activity: try the ordinary one.
            guard output.contains("No activities found") else {
                // Newer Androids print monkey's arguments first ("  bash arg: -p"): not the reason.
                let said = output.split(whereSeparator: \.isNewline).filter { !$0.contains("arg: ") && !$0.contains("args: ") }.joined(separator: "\n")
                throw TVRemoteError.refused(what: what, text: said.isEmpty ? "Android didn't say why" : TVText.clean(said))
            }
        }
        throw TVRemoteError.refused(what: what, text: "Android found nothing to start in it; is it installed?")
    }

    func close(_ appId: String) async throws {
        try checkId(appId)
        let what = "the close of \(appId)"
        try check(try await run("am force-stop \(appId)", what: what, acts: true), what: what)
    }

    func screenshot() async throws -> RemoteImage {
        // Protected video comes out black (design §5.4 ⚠, with the 4K note in `image`).
        // `exec:` puts stderr into the same stream: one warning in it would break the PNG.
        try Self.image(png: try await run("screencap -p 2>/dev/null", what: "the screenshot", limit: screenshotLimit))
    }

    func powerOff() async throws -> Bool {
        let what = "power off"
        try check(try await run("input keyevent \(Self.sleepKey)", what: what, acts: true), what: what)
        return true
    }

    func wake() async throws -> Bool {
        let what = "power on"
        try check(try await run("input keyevent \(Self.wakeKey)", what: what, acts: true), what: what)
        return true
    }

    func isOn(by deadline: ContinuousClock.Instant) async throws -> Bool? { try await isOn(by: deadline, connecting: true) }

    private func isOn(by deadline: ContinuousClock.Instant, connecting: Bool) async throws -> Bool? {
        Self.isAwake(in: try await text("dumpsys power", what: "whether it is on", by: deadline, connecting: connecting))
    }

    /// Only over a connection that is signed in already: a TV's adbd may stop serving after a dropped one, and signing in
    /// may bring up its dialog.
    func quietPower(by deadline: ContinuousClock.Instant) async -> TVPower {
        guard link != nil else { return .unknown }
        do {
            return try await isOn(by: deadline, connecting: false).map { $0 ? .on : .off } ?? .unknown
        } catch {
            switch error as? TVRemoteError { case .unreachable, .noAnswer: return .noAnswer; default: return .unknown }
        }
    }

    /// Best-effort, as `LGRemote.info`: connecting (if it must) and the read together get `timing.info`.
    func info() async throws -> RemoteInfo {
        let by = ContinuousClock.now.advanced(by: timing.info)
        try await ensureConnected(by: min(readyDeadline(), by))
        let banner = await link?.banner
        let model = banner.flatMap(Self.model(inBanner:))
        let release = (try? await text("getprop ro.build.version.release", what: "the Android version", by: by))?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let version = release.flatMap { $0.isEmpty ? nil : TVText.clean("Android " + $0) }
        return RemoteInfo(driver: Self.id, host: host, model: model, osVersion: version)
    }

    func disconnect() async { await closeLink() }

    // MARK: - Pairing and probing

    func beginHold() { holdReady = ContinuousClock.now.advanced(by: timing.ready) }

    /// Signs in with the stored key, or a new one, on the connection a probe left waiting or a new one (`open`). A TV that
    /// doesn't know the key shows "Allow USB debugging?" and is waited for until `deadline`. ADB pairs with a prompt:
    /// `code` never gets here.
    func pair(code: String?, until deadline: ContinuousClock.Instant) async throws -> PairStep {
        await closeLink()
        guard ContinuousClock.now < deadline else { throw TVRemoteError.pairingTimedOut(host: host, driver: Self.id) }
        let stored = credentials.load(host)
        let key = try stored.flatMap(Self.key) ?? ADBKey.generate()
        // Making a key can take a second of a busy Mac.
        guard ContinuousClock.now < deadline else { throw TVRemoteError.pairingTimedOut(host: host, driver: Self.id) }
        let shown = try await open(key, by: min(readyDeadline(), deadline), pairUntil: deadline)
        let credential = RemoteCredential(driver: Self.id, clientKey: key.der.base64EncodedString())
        if credential != stored { credentials.save(credential, for: host) }
        return .paired(already: credential == stored && !shown)
    }

    /// Nil when adbd answers Beaver's CNXN (AUTH, or CNXN with no auth): the first exchange only, so nothing shows on the TV.
    /// The connection then waits `waitsForSignIn` for the sign-in; while it does, another probe opens none.
    func probe() async -> TVRemoteError? {
        guard await !room.has(address) else { return nil }
        let probe = ADBConnection(host: host, port: port)
        let deadline = readyDeadline()
        do {
            try await probe.connect(by: deadline)
            let greeting = try await probe.hello(by: deadline)
            if greeting.command == ADBPacket.auth {
                await room.keep(probe, greeting, at: address, for: waitsForSignIn)
            } else {
                // Signed in already: no sign-in to wait for, nor one that would notice the TV closed it meanwhile.
                await probe.close()
            }
            return nil
        } catch ADBConnection.Failure.tls {
            return Self.wirelessDebugging(host)
        } catch ADBConnection.Failure.unreachable(let why) {
            return .unreachable(host: host, reason: why)
        } catch ADBConnection.Failure.hungUp {
            return hungUpError
        } catch {
            // Refused, silent or not ADB: nothing there speaks it.
            return .noRemote(host: host, driver: Self.id)
        }
    }

    // MARK: - Commands

    /// End of the field, then 200 backspaces: Android 11 has no select-all key combination to clear with.
    // ponytail: design §8 item 2 — that this empties a Leanback search field, and that Enter (66) submits it, is unverified.
    static let clearCommand = "input keyevent 123" + String(repeating: " 67", count: clearCount)
    static let enterCommand = "input keyevent 66"
    static let foregroundCommand = "dumpsys activity activities | grep -E 'mResumedActivity|topResumedActivity|ResumedActivity'"
    static let appsCommand = "cmd package query-activities --brief -c android.intent.category.LEANBACK_LAUNCHER -a android.intent.action.MAIN"

    // ponytail: guessed costs; a long text on a slow stick will show the real ones.
    /// How long typing may take: `base`, 20 ms a character and 5 ms a clear key more, 30 s at most (D53's 60 s a call).
    static func typingTimeout(_ base: Duration, characters: Int, clearing: Bool) -> Duration {
        min(.seconds(30), base + .milliseconds(20 * characters + (clearing ? 5 * (clearCount + 1) : 0)))
    }

    private var closedError: TVRemoteError { .unreachable(host: host, reason: "the TV closed the connection") }

    private var hungUpError: TVRemoteError {
        .refused(what: "the connection", text: "it accepts a connection on port \(port) and closes it at once. On the TV turn Network "
            + "debugging (Fire TV: ADB debugging) off and on, and check that no other computer's adb is connected to it")
    }

    /// The TV's key in `room`.
    private var address: String { "\(host):\(port)" }

    /// An app id that would go into a command passes `isAppId`, or nothing is sent.
    private func checkId(_ appId: String) throws {
        guard Self.isAppId(appId) else {
            throw TVRemoteError.refused(what: "\"\(TVText.clean(appId))\"",
                                        text: "that isn't an Android package name (letters, digits and _ in dot-separated parts, "
                                            + "e.g. com.example.app), so Beaver sent nothing")
        }
    }

    // ponytail: AOSP's words for a failure; a build that fails in others reads as success.
    /// `input` and `am force-stop` print nothing when they work, or a harmless warning (the linker's, a JVM's): only
    /// output that names a failure is one, or a key that went would be pressed again.
    /// `echo: false` keeps it out of the error (an exception from `input text` may quote the text): the error says
    /// what failed in Beaver's words, since the tools no longer scrub typed text from a driver's errors.
    private func check(_ output: Data, what: String, echo: Bool = true) throws {
        let said = String(decoding: output, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        guard ["Error", "Exception", "sage:", "not found", "denied", "Killed"].contains(where: said.contains) else { return }
        throw TVRemoteError.refused(what: what, text: echo ? said : "Android's input command failed")
    }

    private func text(_ command: String, what: String, acts: Bool = false, by: ContinuousClock.Instant? = nil,
                      connecting: Bool = true) async throws -> String {
        String(decoding: try await run(command, what: what, acts: acts, by: by, connecting: connecting), as: UTF8.self)
    }

    /// `command`'s output. Getting ready fits the hold's budget, the command `timeout` (`requestTimeout` by default);
    /// both end at `by` if that is sooner. The command is sent once, whatever happens: `acts` marks one that does
    /// something on the TV, whose failure after that is `.unconfirmed`. `connecting` false: only on the connection there is.
    private func run(_ command: String, what: String, acts: Bool = false, limit: Int? = nil, timeout: Duration? = nil,
                     by: ContinuousClock.Instant? = nil, connecting: Bool = true) async throws -> Data {
        let ready = min(readyDeadline(), by ?? readyDeadline())
        await checkIdleLink(ready: ready, by: by)
        if connecting { try await ensureConnected(by: ready) }
        guard let link else { throw closedError }
        let size = "exec:".utf8.count + command.utf8.count + 1
        let most = await link.maxData
        guard size <= most else {
            throw TVRemoteError.unsupported(what: "This TV's ADB takes commands of at most \(most) bytes, and this one has \(size)",
                                            instead: "Send it in shorter parts")
        }
        let full = ContinuousClock.now.advanced(by: timeout ?? requestTimeout)
        do {
            let output = try await link.run(command, limit: limit ?? textLimit, by: min(by ?? full, full))
            lastUsed = .now
            return output
        } catch {
            self.link = nil
            guard acts, let failure = error as? ADBConnection.Failure else { throw self.failure(error, what: what) }
            switch failure {
            // The TV never got it, or said it wouldn't run it.
            case .closed(sent: false), .notRun: throw self.failure(failure, what: what)
            // A CLSE doesn't stop what `exec:` started: it may have run, or still be running.
            default: throw TVRemoteError.unconfirmed(what: what)
            }
        }
    }

    /// A kept connection may have died while idle, and the TV could still act on a command sent into it whose answer
    /// never comes: past `idleLimit` a command that does nothing goes first, and if it fails the connection is dropped
    /// for `ensureConnected` to open again. It gets half of what is left until `ready`, so the reconnect has the rest;
    /// 2 s at least, or a connection that is fine would be dropped late in a long sequence, whose budget is spent.
    private func checkIdleLink(ready: ContinuousClock.Instant, by: ContinuousClock.Instant?) async {
        let now = ContinuousClock.now
        guard let link, lastUsed.duration(to: now) > idleLimit else { return }
        let deadline = now.advanced(by: max(.seconds(2), now.duration(to: ready) / 2))
        do { _ = try await link.run("true", limit: textLimit, by: min(deadline, by ?? deadline)) } catch { self.link = nil }
    }

    /// When getting ready must be done by: the hold's budget, or (outside a hold) one from now.
    private func readyDeadline() -> ContinuousClock.Instant { holdReady ?? ContinuousClock.now.advanced(by: timing.ready) }

    /// Signs in with the stored key by `deadline`. Without one nothing is sent; a TV that no longer knows it is sent
    /// nothing more (no public key, so no dialog), and the key is dropped: `.notPaired`.
    private func ensureConnected(by deadline: ContinuousClock.Instant) async throws {
        guard link == nil else { return }
        guard let credential = credentials.load(host) else { throw TVRemoteError.notPaired(host: host, driver: Self.id) }
        guard let key = Self.key(credential) else {
            credentials.remove(host)
            throw TVRemoteError.notPaired(host: host, driver: Self.id)
        }
        // The hold's budget is spent: a connection that dropped stays closed until the next call.
        guard ContinuousClock.now < deadline else { throw closedError }
        do {
            _ = try await open(key, by: deadline, pairUntil: nil)
        } catch let error as TVRemoteError {
            if case .notPaired = error { credentials.remove(host) }
            throw error
        }
    }

    /// A signed-in connection, kept in `link`: the one a probe left waiting, else a new one. True when the TV showed its
    /// dialog.
    private func open(_ key: ADBKey, by ready: ContinuousClock.Instant, pairUntil: ContinuousClock.Instant?) async throws -> Bool {
        let waiting = await room.take(address)
        let link = waiting?.link ?? ADBConnection(host: host, port: port)
        do {
            if waiting == nil { try await link.connect(by: ready) }
            let shown = try await link.signIn(key, label: label, greeting: waiting?.greeting, by: ready, pairUntil: pairUntil)
            self.link = link
            lastUsed = .now
            return shown
        } catch ADBConnection.Failure.closed(sent: false) where waiting != nil && !Task.isCancelled {
            // The TV closed it while it waited, and never saw the public key: a new connection may still work.
            await link.close()
            return try await open(key, by: ready, pairUntil: pairUntil)
        } catch {
            await link.close()
            throw failure(error, what: "Beaver's sign-in")
        }
    }

    private func closeLink() async {
        let link = link
        self.link = nil
        await link?.close()
    }

    private static func key(_ credential: RemoteCredential) -> ADBKey? {
        Data(base64Encoded: credential.clientKey).flatMap { try? ADBKey(der: $0) }
    }

    /// What a failure of the link means to the call doing `what`.
    private func failure(_ error: any Error, what: String) -> any Error {
        guard let failure = error as? ADBConnection.Failure else { return error }
        switch failure {
        case .refused: return TVRemoteError.noRemote(host: host, driver: Self.id)
        case .unreachable(let why): return TVRemoteError.unreachable(host: host, reason: why)
        case .expired: return TVRemoteError.noAnswer(what: what)
        case .hungUp: return hungUpError
        case .closed: return closedError
        case .malformed(let why): return TVRemoteError.refused(what: what, text: "the TV sent \(why), so Beaver closed the connection")
        case .tls: return Self.wirelessDebugging(host)
        case .unknownKey: return TVRemoteError.notPaired(host: host, driver: Self.id)
        case .unanswered: return TVRemoteError.pairingTimedOut(host: host, driver: Self.id)
        case .tooBig(let limit):
            return TVRemoteError.refused(what: what, text: "it passed \(ByteCountFormatter.string(fromByteCount: Int64(limit), countStyle: .binary)), so Beaver stopped it")
        case .notRun: return TVRemoteError.refused(what: what, text: "the TV wouldn't run it")
        }
    }
}

extension RemoteDriver {
    /// Android TV and Fire TV over ADB (design §5). `port` (a fake adbd's) and `waitsForSignIn` are tests' seams.
    static func androidTV(port: UInt16 = 5555, requestTimeout: Duration = .seconds(10),
                          waitsForSignIn: Duration = AndroidRemote.waitsForSignIn) -> RemoteDriver {
        let room = ADBWaitingRoom()
        return RemoteDriver(
            id: AndroidRemote.id, name: "Android TV", platforms: ["android_tv", "amazon_fire_tv"], pairing: .prompt,
            capabilities: Set(RemoteCapability.allCases), keys: RemoteKey.allCases.filter { $0 != .exit },
            endsHolds: false, hasOwnWake: true,
            extras: ["launching any app by its package id", "the list of apps", "closing an app"],
            texts: Texts(noRemote: "nothing answers like Android's debug bridge on port 5555",
                         check: "on the TV turn on Developer options → Network debugging "
                             + "(Fire TV: Settings → My Fire TV → Developer options → ADB debugging)",
                         pairHow: "a person accepts “Allow USB debugging?” on the TV and ticks “Always allow from this computer”",
                         accept: "choose Allow on the TV, with “Always allow from this computer” ticked "
                             + "(choosing Deny looks the same as not answering)",
                         pairingLine: "Accept “Allow USB debugging?” on the TV, with “Always allow” ticked…",
                         wakeSetting: "“Remote start” or a network standby"),
            make: { host, keys, timing in
                AndroidRemote(host: host, keys: keys, port: port, timing: timing, requestTimeout: requestTimeout,
                              waitsForSignIn: waitsForSignIn, room: room)
            })
    }
}
