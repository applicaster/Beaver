import Testing
import Foundation
import Network
import ImageIO
import CoreGraphics
import Synchronization
@testable import BeaverCore

/// D101: Beaver drives an LG TV like its remote, over LG's network remote (SSAP).
@Suite("TV remote (LG SSAP, D101)", .timeLimit(.minutes(1)))
struct TVRemoteTests {

    private static let pointerURI = "ssap://com.webos.service.networkinput/getPointerInputSocket"

    /// A key store holding `key` for 127.0.0.1, and a registry whose every host is the fake TV.
    private static func setUp(_ tv: FakeLGTV, key: String? = "K1", screenshots: URL? = nil,
                              busyWait: Duration = TVRemotes.busyWait) -> (MemoryRemoteKeyStore, TVRemotes) {
        let keys = MemoryRemoteKeyStore()
        if let key { keys.save(RemoteCredential(driver: "lg", clientKey: key), for: "127.0.0.1") }
        return (keys, TVRemotes(keys: keys, screenshots: screenshots, urls: { _ in [tv.url] }, busyWait: busyWait))
    }

    /// Holds the TV inside `withRemote` for `duration` after pressing UP; returns once it holds it.
    private static func hold(_ remotes: TVRemotes, _ tv: FakeLGTV, for duration: Duration) async throws -> Task<Void, any Error> {
        let holder = Task {
            try await remotes.withRemote("127.0.0.1") { remote in
                try await remote.press(.up)
                try await Task.sleep(for: duration)
            }
        }
        try await until { !tv.keyFrames.isEmpty }
        return holder
    }

    // MARK: - Vocabulary

    @Test("Key names: any case, aliases, _ and - ignored")
    func keyNames() {
        #expect(RemoteKey(parsing: "enter") == .ok)
        #expect(RemoteKey(parsing: "Fast_Forward") == .fastForward)
        #expect(RemoteKey(parsing: "return") == .back)
        #expect(RemoteKey(parsing: "VOLUME_UP") == .volumeUp)
        #expect(RemoteKey(parsing: "select") == .ok)
        #expect(RemoteKey(parsing: "ff") == .fastForward)
        #expect(RemoteKey(parsing: "rew") == .rewind)
        #expect(RemoteKey(parsing: "channel-down") == .channelDown)
        #expect(RemoteKey(parsing: "7") == .digit7)
        #expect(RemoteKey(parsing: "nope") == nil)
        #expect(RemoteKey.names.first == "UP")
        #expect(RemoteKey.names.count == RemoteKey.allCases.count)
    }

    @Test("Hosts: scheme, port, path, IPv4-mapped prefix and interface stripped; this Mac is recognised")
    func hostNormalising() {
        #expect(RemoteHost.normalize("192.168.1.68:3000") == "192.168.1.68")
        #expect(RemoteHost.normalize("http://192.168.1.68/x") == "192.168.1.68")
        #expect(RemoteHost.normalize("::ffff:192.168.1.68") == "192.168.1.68")
        #expect(RemoteHost.normalize("fe80::1%en0") == "fe80::1")
        #expect(RemoteHost.normalize(" TV.local ") == "tv.local")
        #expect(RemoteHost.normalize("wss://[fe80::1]:3001/ssap") == "fe80::1")
        #expect(RemoteHost.normalize("") == nil)
        #expect(RemoteHost.normalize("not a host!") == nil)
        #expect(RemoteHost.isThisMac("127.0.0.1"))
        #expect(RemoteHost.isThisMac("::1"))
        #expect(!RemoteHost.isThisMac("192.0.2.1"))
    }

    // MARK: - Pairing and the key

    @Test("Pairing: no key → the TV prompts, then the key is stored; a second pair uses the stored key")
    func pairsOnce() async throws {
        let tv = try await FakeLGTV.start()
        defer { tv.stop() }
        tv.register = .prompts(thenKey: "K1")
        tv.answer("ssap://system/getSystemInfo", ["modelName": "OLED55C1"])
        let (keys, remotes) = Self.setUp(tv, key: nil)

        let first = try await remotes.pair("127.0.0.1", timeout: .seconds(5))
        let info = RemoteInfo(driver: "lg", host: "127.0.0.1", model: "OLED55C1", osVersion: nil)
        #expect(first == .paired(info))
        #expect(info.label == "OLED55C1 at 127.0.0.1")
        #expect(tv.registers.count == 1)
        #expect(tv.registers.first?["client-key"] == nil)
        #expect(tv.registers.first?["pairingType"] == "PROMPT")
        #expect(tv.registers.first?["manifest"]?["signed"]?["appId"] == "com.lge.test")
        #expect(keys.load("127.0.0.1")?.clientKey == "K1")
        #expect(await remotes.isPaired("127.0.0.1"))
        #expect(await remotes.pairedHosts() == ["127.0.0.1"])

        let second = try await remotes.pair("127.0.0.1", timeout: .seconds(5))
        #expect(second == .alreadyPaired(info))
        #expect(tv.registers.count == 2)
        #expect(tv.registers.last?["client-key"] == "K1")
        #expect(RemoteInfo(driver: "lg", host: "10.0.0.5", model: nil, osVersion: nil).label == "LG TV at 10.0.0.5")
    }

