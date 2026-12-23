import Foundation
import Testing
@testable import BeaverCore

/// D101's promise, held against every driver in `RemoteDriver.all`: text sent with `remote_type` and the code given to
/// `remote_pair` reach no tool result and no journal row, even from a TV whose own words echo them. A driver added to
/// `all` fails `everyDriverHasACase` until it has a case here, built on its own fake.
@Suite("No driver lets typed text or a pairing code out", .serialized)
struct RemoteSecretsTests {

    /// A fake TV, paired or not, with Beaver's MCP tools in front of it.
    struct Stage: Sendable {
        let store: LogStore
        let call: @Sendable (_ tool: String, _ arguments: JSON) async throws -> JSON
        /// The fake read this text.
        var received: @Sendable (String) -> Bool = { _ in false }
        /// How often an answer the driver was waiting for quoted the secret: 0 means the test proved nothing.
        let echoes: @Sendable () -> Int
        /// The fake answers like a TV again.
        var stopEchoing: @Sendable () -> Void = {}
        /// The code the TV shows and the one it refuses, for a TV that takes only codes of its own making.
        var codes: @Sendable () -> (right: String, wrong: String) = { (rightCode, wrongCode) }
        let stop: @Sendable () -> Void
    }

    struct Case: Sendable {
        /// Paired, and every answer to typed text echoes it.
        let typing: @Sendable () async throws -> Stage
        /// An app id this kind of TV takes.
        let app: String
        /// Not paired: the TV shows `codes().right`, and refuses any other with words that quote `codes().wrong`. Only for the
        /// drivers that pair with a code.
        var pairing: (@Sendable () async throws -> Stage)?
    }

    private static let host = "127.0.0.1"
    /// A space and a quote make Android's shell form differ from the text; `core` is in every form but base64.
    private static let secret = "Zq7 s3cret'Wx9", core = "s3cret"
    // Not digits, as a TV's codes are: the drivers pass on what they are given, and these can't be part of a port, a
    // timeout, an id or a date.
    private static let rightCode = "Kv-right-Jx", wrongCode = "Qz-wrong-Hb"

    static let cases: [String: Case] = [
        "lg": Case(typing: {
            let insert = "ssap://com.webos.service.ime/insertText"
            let tv = try await FakeLGTV.start()
            tv.register = .acceptsKey("K1")
            tv.answer(insert, ["returnValue": false, "errorText": .string("no field for \(secret)")])
            for read in ["system/getSystemInfo", "com.webos.service.update/getCurrentSWInformation",
                         "com.webos.applicationManager/getForegroundAppInfo"] { tv.answer("ssap://" + read, [:]) }
            let f = try RemoteToolsTests.setUp(tv)
            return Stage(store: f.store, call: { try await f.call($0, $1) },
                         received: { text in tv.requests(insert).contains { $0["text"]?.string == text } },
                         // Its answer to every insertText is the echo above.
                         echoes: { tv.requests(insert).count }, stop: { tv.stop() })
        }, app: "com.x.y"),
        "samsung": Case(typing: {
            let tv = try await FakeSamsungTV.start()
            tv.echoTypedTextInAnError = true
            let f = try SamsungToolsFixture(tv)
            return Stage(store: f.store, call: { try await f.call($0, $1) },
                         received: { text in
                             tv.frames.contains { $0["params"]?["Cmd"]?.string == Data(text.utf8).base64EncodedString() }
                         },
                         echoes: { tv.echoes }, stop: { tv.stop() })
        }, app: "3201907018807"),
        "androidtv": Case(typing: {
            let tv = try await FakeADB.start()
            tv.echoTypedTextInAnError = true
            let tools = try tv.tools()
            return Stage(store: tools.store, call: { try await tools.call($0, $1) },
                         received: { text in
                             guard let typing = try? AndroidRemote.textCommand(text) else { return false }
                             return tv.commands.contains { $0.contains(typing) }
                         },
                         echoes: { tv.echoes }, stop: { tv.stop(); tools.cleanUp() })
        }, app: "com.x.y"),
        "appletv": Case(typing: {
            let setup = try await AppleTVSetup.start()
            setup.tv.update { $0.echoTypedText = true }
            return try stage(setup)
        }, app: "com.x.y", pairing: {
            let setup = try await AppleTVSetup.start(paired: false)
            setup.tv.update { $0.code = rightCode; $0.echoInSetupM3 = wrongCode }
            return try stage(setup)
        }),
        "googletv": Case(typing: {
            let setup = try await GoogleTVSetup.start()
            setup.tv.update { $0.beforeStart = [FakeGoogleTV.app("com.x.y", counter: 5, field: (7, "old"))]; $0.echoesText = true }
            return try stage(setup, wrong: "")
        }, app: "com.x.y", pairing: {
            let setup = try await GoogleTVSetup.start(paired: false)
            // Beaver sends only a code that fits both certificates: these do, with another nonce each. Mostly letters, so
            // neither is part of a number.
            let wrong = FakeGoogleTV.code([0xFA, 0xDE])
            setup.tv.update { $0.nonce = [0xBE, 0xDA]; $0.refusal = wrong }
            return try stage(setup, wrong: wrong)
        }),
    ]

