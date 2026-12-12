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

    private var link: ADBConnection?
    /// When getting ready must be done in the current hold (as `LGRemote`'s).
    private var holdReady: ContinuousClock.Instant?

    /// `textLimit` and `screenshotLimit` are tests' seams.
    init(host: String, keys: any RemoteKeyStore, port: UInt16 = 5555, timing: RemoteDriver.Timing,
         requestTimeout: Duration = .seconds(10), label: String = AndroidRemote.keyLabel,
         textLimit: Int = AndroidRemote.textLimit, screenshotLimit: Int = AndroidRemote.screenshotLimit) {
        self.host = host
        credentials = keys
        self.port = port
        self.timing = timing
        self.requestTimeout = requestTimeout
        self.label = label
        self.textLimit = textLimit
        self.screenshotLimit = screenshotLimit
    }

    // MARK: - The pure parts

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
    /// `input` reads `%s` as a space and has no escape for it, so a literal `%s` is split across two commands.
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
            .map { "input text '" + $0.replacingOccurrences(of: "'", with: "'\\''") + "'" }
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
        guard let code = Self.keyCode(key) else {
            throw TVRemoteError.unsupported(what: "Android has no \(key.rawValue) key", instead: "Press BACK, or HOME to leave the app")
        }
        // Finished at the stream's CLSE: here a key is confirmed sent. Up to Android 11 each `input` starts a JVM
        // (0.74 s on a SHIELD); the tools stop a sequence at 45 s.
        try quiet(try await run("input keyevent \(code)", what: "the \(key.rawValue) key"), what: "the \(key.rawValue) key")
    }

    /// The text is in no error: not the command, not what `input` printed (an exception may quote it).
    func type(_ text: String, replace: Bool) async throws {
        let typing = try Self.textCommand(text)
        let command: String? = replace ? ([Self.clearCommand] + [typing].compactMap { $0 }).joined(separator: "; ") : typing
        guard let command else { return }
        try quiet(try await run(command, what: "the text"), what: "the text", echo: false)
    }

    /// Like `type`'s, its error never quotes the TV: it follows a `type`, and a confused `input` may still echo the text.
    func enter() async throws {
        try quiet(try await run(Self.enterCommand, what: "Enter"), what: "Enter", echo: false)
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

    func launch(_ appId: String) async throws {
        try check(appId)
        let what = "launching \(appId)"
        for category in ["android.intent.category.LEANBACK_LAUNCHER", "android.intent.category.LAUNCHER"] {
            let output = try await text("monkey -p \(appId) -c \(category) 1", what: what)
            if output.contains("Events injected: 1") { return }
            // A phone-style app has no TV launcher activity: try the ordinary one.
            guard output.contains("No activities found") else { break }
        }
        throw TVRemoteError.refused(what: what, text: "Android found nothing to start in it; is it installed?")
    }

    func close(_ appId: String) async throws {
        try check(appId)
        try quiet(try await run("am force-stop \(appId)", what: "closing \(appId)"), what: "closing \(appId)")
    }

    func screenshot() async throws -> RemoteImage {
        // Protected video comes out black (design §5.4 ⚠, with the 4K note in `image`).
        try Self.image(png: try await run("screencap -p", what: "the screenshot", limit: screenshotLimit))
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

    /// Signs in on a fresh connection with the stored key, or a new one; a TV that doesn't know it shows "Allow USB
    /// debugging?" and is waited for until `deadline`. ADB pairs with a prompt: `code` never gets here.
    func pair(code: String?, until deadline: ContinuousClock.Instant) async throws -> PairStep {
        await closeLink()
        guard ContinuousClock.now < deadline else { throw TVRemoteError.pairingTimedOut(host: host, driver: Self.id) }
        let stored = credentials.load(host)
        let key = try stored.flatMap(Self.key) ?? ADBKey.generate()
        let shown = try await open(key, by: min(readyDeadline(), deadline), pairUntil: deadline)
        let credential = RemoteCredential(driver: Self.id, clientKey: key.der.base64EncodedString())
        if credential != stored { credentials.save(credential, for: host) }
        return .paired(already: credential == stored && !shown)
    }

    /// Nil when adbd answers Beaver's CNXN (AUTH, or CNXN with no auth): the first exchange only, so nothing shows on the TV.
    func probe() async -> TVRemoteError? {
        let probe = ADBConnection(host: host, port: port)
        let deadline = readyDeadline()
        do {
            try await probe.connect(by: deadline)
            _ = try await probe.hello(by: deadline)
            await probe.close()
            return nil
        } catch ADBConnection.Failure.tls {
            return Self.wirelessDebugging(host)
        } catch ADBConnection.Failure.unreachable(let why) {
            return .unreachable(host: host, reason: why)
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

    private var closedError: TVRemoteError { .unreachable(host: host, reason: "the TV closed the connection") }

    /// An app id that would go into a command passes `isAppId`, or nothing is sent.
    private func check(_ appId: String) throws {
        guard Self.isAppId(appId) else {
            throw TVRemoteError.refused(what: "\"\(TVText.clean(appId))\"",
                                        text: "that isn't an Android package name (letters, digits and _ in dot-separated parts, "
                                            + "e.g. com.example.app), so Beaver sent nothing")
        }
    }

    // ponytail: AOSP's `input` prints nothing when it worked; check on a TV that no build prints a warning instead.
    /// `input` and `am force-stop` print nothing when they work; anything they print is the reason they didn't.
    /// `echo: false` keeps it out of the error (an exception from `input text` may quote the text): the error says
    /// what failed in Beaver's words, since the tools no longer scrub typed text from a driver's errors.
    private func quiet(_ output: Data, what: String, echo: Bool = true) throws {
        let said = String(decoding: output, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        guard said.isEmpty else { throw TVRemoteError.refused(what: what, text: echo ? said : "Android's input command failed") }
    }

    private func text(_ command: String, what: String, by: ContinuousClock.Instant? = nil) async throws -> String {
        String(decoding: try await run(command, what: what, by: by), as: UTF8.self)
    }

    /// `command`'s output. Getting ready fits the hold's budget, the command `requestTimeout` (or `by`). A connection
    /// that closed before the TV took the command (it dropped while idle) is opened again once; a command the TV may
    /// have started is never sent twice.
    private func run(_ command: String, what: String, limit: Int? = nil, by: ContinuousClock.Instant? = nil) async throws -> Data {
        let reused = link != nil
        try await ensureConnected(by: readyDeadline())
        guard let link else { throw closedError }
        let size = "exec:".utf8.count + command.utf8.count + 1
        let most = await link.maxData
        guard size <= most else {
            throw TVRemoteError.unsupported(what: "This TV's ADB takes commands of at most \(most) bytes, and this one has \(size)",
                                            instead: "Send it in shorter parts")
        }
        let deadline = min(by ?? .now.advanced(by: requestTimeout), ContinuousClock.now.advanced(by: requestTimeout))
        do {
            return try await link.run(command, limit: limit ?? textLimit, by: deadline)
        } catch {
            self.link = nil
            if reused, error as? ADBConnection.Failure == .closed(opened: false) {
                return try await run(command, what: what, limit: limit, by: by)
            }
            throw failure(error, what: what)
        }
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

    /// A signed-in connection, kept in `link`. True when the TV showed its dialog.
    private func open(_ key: ADBKey, by ready: ContinuousClock.Instant, pairUntil: ContinuousClock.Instant?) async throws -> Bool {
        let link = ADBConnection(host: host, port: port)
        do {
            try await link.connect(by: ready)
            let shown = try await link.signIn(key, label: label, by: ready, pairUntil: pairUntil)
            self.link = link
            return shown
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
    /// Android TV and Fire TV over ADB (design §5). `port` is tests' seam: a fake adbd's.
    static func androidTV(port: UInt16 = 5555) -> RemoteDriver {
        RemoteDriver(
            id: AndroidRemote.id, name: "Android TV", platforms: ["android_tv", "amazon_fire_tv"], pairing: .prompt,
            capabilities: Set(RemoteCapability.allCases), keys: RemoteKey.allCases.filter { $0 != .exit },
            texts: Texts(noRemote: "nothing answers like Android's debug bridge on port 5555",
                         check: "on the TV turn on Developer options → Network debugging "
                             + "(Fire TV: Settings → My Fire TV → Developer options → ADB debugging)",
                         pairHow: "a person accepts “Allow USB debugging?” on the TV and ticks “Always allow from this computer”",
                         accept: "choose Allow on the TV, with “Always allow from this computer” ticked "
                             + "(choosing Deny looks the same as not answering)",
                         pairingLine: "Accept “Allow USB debugging?” on the TV, with “Always allow” ticked…"),
            make: { host, keys, timing in AndroidRemote(host: host, keys: keys, port: port, timing: timing) })
    }
}