    @Test("Pairing gives up within its timeout")
    func pairTimesOut() async throws {
        let tv = try await FakeLGTV.start()
        defer { tv.stop() }
        tv.register = .promptsForever
        let (keys, remotes) = Self.setUp(tv, key: nil)
        let started = ContinuousClock.now
        // 1.5 s: room for a slow connect under a parallel `swift test`, which would read as .unreachable.
        await #expect(throws: TVRemoteError.pairingTimedOut(host: "127.0.0.1")) {
            try await remotes.pair("127.0.0.1", timeout: .milliseconds(1500))
        }
        #expect(started.duration(to: .now) < .seconds(5))
        #expect(keys.hosts().isEmpty)
    }

    @Test("A declined prompt is pairingDeclined")
    func pairDeclined() async throws {
        let tv = try await FakeLGTV.start()
        defer { tv.stop() }
        tv.register = .declines
        let (keys, remotes) = Self.setUp(tv, key: nil)
        defer { #expect(Self.signed(tv) == [true], "a TV that takes the signed manifest never sees the other") }
        await #expect(throws: TVRemoteError.pairingDeclined(host: "127.0.0.1")) {
            try await remotes.pair("127.0.0.1", timeout: .seconds(5))
        }
        #expect(keys.hosts().isEmpty)
    }

    /// Whether each `register` the TV got had the signed manifest.
    private static func signed(_ tv: FakeLGTV) -> [Bool] { tv.registers.map { $0["manifest"]?["signed"] != nil } }

    @Test("A TV that refuses the signed manifest is paired with the unsigned one, on the same socket, and gets that first from then on")
    func unsignedPairs() async throws {
        let tv = try await FakeLGTV.start()
        defer { tv.stop() }
        tv.register = .refusesSigned(then: .prompts(thenKey: "K1"))
        tv.answer("ssap://com.webos.applicationManager/getForegroundAppInfo", ["appId": "com.x"])
        let (keys, remotes) = Self.setUp(tv, key: nil)
        guard case .paired = try await remotes.pair("127.0.0.1", timeout: .seconds(5)) else {
            Issue.record("expected .paired"); return
        }
        #expect(keys.load("127.0.0.1")?.clientKey == "K1")
        #expect(Self.signed(tv) == [true, false] && tv.opened == 1)
        let asked = tv.registers.last?["manifest"]?["permissions"]?.array ?? []
        #expect(asked.contains("LAUNCH") && asked.contains("READ_LGE_SDX") && asked.filter { $0 == "CONTROL_POWER" }.count == 1)
        #expect(tv.registers.last?["manifest"]?["signatures"] == nil)

        guard case .alreadyPaired = try await remotes.pair("127.0.0.1", timeout: .seconds(5)) else {
            Issue.record("expected .alreadyPaired"); return
        }
        #expect(Self.signed(tv) == [true, false, false])
    }

    @Test("The same with a stored key: a call registers unsigned with it, and the key stays")
    func unsignedWithKey() async throws {
        let tv = try await FakeLGTV.start()
        defer { tv.stop() }
        tv.register = .refusesSigned(then: .prompts(thenKey: "K1"))
        tv.answer("ssap://com.webos.applicationManager/getForegroundAppInfo", ["appId": "com.x"])
        let (keys, remotes) = Self.setUp(tv)
        #expect(try await remotes.withRemote("127.0.0.1") { try await $0.foregroundApp() } == "com.x")
        #expect(Self.signed(tv) == [true, false] && tv.registers.map { $0["client-key"] } == ["K1", "K1"])
        #expect(keys.load("127.0.0.1")?.clientKey == "K1")
    }

    @Test("Both manifests refused: the TV's own words, not a declined pairing nobody was asked about", arguments: [nil, "K1"])
    func bothRefused(key: String?) async throws {
        let tv = try await FakeLGTV.start()
        defer { tv.stop() }
        tv.register = .refuses
        let (keys, remotes) = Self.setUp(tv, key: key)
        let refused = TVRemoteError.refused(what: "the registration", text: FakeLGTV.refusal)
        await #expect(throws: refused) { try await remotes.pair("127.0.0.1", timeout: .seconds(5)) }
        #expect(Self.signed(tv) == [true, false])
        #expect(refused.localizedDescription.contains(FakeLGTV.refusal))
        #expect(keys.load("127.0.0.1")?.clientKey == key)
        // Nothing was learned: the signed one goes first again.
        await #expect(throws: refused) { try await remotes.pair("127.0.0.1", timeout: .seconds(5)) }
        #expect(Self.signed(tv) == [true, false, true, false])
    }

    @Test("A TV that hangs up after refusing the signed manifest gets the unsigned one first on the next connection")
    func refusesAndHangsUp() async throws {
        let tv = try await FakeLGTV.start()
        defer { tv.stop() }
        tv.register = .refusesSigned(then: .prompts(thenKey: "K1"))
        tv.hangUpAfterRefusing()
        let (keys, remotes) = Self.setUp(tv, key: nil)
        await #expect(throws: TVRemoteError.self) { try await remotes.pair("127.0.0.1", timeout: .seconds(5)) }
        #expect(keys.hosts().isEmpty)
        guard case .paired = try await remotes.pair("127.0.0.1", timeout: .seconds(5)) else {
            Issue.record("expected .paired"); return
        }
        #expect(Self.signed(tv) == [true, false] && tv.opened == 2)
        #expect(keys.load("127.0.0.1")?.clientKey == "K1")
    }

    @Test("The unsigned manifest's prompt declined is pairingDeclined")
    func unsignedDeclined() async throws {
        let tv = try await FakeLGTV.start()
        defer { tv.stop() }
        tv.register = .refusesSigned(then: .declines)
        let (_, remotes) = Self.setUp(tv, key: nil)
        await #expect(throws: TVRemoteError.pairingDeclined(host: "127.0.0.1")) {
            try await remotes.pair("127.0.0.1", timeout: .seconds(5))
        }
    }

    @Test("Without a key nothing registers: withRemote is notPaired, reachable only opens a socket")
    func noKeyNeverRegisters() async throws {
        let tv = try await FakeLGTV.start()
        defer { tv.stop() }
        tv.register = .acceptsKey("K1")
        let (_, remotes) = Self.setUp(tv, key: nil)
        await #expect(throws: TVRemoteError.notPaired(host: "127.0.0.1")) {
            try await remotes.withRemote("127.0.0.1") { try await $0.foregroundApp() }
        }
        #expect(tv.messages.isEmpty)
        #expect(tv.opened == 0)
        #expect(await remotes.unreachableReason("127.0.0.1") == nil)
        #expect(tv.opened == 1)
        #expect(tv.messages.isEmpty)
        #expect(await !remotes.isPaired("127.0.0.1"))
        await #expect(throws: TVRemoteError.badHost("not a host!")) {
            try await remotes.withRemote("not a host!") { try await $0.foregroundApp() }
        }
    }

    @Test("A stored key the TV prompts for is stale: dropped, and the next call doesn't register")
    func staleKeyIsDropped() async throws {
        let tv = try await FakeLGTV.start()
        defer { tv.stop() }
        tv.register = .promptsForever
        let (keys, remotes) = Self.setUp(tv)
        await #expect(throws: TVRemoteError.notPaired(host: "127.0.0.1")) {
            try await remotes.withRemote("127.0.0.1") { try await $0.foregroundApp() }
        }
        #expect(keys.load("127.0.0.1") == nil)
        #expect(tv.registers.map { $0["client-key"] } == ["K1"])
        await #expect(throws: TVRemoteError.notPaired(host: "127.0.0.1")) {
            try await remotes.withRemote("127.0.0.1") { try await $0.foregroundApp() }
        }
        #expect(tv.registers.count == 1)
        // Pairing again is the way back.
        tv.register = .prompts(thenKey: "K2")
        guard case .paired = try await remotes.pair("127.0.0.1", timeout: .seconds(5)) else {
            Issue.record("expected .paired"); return
        }
        #expect(keys.load("127.0.0.1")?.clientKey == "K2")
        #expect(tv.registers.last?["client-key"] == nil)
    }

    // MARK: - Keys, text, apps

    @Test("Keys go to the key socket on the main socket's origin, one frame each")
    func pressFrames() async throws {
        let tv = try await FakeLGTV.start()
        defer { tv.stop() }
        tv.register = .acceptsKey("K1")
        let (_, remotes) = Self.setUp(tv)
        try await remotes.withRemote("127.0.0.1") { remote in
            try await remote.press(.ok)
            try await remote.press(.down)
        }
        try await until { tv.keyFrames.count == 2 }
        #expect(tv.keyFrames == ["type:button\nname:ENTER\n\n", "type:button\nname:DOWN\n\n"])
        #expect(tv.requests(Self.pointerURI).count == 1)
        #expect(tv.registers.map { $0["client-key"] } == ["K1"])
        // The TV names its own interface; only the path and query are kept.
        #expect(LGRemote.keySocketURL(FakeLGTV.pointerPath, main: URL(string: "wss://192.168.1.68:3001/ssap")!)
                == URL(string: "wss://192.168.1.68:3001/resources/7a2c/netinput.pointer.sock?token=1"))
        #expect(LGRemote.keySocketURL(FakeLGTV.pointerPath, main: URL(string: "ws://[fe80::1]:3000")!)
                == URL(string: "ws://[fe80::1]:3000/resources/7a2c/netinput.pointer.sock?token=1"))
    }

    @Test("Text and the keyboard's Enter")
    func textAndEnter() async throws {
        let tv = try await FakeLGTV.start()
        defer { tv.stop() }
        tv.register = .acceptsKey("K1")
        tv.answer("ssap://com.webos.service.ime/insertText", [:])
        tv.answer("ssap://com.webos.service.ime/sendEnterKey", [:])
        tv.answer("ssap://com.webos.service.ime/deleteCharacters", [:])
        let (_, remotes) = Self.setUp(tv)
        try await remotes.withRemote("127.0.0.1") { remote in
            try await remote.type("héllo", replace: true)
            try await remote.erase(2)
            try await remote.enter()
        }
        #expect(tv.requests("ssap://com.webos.service.ime/insertText") == [["text": "héllo", "replace": true]])
        #expect(tv.requests("ssap://com.webos.service.ime/deleteCharacters") == [["count": 2]])
        #expect(tv.requests("ssap://com.webos.service.ime/sendEnterKey").count == 1)
    }

    @Test("Apps: the foreground app, the launch points, launch and close")
    func apps() async throws {
        let tv = try await FakeLGTV.start()
        defer { tv.stop() }
        tv.register = .acceptsKey("K1")
        tv.answer("ssap://com.webos.applicationManager/getForegroundAppInfo", ["appId": "com.x", "windowId": ""])
        tv.answer("ssap://com.webos.applicationManager/listLaunchPoints",
                  ["launchPoints": [["id": "com.x", "title": "X", "icon": "http://tv/x.png"],
                                    ["id": "youtube.leanback.v4", "title": "YouTube"]]])
        tv.answer("ssap://system.launcher/launch", ["id": "com.x"])
        tv.answer("ssap://system.launcher/close", [:])
        let (_, remotes) = Self.setUp(tv)
        let (foreground, list) = try await remotes.withRemote("127.0.0.1") { remote in
            try await remote.launch("com.x")
            try await remote.close("com.x")
            return (try await remote.foregroundApp(), try await remote.apps())
        }
        #expect(foreground == "com.x")
        #expect(list == [RemoteApp(id: "com.x", title: "X"), RemoteApp(id: "youtube.leanback.v4", title: "YouTube")])
        #expect(tv.requests("ssap://system.launcher/launch") == [["id": "com.x"]])
        #expect(tv.requests("ssap://system.launcher/close") == [["id": "com.x"]])
    }

    // MARK: - INPUT and power off (D108)

    private static let inputs = "ssap://tv/getExternalInputList", switchInput = "ssap://tv/switchInput"
    private static let foreground = "ssap://com.webos.applicationManager/getForegroundAppInfo"
    private static let powerState = "ssap://com.webos.service.tvpower/power/getPowerState", turnOff = "ssap://system/turnOff"

    private static func input(_ n: Int, connected: Bool) -> JSON {
        ["id": .string("HDMI_\(n)"), "label": .string("HDMI \(n)"), "connected": .bool(connected), "appId": .string("com.webos.app.hdmi\(n)")]
    }

    @Test("INPUT: the connected input after the one in front, round to the first; the first when an app is in front; all count when none is marked", arguments: [
        ("com.webos.app.hdmi1", [true, false, true], "HDMI_3"),
        ("com.webos.app.hdmi3", [true, false, true], "HDMI_1"),
        ("com.example.app", [false, true, true], "HDMI_2"),
        ("com.webos.app.hdmi1", [false, false, false], "HDMI_2"),
        ("com.webos.app.hdmi1", [false, true], "HDMI_2"),
    ])
    func inputSwitches(_ front: String, _ connected: [Bool], _ expected: String) async throws {
        let tv = try await FakeLGTV.start()
        defer { tv.stop() }
        tv.register = .acceptsKey("K1")
        tv.answer(Self.inputs, ["devices": .array(connected.enumerated().map { Self.input($0.offset + 1, connected: $0.element) })])
        tv.answer(Self.foreground, ["appId": .string(front)])
        tv.answer(Self.switchInput, [:])
        let (_, remotes) = Self.setUp(tv)
        try await remotes.withRemote("127.0.0.1") { try await $0.press(.input) }
        #expect(tv.requests(Self.switchInput) == [["inputId": .string(expected)]])
        #expect(tv.keyFrames.isEmpty && tv.requests(Self.pointerURI).isEmpty)
    }

    @Test("INPUT with nowhere to go sends nothing and says so; the TV's refusal of the list or of the switch is passed on")
    func inputRefused() async throws {
        let tv = try await FakeLGTV.start()
        defer { tv.stop() }
        tv.register = .acceptsKey("K1")
        tv.answer(Self.foreground, ["appId": "com.webos.app.hdmi1"])
        let (_, remotes) = Self.setUp(tv)
        func failure() async throws -> TVRemoteError? {
            do { try await remotes.withRemote("127.0.0.1") { try await $0.press(.input) } } catch { return error as? TVRemoteError }
            return nil
        }
        #expect(try await failure() == .refused(what: "tv/getExternalInputList", text: "404 no such service or method"))
        tv.answer(Self.inputs, ["devices": [Self.input(1, connected: true), Self.input(2, connected: false)]])
        let only = try #require(try await failure()?.localizedDescription)
        #expect(only.contains("HDMI 1 is the TV's only connected input and is on screen already") && only.contains("sent nothing"), "\(only)")
        tv.answer(Self.inputs, ["devices": []])
        #expect(try await failure()?.localizedDescription.contains("lists no input") == true)
        #expect(tv.requests(Self.switchInput).isEmpty)
        tv.answer(Self.inputs, ["devices": [Self.input(1, connected: true), Self.input(2, connected: true)]])
        tv.answer(Self.switchInput, ["returnValue": false, "errorText": "401 insufficient permissions"])
        #expect(try await failure() == .refused(what: "tv/switchInput", text: "401 insufficient permissions"))
        #expect(tv.requests(Self.switchInput).count == 1)
    }

    @Test("Power off: turnOff once, on a TV that says it is on or doesn't say; never to one in standby, which it would turn on", arguments: [
        ("Active", true), ("Screen Off", true), (nil, true), ("Active Standby", false), ("Suspend", false), ("Power Off", false),
    ])
    func powerOff(_ state: String?, _ told: Bool) async throws {
        let tv = try await FakeLGTV.start()
        defer { tv.stop() }
        tv.register = .acceptsKey("K1")
        if let state { tv.answer(Self.powerState, ["state": .string(state)]) }
        tv.answer(Self.turnOff, [:])
        let (_, remotes) = Self.setUp(tv)
        #expect(try await remotes.powerOff("127.0.0.1") == (told ? .sent : .alreadyOff))
        #expect(tv.requests(Self.turnOff).count == (told ? 1 : 0))
    }

    @Test("A TV that hangs up on turnOff without a word was told, once; one that refuses it wasn't")
    func powerOffHangsUp() async throws {
        let tv = try await FakeLGTV.start()
        defer { tv.stop() }
        tv.register = .acceptsKey("K1")
        let (_, remotes) = Self.setUp(tv)
        await #expect(throws: TVRemoteError.refused(what: "system/turnOff", text: "404 no such service or method")) {
            try await remotes.powerOff("127.0.0.1")
        }
        tv.silence(Self.turnOff)
        let told = Task { try await remotes.powerOff("127.0.0.1") }
        try await until { tv.requests(Self.turnOff).count == 2 }
        tv.drop()
        #expect(try await told.value == .sent)
        #expect(tv.requests(Self.turnOff).count == 2)
    }

    @Test("A TV that doesn't say in time whether it is on is sent no turnOff: in standby that would turn it on")
    func powerOffUnsure() async throws {
        let tv = try await FakeLGTV.start()
        defer { tv.stop() }
        tv.register = .acceptsKey("K1")
        tv.silence(Self.powerState)
        tv.answer(Self.turnOff, [:])
        let keys = MemoryRemoteKeyStore()
        keys.save(RemoteCredential(driver: "lg", clientKey: "K1"), for: "127.0.0.1")
        let remotes = TVRemotes(keys: keys, urls: { _ in [tv.url] }, infoTimeout: .milliseconds(300))
        do {
            _ = try await remotes.powerOff("127.0.0.1")
            Issue.record("told a TV that may be off")
        } catch {
            #expect(error.localizedDescription.contains("didn't say whether it is on")
                    && error.localizedDescription.contains("Beaver sent none; try again"), "\(error.localizedDescription)")
        }
        #expect(tv.requests(Self.powerState).count == 1 && tv.requests(Self.turnOff).isEmpty)
    }

    // MARK: - Screenshot

    @Test("Screenshot: executeOneShot's image is fetched from the TV's own address")
    func screenshot() async throws {
        let tv = try await FakeLGTV.start()
        defer { tv.stop() }
        tv.register = .acceptsKey("K1")
        let jpeg = jpegData(width: 4, height: 3)
        tv.image = (jpeg, "image/jpeg")
        tv.answer("ssap://tv/executeOneShot", ["imageUri": .string("http://10.0.0.99:\(tv.httpPort)/shot/1.jpg")])
        let (_, remotes) = Self.setUp(tv)
        let image = try await remotes.withRemote("127.0.0.1") { try await $0.screenshot() }
        #expect(image == RemoteImage(data: jpeg, mimeType: "image/jpeg", width: 4, height: 3))
        #expect(tv.httpPaths == ["/shot/1.jpg"])
    }

    @Test("Screenshot: a URL that answers no image, or more than 10 MB, is refused")
    func screenshotRejectsNonImages() async throws {
        let tv = try await FakeLGTV.start()
        defer { tv.stop() }
        tv.register = .acceptsKey("K1")
        tv.answer("ssap://tv/executeOneShot", ["imageUri": .string("http://10.0.0.99:\(tv.httpPort)/shot.jpg")])
        let (_, remotes) = Self.setUp(tv)
        func refused() async -> Bool {
            do {
                _ = try await remotes.withRemote("127.0.0.1") { try await $0.screenshot() }
                return false
            } catch TVRemoteError.refused { return true } catch { return false }
        }
        tv.image = (Data("<html>login</html>".utf8), "text/html")
        #expect(await refused())
        tv.image = (Data(count: 11 << 20), "image/jpeg")
        #expect(await refused())
    }

    @Test("Screenshot: an address that isn't http or https is refused before anything is read")
    func screenshotRefusesOtherSchemes() async throws {
        let tv = try await FakeLGTV.start()
        defer { tv.stop() }
        tv.register = .acceptsKey("K1")
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("tv-shot-\(UUID().uuidString).jpg")
        try jpegData(width: 4, height: 3).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        tv.answer("ssap://tv/executeOneShot", ["imageUri": .string(file.absoluteString)])
        let (_, remotes) = Self.setUp(tv)
        await #expect(throws: TVRemoteError.refused(what: "the screenshot", text: "its picture's address isn't http or https")) {
            try await remotes.withRemote("127.0.0.1") { try await $0.screenshot() }
        }
        #expect(tv.httpPaths.isEmpty)
    }

    @Test("Screenshot: a redirect is refused, not followed")
    func screenshotRefusesRedirects() async throws {
        let tv = try await FakeLGTV.start()
        defer { tv.stop() }
        tv.register = .acceptsKey("K1")
        tv.image = (jpegData(width: 4, height: 3), "image/jpeg")
        tv.httpMode = .redirect(to: "/elsewhere.jpg")
        tv.answer("ssap://tv/executeOneShot", ["imageUri": .string("http://127.0.0.1:\(tv.httpPort)/shot.jpg")])
        let (_, remotes) = Self.setUp(tv)
        await #expect(throws: TVRemoteError.refused(what: "the screenshot", text: "HTTP 302")) {
            try await remotes.withRemote("127.0.0.1") { try await $0.screenshot() }
        }
        #expect(tv.httpPaths == ["/shot.jpg"])
    }

    @Test("Screenshot: a body past 10 MB is refused while it is read, not once it is whole")
    func screenshotCapWhileReading() async throws {
        let tv = try await FakeLGTV.start()
        defer { tv.stop() }
        tv.register = .acceptsKey("K1")
        // No length, and the connection stays open: only a reader that counts as it goes can stop.
        tv.image = (Data(count: 11 << 20), "image/jpeg")
        tv.httpMode = .heldOpen
        tv.answer("ssap://tv/executeOneShot", ["imageUri": .string("http://127.0.0.1:\(tv.httpPort)/shot.jpg")])
        let (_, remotes) = Self.setUp(tv)
        let started = ContinuousClock.now
        await #expect(throws: TVRemoteError.refused(what: "the screenshot", text: "the picture is over 10 MB")) {
            try await remotes.withRemote("127.0.0.1") { try await $0.screenshot() }
        }
        #expect(started.duration(to: .now) < .seconds(8))
    }

    @Test("Screenshot: one deadline for the whole download, not an idle timer")
    func screenshotDeadline() async throws {
        let tv = try await FakeLGTV.start()
        defer { tv.stop() }
        tv.register = .acceptsKey("K1")
        tv.httpMode = .drip
        tv.answer("ssap://tv/executeOneShot", ["imageUri": .string("http://127.0.0.1:\(tv.httpPort)/shot.jpg")])
        let keys = MemoryRemoteKeyStore()
        keys.save(RemoteCredential(driver: "lg", clientKey: "K1"), for: "127.0.0.1")
        let remote = LGRemote(host: "127.0.0.1", keys: keys, urls: { _ in [tv.url] }, requestTimeout: .seconds(1))
        let started = ContinuousClock.now
        await #expect(throws: TVRemoteError.noAnswer(what: "the screenshot")) { try await remote.screenshot() }
        #expect(started.duration(to: .now) < .seconds(4))
        await remote.disconnect()
    }

    // MARK: - Failures

    @Test("No network access for Beaver reads as the Local Network setting, and a probe says why it failed")
    func localNetworkHint() async throws {
        guard case .unreachable(_, let reason)? = LGRemote.connectError(URLError(.notConnectedToInternet), host: "10.0.0.5")
                as? TVRemoteError else { Issue.record("expected .unreachable"); return }
        #expect(reason.contains("Local Network"))
        let tv = try await FakeLGTV.start()
        let (_, remotes) = Self.setUp(tv, key: nil)
        tv.stop()
        #expect(await remotes.unreachableReason("127.0.0.1") != nil)
    }

    @Test("A key the Keychain didn't keep: pair throws, it doesn't say paired")
    func pairChecksTheKeyWasKept() async throws {
        let tv = try await FakeLGTV.start()
        defer { tv.stop() }
        tv.register = .prompts(thenKey: "K1")
        let remotes = TVRemotes(keys: ForgetfulKeyStore(), urls: { _ in [tv.url] }, infoTimeout: .milliseconds(300))
        await #expect(throws: TVRemoteError.keyNotKept(host: "127.0.0.1")) {
            try await remotes.pair("127.0.0.1", timeout: .seconds(5))
        }
    }

    @Test("Registering with the stored key has one deadline: frames the TV sends meanwhile don't extend it")
    func registerDeadlineIsFixed() async throws {
        let tv = try await FakeLGTV.start()
        defer { tv.stop() }
        tv.register = .chatters(frames: 40)  // one unrelated reply every 100 ms, for 4 s
        let keys = MemoryRemoteKeyStore()
        keys.save(RemoteCredential(driver: "lg", clientKey: "K1"), for: "127.0.0.1")
        let remote = LGRemote(host: "127.0.0.1", keys: keys, urls: { _ in [tv.url] }, registerTimeout: .milliseconds(800))
        let started = ContinuousClock.now
        await #expect(throws: TVRemoteError.noAnswer(what: "the registration")) { try await remote.foregroundApp() }
        #expect(started.duration(to: .now) < .milliseconds(3000))
        await remote.disconnect()
    }

    @Test("What a TV says goes out on one line and at most 200 characters")
    func tvTextIsCapped() {
        #expect(TVText.clean("webOS\nTV\r\n6") == "webOS TV 6")
        let long = TVText.clean(String(repeating: "a", count: 500))
        #expect(long.count == 201 && long.hasSuffix("…"))
        #expect(TVRemoteError.refused(what: "x", text: String(repeating: "b", count: 500) + "\nend").localizedDescription.count < 300)
    }

    @Test("The TV's errors: an error reply, returnValue false, no reply")
    func tvErrors() async throws {
        let tv = try await FakeLGTV.start()
        defer { tv.stop() }
        tv.register = .acceptsKey("K1")
        let keys = MemoryRemoteKeyStore()
        keys.save(RemoteCredential(driver: "lg", clientKey: "K1"), for: "127.0.0.1")
        let remote = LGRemote(host: "127.0.0.1", keys: keys, urls: { _ in [tv.url] }, requestTimeout: .milliseconds(300))
        // Not in the TV's table: it answers as a TV does for an unknown method.
        await #expect(throws: TVRemoteError.refused(what: "system.launcher/launch", text: "404 no such service or method")) {
            try await remote.launch("com.nope")
        }
        tv.answer("ssap://system.launcher/launch", ["returnValue": false, "errorText": "app not found"])
        await #expect(throws: TVRemoteError.refused(what: "system.launcher/launch", text: "app not found")) {
            try await remote.launch("com.nope")
        }
        tv.silence("ssap://system.launcher/close")
        await #expect(throws: TVRemoteError.unconfirmed(what: "the close of com.nope")) {
            try await remote.close("com.nope")
        }
        #expect(TVRemoteError.refused(what: "system.launcher/launch", text: "app not found").localizedDescription
                    .contains("app not found"))
        await remote.disconnect()
    }

    @Test("The TV drops its sockets: the next request reconnects once with the stored key")
    func reconnectsOnce() async throws {
        let tv = try await FakeLGTV.start()
        defer { tv.stop() }
        tv.register = .acceptsKey("K1")
        tv.answer("ssap://com.webos.applicationManager/getForegroundAppInfo", ["appId": "com.x"])
        let (_, remotes) = Self.setUp(tv)
        try await remotes.withRemote("127.0.0.1") { remote in
            try await remote.press(.up)
            #expect(try await remote.foregroundApp() == "com.x")
        }
        #expect(tv.registers.count == 1)
        tv.drop()
        let app = try await remotes.withRemote("127.0.0.1") { try await $0.foregroundApp() }
        #expect(app == "com.x")
        #expect(tv.registers.map { $0["client-key"] } == ["K1", "K1"])
    }

    @Test("One sequence at a time per TV; wait: false is busy instead of queueing")
    func oneSequencePerTV() async throws {
        let tv = try await FakeLGTV.start()
        defer { tv.stop() }
        tv.register = .acceptsKey("K1")
        let (_, remotes) = Self.setUp(tv)
        @Sendable func three(_ key: RemoteKey) async throws {
            try await remotes.withRemote("127.0.0.1") { remote in
                for _ in 0..<3 {
                    try await remote.press(key)
                    try await Task.sleep(for: .milliseconds(50))
                }
            }
        }
        async let a: Void = three(.up)
        async let b: Void = three(.down)
        try await until { !tv.keyFrames.isEmpty }
        await #expect(throws: TVRemoteError.busy(host: "127.0.0.1")) {
            try await remotes.withRemote("127.0.0.1", wait: false) { _ in }
        }
        _ = try await (a, b)
        try await until { tv.keyFrames.count == 6 }
        let names = tv.keyFrames.map { $0.contains("UP") ? "A" : "B" }.joined()
        #expect(names == "AAABBB" || names == "BBBAAA")
    }

    @Test("A caller cancelled while it waits for the TV never runs its body")
    func cancelledWaiterSendsNothing() async throws {
        let tv = try await FakeLGTV.start()
        defer { tv.stop() }
        tv.register = .acceptsKey("K1")
        let (_, remotes) = Self.setUp(tv)
        let holder = try await Self.hold(remotes, tv, for: .milliseconds(300))
        let waiter = Task { try await remotes.withRemote("127.0.0.1") { try await $0.press(.down) } }
        try await Task.sleep(for: .milliseconds(50))  // queued behind the holder
        waiter.cancel()
        do {
            try await waiter.value
            Issue.record("the cancelled call should throw")
        } catch {
            #expect(error is CancellationError || error as? TVRemoteError == .busy(host: "127.0.0.1"))
        }
        try await holder.value
        try await remotes.withRemote("127.0.0.1") { try await $0.press(.up) }
        try await until { tv.keyFrames.count == 2 }
        #expect(tv.keyFrames == ["type:button\nname:UP\n\n", "type:button\nname:UP\n\n"])
    }

    @Test("Waiting for a held TV is bounded: .busy at the limit, and the lock isn't left stuck")
    func waitIsBounded() async throws {
        let tv = try await FakeLGTV.start()
        defer { tv.stop() }
        tv.register = .acceptsKey("K1")
        let (_, remotes) = Self.setUp(tv, busyWait: .milliseconds(300))
        let holder = try await Self.hold(remotes, tv, for: .seconds(2))
        let ran = Mutex(false)
        let started = ContinuousClock.now
        await #expect(throws: TVRemoteError.busy(host: "127.0.0.1")) {
            try await remotes.withRemote("127.0.0.1") { _ in ran.withLock { $0 = true } }
        }
        let waited = started.duration(to: .now)
        #expect(waited >= .milliseconds(290) && waited < .milliseconds(1500))
        #expect(!ran.withLock { $0 })
        try await holder.value
        try await remotes.withRemote("127.0.0.1") { try await $0.press(.down) }
        try await until { tv.keyFrames.count == 2 }
        #expect(tv.keyFrames.last == "type:button\nname:DOWN\n\n")
    }

    @Test("Getting ready is one budget: a key socket the TV never names fails at the budget, not at the sum of the steps")
    func gettingReadyIsOneBudget() async throws {
        let tv = try await FakeLGTV.start()
        defer { tv.stop() }
        tv.register = .acceptsKey("K1")
        tv.silence(FakeLGTV.pointerURI)
        let keys = MemoryRemoteKeyStore()
        keys.save(RemoteCredential(driver: "lg", clientKey: "K1"), for: "127.0.0.1")
        // Step by step this could take 1 + 4 + 6 + 1 s; together it gets 1 s.
        let remote = LGRemote(host: "127.0.0.1", keys: keys, urls: { _ in [tv.url] }, connectTimeout: .seconds(1),
                              requestTimeout: .seconds(6), registerTimeout: .seconds(4))
        let started = ContinuousClock.now
        await #expect(throws: TVRemoteError.noAnswer(what: "com.webos.service.networkinput/getPointerInputSocket")) {
            try await remote.press(.up)
        }
        let took = started.duration(to: .now)
        #expect(took >= .milliseconds(900) && took < .milliseconds(3500))
        #expect(tv.keyFrames.isEmpty)
        await remote.disconnect()
    }

    @Test("Pairing doesn't wait for the model and OS: a TV that never answers them is still .paired, within the info budget")
    func pairDoesNotWaitForInfo() async throws {
        let tv = try await FakeLGTV.start()
        defer { tv.stop() }
        tv.register = .prompts(thenKey: "K1")
        tv.silence("ssap://system/getSystemInfo")
        tv.silence("ssap://com.webos.service.update/getCurrentSWInformation")
        let keys = MemoryRemoteKeyStore()
        let remotes = TVRemotes(keys: keys, urls: { _ in [tv.url] }, infoTimeout: .milliseconds(300))
        let started = ContinuousClock.now
        let outcome = try await remotes.pair("127.0.0.1", timeout: .seconds(5))
        #expect(outcome == .paired(RemoteInfo(driver: "lg", host: "127.0.0.1", model: nil, osVersion: nil)))
        #expect(started.duration(to: .now) < .seconds(2))
        #expect(keys.load("127.0.0.1")?.clientKey == "K1")
    }

    @Test("The ready budget is the hold's: past it, a dropped key socket isn't opened again in that hold; the next hold opens it")
    func readyBudgetIsPerHold() async throws {
        let tv = try await FakeLGTV.start()
        defer { tv.stop() }
        tv.register = .acceptsKey("K1")
        tv.dropKeySocket(afterFrames: 1, thenSilent: true)
        let keys = MemoryRemoteKeyStore()
        keys.save(RemoteCredential(driver: "lg", clientKey: "K1"), for: "127.0.0.1")
        // 2 s: the first key gets ready well within it even under a parallel `swift test`.
        let remotes = TVRemotes(keys: keys, urls: { _ in [tv.url] }, readyTimeout: .seconds(2))
        let failed = try await remotes.withRemote("127.0.0.1") { remote in
            try await remote.press(.up)
            try await until { tv.keyFrames.count == 1 }
            try await Task.sleep(for: .milliseconds(2100))
            let started = ContinuousClock.now
            await #expect(throws: TVRemoteError.self) { try await remote.press(.down) }
            return started.duration(to: .now)
        }
        // A fresh budget would wait 2 s for the key socket the TV never names.
        #expect(failed < .seconds(1))
        try await Task.sleep(for: .milliseconds(100))
        #expect(tv.keyFrames == ["type:button\nname:UP\n\n"])

        tv.dropKeySocket(afterFrames: nil)
        try await remotes.withRemote("127.0.0.1") { try await $0.press(.left) }
        try await until { tv.keyFrames.count == 2 }
        #expect(tv.keyFrames.last == "type:button\nname:LEFT\n\n")
    }

    @Test("A TV that hangs up right after pairing and answers nothing more: still .paired, within the info budget, key stored")
    func pairSurvivesInfoFailure() async throws {
        let tv = try await FakeLGTV.start()
        defer { tv.stop() }
        tv.register = .prompts(thenKey: "K1")
        tv.hangUpAfterRegistering()
        let keys = MemoryRemoteKeyStore()
        let remotes = TVRemotes(keys: keys, urls: { _ in [tv.url] }, infoTimeout: .milliseconds(300))
        let started = ContinuousClock.now
        let outcome = try await remotes.pair("127.0.0.1", timeout: .seconds(5))
        #expect(outcome == .paired(RemoteInfo(driver: "lg", host: "127.0.0.1", model: nil, osVersion: nil)))
        #expect(started.duration(to: .now) < .seconds(2))
        #expect(keys.load("127.0.0.1")?.clientKey == "K1")

        // Which path pair's info() takes depends on when the drop is noticed. Once it is, info() must
        // reconnect (a fresh remote, like one that noticed it, has no connection), and that too gives up
        // within the info budget, not the 10 s ready budget.
        let remote = LGRemote(host: "127.0.0.1", keys: keys, urls: { _ in [tv.url] }, infoTimeout: .milliseconds(300))
        let reconnecting = ContinuousClock.now
        _ = try? await remote.info()
        #expect(reconnecting.duration(to: .now) < .seconds(1))
    }

    @Test("Pairing a held TV is .busy within the wait limit, not after its own timeout")
    func pairWhileBusy() async throws {
        let tv = try await FakeLGTV.start()
        defer { tv.stop() }
        tv.register = .acceptsKey("K1")
        let (_, remotes) = Self.setUp(tv, busyWait: .milliseconds(300))
        let holder = try await Self.hold(remotes, tv, for: .seconds(2))
        let started = ContinuousClock.now
        await #expect(throws: TVRemoteError.busy(host: "127.0.0.1")) {
            try await remotes.pair("127.0.0.1", timeout: .seconds(5))
        }
        #expect(started.duration(to: .now) < .milliseconds(1500))
        #expect(tv.registers.count == 1)
        try await holder.value
    }

    @Test("The certificate rule: trust on first use, the same hash passes, another fails; no ws once a hash is stored")
    func certificateRule() throws {
        let host = "192.168.1.68"
        #expect(try LGRemote.checkCertificate(stored: nil, presented: "aa", host: host) == "aa")
        #expect(try LGRemote.checkCertificate(stored: "aa", presented: "aa", host: host) == nil)
        #expect(try LGRemote.checkCertificate(stored: nil, presented: nil, host: host) == nil)
        #expect(throws: TVRemoteError.certificateChanged(host: host)) {
            try LGRemote.checkCertificate(stored: "aa", presented: "bb", host: host)
        }
        let urls = LGRemote.ssapURLs(host)
        #expect(urls.map(\.absoluteString) == ["wss://192.168.1.68:3001/ssap", "ws://192.168.1.68:3000"])
        #expect(LGRemote.candidates(urls, credential: RemoteCredential(driver: "lg", clientKey: "k")) == urls)
        let pinned = LGRemote.candidates(urls, credential: RemoteCredential(driver: "lg", clientKey: "k", certSHA256: "aa"))
        #expect(pinned.map(\.absoluteString) == ["wss://192.168.1.68:3001/ssap"])
    }

    @Test("Screenshots are saved as <host>-<time>.jpg; the newest 20 are kept")
    func screenshotCache() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("tv-screenshots-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let remotes = TVRemotes(keys: MemoryRemoteKeyStore(), screenshots: dir)
        let image = RemoteImage(data: Data([1, 2, 3]), mimeType: "image/jpeg", width: 1, height: 1)
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        var saved: [URL] = []
        for i in 0..<25 {
            saved.append(try await remotes.saveScreenshot(image, host: "192.168.1.68", at: start.addingTimeInterval(Double(i))))
        }
        let files = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        #expect(files.count == 20)
        #expect(files.allSatisfy { $0.hasPrefix("192.168.1.68-") && $0.hasSuffix(".jpg") })
        #expect(saved.prefix(5).allSatisfy { !FileManager.default.fileExists(atPath: $0.path) })
        #expect(saved.suffix(20).allSatisfy { FileManager.default.fileExists(atPath: $0.path) })
        #expect(try Data(contentsOf: saved[24]) == Data([1, 2, 3]))
    }

    @Test("A device's TV address is its connection's peer address")
    func peerHost() async {
        let device = FakeDevice(hosts: [7: "192.168.1.68"])
        #expect(await device.host(of: 7) == "192.168.1.68")
        #expect(await device.host(of: 8) == nil)
        #expect(WSServer.host(of: .hostPort(host: "::ffff:192.168.1.68", port: 5000)) == "192.168.1.68")
        #expect(WSServer.host(of: .hostPort(host: "192.168.1.68", port: 5000)) == "192.168.1.68")
        #expect(WSServer.host(of: .hostPort(host: "fe80::1%lo0", port: 5000)) == "fe80::1")
    }
}