    private static func stage(_ setup: GoogleTVSetup, wrong: String) throws -> Stage {
        let store = try LogStore(source: .inMemory)
        let server = MCPServer(tools: BeaverTools.all, context: makeContext(store, fakeUI: FakeUI(), remotes: setup.remotes()),
                               journal: AgentJournal(store: store))
        return Stage(store: store, call: { tool, arguments in
            let body = JSON.object(["jsonrpc": "2.0", "id": 1, "method": "tools/call",
                                    "params": ["name": .string(tool), "arguments": arguments]]).data()
            let data = try #require(await server.handle(body, client: "claude-code/2.1", protocolVersion: "2025-06-18"))
            // Commands are sent, not answered: the TV has read them, and Beaver its echoes, once both are in step.
            if setup.tv.seen.active.count > 0 { try await setup.tv.sync() }
            return try #require(try JSON.parse(data)["result"])
        }, received: { text in setup.tv.seen.edits.contains { $0.text == text } }, echoes: { setup.tv.seen.echoes },
        stopEchoing: { setup.tv.update { $0.refusal = nil } }, codes: { (setup.tv.code, wrong) }, stop: { setup.stop() })
    }

    private static func stage(_ setup: AppleTVSetup) throws -> Stage {
        let store = try LogStore(source: .inMemory)
        let server = setup.server(store)
        return Stage(store: store, call: { tool, arguments in
            let body = JSON.object(["jsonrpc": "2.0", "id": 1, "method": "tools/call",
                                    "params": ["name": .string(tool), "arguments": arguments]]).data()
            let data = try #require(await server.handle(body, client: "claude-code/2.1", protocolVersion: "2025-06-18"))
            return try #require(try JSON.parse(data)["result"])
        }, received: { setup.tv.textOperations.contains(.insert($0)) }, echoes: { setup.tv.echoes },
        stopEchoing: { setup.tv.update { $0.echoInSetupM3 = nil } }, stop: { setup.stop() })
    }

    /// The ways a secret could be written down: as it is, in another case, in base64 and in hex.
    private static func forms(_ secrets: String...) -> [String] {
        secrets.flatMap { secret in
            let hex = secret.utf8.map { String(format: "%02x", $0) }.joined()
            return [secret, secret.lowercased(), secret.uppercased(), Data(secret.utf8).base64EncodedString(), hex, hex.uppercased()]
        }
    }

    /// Every result whole (text blocks and `structuredContent`) and every field of every journal row, one per call.
    private static func expectNone(of secrets: [String], in results: [JSON], _ stage: Stage) async throws {
        let rows = try await stage.store.agentActivity()
        #expect(rows.count == results.count)
        for said in results.map(\.text) + rows.map({ "\($0)" }) {
            for secret in secrets { #expect(!said.contains(secret), "\(said)") }
        }
    }

    @Test("Every driver has a case here, and every driver that pairs with a code has one for the code")
    func everyDriverHasACase() {
        #expect(Set(RemoteDriver.all.map(\.id)) == Set(Self.cases.keys))
        let codes = RemoteDriver.all.filter { if case .code = $0.pairing { true } else { false } }
        #expect(Set(codes.map(\.id)) == Set(Self.cases.filter { $0.value.pairing != nil }.keys))
    }

    @Test("Typed text a TV echoes in its errors is in no result and no journal row", arguments: RemoteDriver.all.map(\.id))
    func typedTextNeverLeaks(_ driver: String) async throws {
        let own = try #require(Self.cases[driver])
        let stage = try await own.typing()
        defer { stage.stop() }
        let host = JSON.string(Self.host)
        let results = [
            try await stage.call("remote_type", ["host": host, "text": .string(Self.secret), "replace": true, "submit": true]),
            // Without `replace` a driver may take another path: Android's one command is refused, its several are unconfirmed.
            try await stage.call("remote_type", ["host": host, "text": .string(Self.secret)]),
            try await stage.call("remote_press", ["host": host, "keys": ["OK"]]),
            try await stage.call("remote_app", ["host": host, "action": "launch", "appId": .string(own.app)]),
            try await stage.call("remote_status", ["host": host]),
        ]
        #expect(results.last?["structuredContent"]?["driver"]?.string == driver, "\(results.last?.text ?? "")")
        #expect(stage.received(Self.secret))
        #expect(stage.echoes() > 0)
        // `core` is in the text as it is, as Android quotes it for its shell and as a URL would carry it; Samsung gets base64.
        try await Self.expectNone(of: Self.forms(Self.secret, Self.core), in: results, stage)
    }

    @Test("A pairing code, wrong or right, is in no result and no journal row",
          arguments: RemoteDriver.all.filter { if case .code = $0.pairing { true } else { false } }.map(\.id))
    func pairingCodeNeverLeaks(_ driver: String) async throws {
        let pairing = try #require(Self.cases[driver]?.pairing)
        let stage = try await pairing()
        defer { stage.stop() }
        let start: JSON = ["host": .string(Self.host), "driver": .string(driver)]
        func finish(_ code: String) -> JSON { ["host": .string(Self.host), "driver": .string(driver), "code": .string(code)] }
        let (right, wrong) = stage.codes()
        var results = [try await stage.call("remote_pair", start), try await stage.call("remote_pair", finish(wrong))]
        #expect(results[0]["structuredContent"]?["outcome"] == "codeNeeded", "\(results[0].text)")
        #expect(results[0]["structuredContent"]?["driver"]?.string == driver)
        // The TV's words with the code in them came with the very answer that says it is wrong.
        #expect(results[1].text.contains(TVRemoteError.wrongCode(host: Self.host).localizedDescription), "\(results[1].text)")
        #expect(stage.echoes() > 0)
        stage.stopEchoing()
        results += [try await stage.call("remote_pair", start), try await stage.call("remote_pair", finish(right))]
        #expect(results[2]["structuredContent"]?["outcome"] == "codeNeeded", "\(results[2].text)")
        #expect(results[3]["structuredContent"]?["outcome"] == "paired", "\(results[3].text)")
        #expect(results[3]["structuredContent"]?["driver"]?.string == driver)
        try await Self.expectNone(of: Self.forms(right, wrong), in: results, stage)
    }
}