// MARK: - Helpers

private struct Timeout: Error {}

private func until(_ timeout: Duration = .seconds(10), _ condition: @Sendable () async -> Bool) async throws {
    let deadline = ContinuousClock.now.advanced(by: timeout)
    while ContinuousClock.now < deadline {
        if await condition() { return }
        try await Task.sleep(for: .milliseconds(10))
    }
    throw Timeout()
}

/// A Keychain that says nothing when it fails to keep a key.
private final class ForgetfulKeyStore: RemoteKeyStore {
    func load(_ host: String) -> RemoteCredential? { nil }
    func save(_ credential: RemoteCredential, for host: String) {}
    func remove(_ host: String) {}
    func hosts() -> [String] { [] }
}

/// A real JPEG of one colour, for ImageIO to measure.
func jpegData(width: Int, height: Int) -> Data {
    let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
    context.setFillColor(red: 1, green: 0, blue: 0, alpha: 1)
    context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    let data = NSMutableData()
    let destination = CGImageDestinationCreateWithData(data, "public.jpeg" as CFString, 1, nil)!
    CGImageDestinationAddImage(destination, context.makeImage()!, nil)
    CGImageDestinationFinalize(destination)
    return data as Data
}

/// An LG TV's network remote on loopback: the SSAP WebSocket (main socket
/// and key socket on one port), and the screenshot over plain HTTP on a
/// second listener. Records every frame.
final class FakeLGTV: Sendable {
    /// How the TV answers `register`. A register carrying the known key is
    /// accepted at once in `.prompts`; `.acceptsKey` accepts any register.
    enum Register: Sendable {
        case acceptsKey(String)
        case prompts(thenKey: String)
        case promptsForever
        case declines
        /// An error before any prompt.
        case refuses
        /// `.refuses` a signed manifest, as new firmware does, and answers an unsigned one as `then` says.
        indirect case refusesSigned(then: Register)
        /// Never registers: sends `frames` unrelated replies to the register id, 100 ms apart.
        case chatters(frames: Int)
    }

    /// How the screenshot's HTTP server answers.
    enum HTTP: Sendable {
        case image
        /// 302 to `to` for any other path.
        case redirect(to: String)
        /// The headers, then one byte every 100 ms, never finishing.
        case drip
        /// The image with no length, and the connection left open.
        case heldOpen
    }

    /// What the TV names as its key socket: its own interface, not ours.
    static let pointerPath = "ws://10.0.0.99:1/resources/7a2c/netinput.pointer.sock?token=1"
    static let refusal = "403 Pairing rejected: blacklisted certificate detected"
    static let pointerURI = "ssap://com.webos.service.networkinput/getPointerInputSocket"

    private struct State {
        var register = Register.promptsForever
        var replies: [String: JSON] = [
            "ssap://com.webos.service.networkinput/getPointerInputSocket": ["socketPath": .string(FakeLGTV.pointerPath)],
        ]
        var silent: Set<String> = []
        /// Frames on the main socket, parsed.
        var messages: [JSON] = []
        /// Frames that aren't JSON: the key socket's.
        var keyFrames: [String] = []
        var connections: [NWConnection] = []
        var opened = 0
        var image = (body: Data(), type: "image/jpeg")
        var http = HTTP.image
        var httpPaths: [String] = []
        /// `dropKeySocket(afterFrames:)`: the key frame count that closes it, and whether it closed.
        var keySocketLimit: Int?
        var keySocketDropped = false
        /// Once dropped, the request for a new key socket goes unanswered instead of refused.
        var keySocketSilent = false
        /// `hangUpAfterRegistering()`: close the main socket after `registered`, then answer no connection.
        var hangUp = false
        var hangUpAfterRefusing = false
        var deaf = false
    }
    private let state = Mutex(State())
    private let ws: NWListener
    private let http: NWListener
    private let queue = DispatchQueue(label: "FakeLGTV")
    let wsPort: UInt16
    let httpPort: UInt16

    var url: URL { URL(string: "ws://127.0.0.1:\(wsPort)")! }

    var register: Register {
        get { state.withLock { $0.register } }
        set { state.withLock { $0.register = newValue } }
    }
    var image: (body: Data, type: String) {
        get { state.withLock { $0.image } }
        set { state.withLock { $0.image = newValue } }
    }
    var httpMode: HTTP {
        get { state.withLock { $0.http } }
        set { state.withLock { $0.http = newValue } }
    }
    func answer(_ uri: String, _ payload: JSON) { state.withLock { $0.replies[uri] = payload } }
    func silence(_ uri: String) { state.withLock { _ = $0.silent.insert(uri) } }
    /// The TV closes the key socket once `count` key frames arrived, and from then on refuses to name a new one
    /// (`thenSilent`: never answers the request). nil: the key socket works again.
    func dropKeySocket(afterFrames count: Int?, thenSilent: Bool = false) {
        state.withLock { s in
            s.keySocketLimit = count
            s.keySocketSilent = thenSilent
            if count == nil { s.keySocketDropped = false }
        }
    }
    /// The TV closes the main socket right after `registered`, and from then on never answers a connection.
    func hangUpAfterRegistering() { state.withLock { $0.hangUp = true } }
    /// Closes the connection right after an error that refuses a registration.
    func hangUpAfterRefusing() { state.withLock { $0.hangUpAfterRefusing = true } }

    var messages: [JSON] { state.withLock { $0.messages } }
    var keyFrames: [String] { state.withLock { $0.keyFrames } }
    var opened: Int { state.withLock { $0.opened } }
    var httpPaths: [String] { state.withLock { $0.httpPaths } }
    /// The payloads of every `register`.
    var registers: [JSON] { messages.filter { $0["type"] == "register" }.map { $0["payload"] ?? .null } }
    /// The payloads of the requests to `uri` (`{}` when none was sent).
    func requests(_ uri: String) -> [JSON] {
        messages.filter { $0["type"] == "request" && $0["uri"]?.string == uri }.map { $0["payload"] ?? [:] }
    }

    private init(ws: NWListener, http: NWListener) {
        self.ws = ws; self.http = http
        wsPort = ws.port?.rawValue ?? 0; httpPort = http.port?.rawValue ?? 0
    }

    static func start() async throws -> FakeLGTV {
        // Loopback only: nothing on the network reaches the fake TV.
        let loopback = NWEndpoint.hostPort(host: "127.0.0.1", port: .any)
        let params = NWParameters.tcp
        params.defaultProtocolStack.applicationProtocols.insert(NWProtocolWebSocket.Options(), at: 0)
        params.requiredLocalEndpoint = loopback
        let httpParams = NWParameters.tcp
        httpParams.requiredLocalEndpoint = loopback
        let ws = try NWListener(using: params)
        let http = try NWListener(using: httpParams)
        let queue = DispatchQueue(label: "FakeLGTV.start")
        for (listener, name) in [(ws, "The fake LG TV's socket listener"), (http, "The fake LG TV's HTTP listener")] {
            listener.newConnectionHandler = { $0.cancel() }
            try await listener.startListening(as: name, on: queue)
        }
        let tv = FakeLGTV(ws: ws, http: http)
        ws.newConnectionHandler = { [weak tv] in tv?.serveSocket($0) }
        http.newConnectionHandler = { [weak tv] in tv?.serveHTTP($0) }
        return tv
    }

    func stop() {
        ws.cancel(); http.cancel()
        drop()
    }

    /// The TV closes every socket it has open.
    func drop() {
        for c in state.withLock({ s in defer { s.connections = [] }; return s.connections }) { c.cancel() }
    }

    private func serveSocket(_ c: NWConnection) {
        let deaf = state.withLock { s in s.connections.append(c); s.opened += 1; return s.deaf }
        guard !deaf else { return }  // never started: the handshake never completes
        c.stateUpdateHandler = { if case .failed = $0 { c.cancel() } }
        c.start(queue: queue)
        receive(c)
    }

    private func receive(_ c: NWConnection) {
        c.receiveMessage { [weak self] data, context, _, error in
            guard let self else { return }
            let opcode = (context?.protocolMetadata(definition: NWProtocolWebSocket.definition) as? NWProtocolWebSocket.Metadata)?.opcode
            if let data, opcode == .text {
                if let m = try? JSON.parse(data), m.object != nil {
                    state.withLock { $0.messages.append(m) }
                    handle(m, on: c)
                } else {
                    let drop = state.withLock { s in
                        s.keyFrames.append(String(decoding: data, as: UTF8.self))
                        guard s.keyFrames.count == s.keySocketLimit else { return false }
                        s.keySocketDropped = true
                        return true
                    }
                    if drop { c.cancel(); return }
                }
            }
            if error == nil, context?.isFinal != true { receive(c) } else { c.cancel() }
        }
    }

    private func handle(_ m: JSON, on c: NWConnection) {
        let id = m["id"] ?? .null
        switch m["type"]?.string {
        case "register":
            let key = m["payload"]?["client-key"]?.string
            let prompt: JSON = ["type": "response", "id": id, "payload": ["pairingType": "PROMPT", "returnValue": true]]
            func registered(_ k: String) {
                let reply: JSON = ["type": "registered", "id": id, "payload": ["client-key": .string(k)]]
                let hangUp = state.withLock { s in s.deaf = s.deaf || s.hangUp; return s.hangUp }
                if hangUp { Self.send(reply, on: c) { c.cancel() } } else { Self.send(reply, on: c) }
            }
            var register = register
            if case .refusesSigned(let then) = register { register = m["payload"]?["manifest"]?["signed"] == nil ? then : .refuses }
            switch register {
            case .refuses, .refusesSigned:
                let refusal: JSON = ["type": "error", "id": id, "error": .string(Self.refusal), "payload": [:]]
                if state.withLock({ $0.hangUpAfterRefusing }) { Self.send(refusal, on: c) { c.cancel() } } else { Self.send(refusal, on: c) }
            case .acceptsKey(let k):
                registered(k)
            case .prompts(let k):
                if key != k { Self.send(prompt, on: c) }
                registered(k)
            case .promptsForever:
                Self.send(prompt, on: c)
            case .declines:
                Self.send(prompt, on: c)
                Self.send(["type": "error", "id": id, "error": "403 User denied access", "payload": [:]], on: c)
            case .chatters(let frames):
                chatter(["type": "response", "id": id, "payload": ["returnValue": true]], on: c, left: frames)
            }
        case "request":
            let uri = m["uri"]?.string ?? ""
            let (reply, silent, noKeySocket) = state.withLock {
                let lost = $0.keySocketDropped && uri == Self.pointerURI
                return ($0.replies[uri], $0.silent.contains(uri) || (lost && $0.keySocketSilent), lost)
            }
            guard !silent else { return }
            guard case .object(var payload)? = reply, !noKeySocket else {
                Self.send(["type": "error", "id": id, "error": "404 no such service or method", "payload": [:]], on: c)
                return
            }
            if payload["returnValue"] == nil { payload["returnValue"] = true }
            Self.send(["type": "response", "id": id, "payload": .object(payload)], on: c)
        default:
            break
        }
    }

    private static func send(_ message: JSON, on c: NWConnection, then done: (@Sendable () -> Void)? = nil) {
        let context = NWConnection.ContentContext(identifier: "ssap", metadata: [NWProtocolWebSocket.Metadata(opcode: .text)])
        let completion: NWConnection.SendCompletion
        if let done { completion = .contentProcessed { _ in done() } } else { completion = .idempotent }
        c.send(content: message.data(), contentContext: context, isComplete: true, completion: completion)
    }

    /// `message`, then again every 100 ms, `left` times in all, while the socket is open.
    private func chatter(_ message: JSON, on c: NWConnection, left: Int) {
        guard left > 0, case .ready = c.state else { return }
        Self.send(message, on: c)
        queue.asyncAfter(deadline: .now() + 0.1) { [weak self] in self?.chatter(message, on: c, left: left - 1) }
    }

    private func serveHTTP(_ c: NWConnection) {
        state.withLock { $0.connections.append(c) }
        c.start(queue: queue)
        c.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, _, _ in
            guard let self else { return }
            let line = String(decoding: data ?? Data(), as: UTF8.self).split(separator: "\r\n").first ?? ""
            let path = line.split(separator: " ").dropFirst().first.map(String.init) ?? ""
            let (image, mode) = state.withLock { s in s.httpPaths.append(path); return (s.image, s.http) }
            switch mode {
            case .redirect(let to) where path != to:
                let head = "HTTP/1.1 302 Found\r\nLocation: \(to)\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
                c.send(content: Data(head.utf8), completion: .contentProcessed { _ in c.cancel() })
            case .drip:
                c.send(content: Data("HTTP/1.1 200 OK\r\nContent-Type: image/jpeg\r\n\r\n".utf8), completion: .idempotent)
                drip(c, left: 300)
            case .heldOpen:
                c.send(content: Data("HTTP/1.1 200 OK\r\nContent-Type: \(image.type)\r\n\r\n".utf8) + image.body,
                       completion: .idempotent)
            default:
                let head = "HTTP/1.1 200 OK\r\nContent-Type: \(image.type)\r\nContent-Length: \(image.body.count)\r\nConnection: close\r\n\r\n"
                c.send(content: Data(head.utf8) + image.body, completion: .contentProcessed { _ in c.cancel() })
            }
        }
    }

    /// One byte every 100 ms, `left` times, while the client listens.
    private func drip(_ c: NWConnection, left: Int) {
        queue.asyncAfter(deadline: .now() + 0.1) { [weak self] in
            guard left > 0, case .ready = c.state else { return }
            c.send(content: Data([0xFF]), completion: .contentProcessed { [weak self] _ in self?.drip(c, left: left - 1) })
        }
    }
}
