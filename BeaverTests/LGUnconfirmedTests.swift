import Testing
import Foundation
@testable import BeaverCore

/// D104: an LG TV that takes a request and never answers it. The request may have been acted on, so it is neither
/// "nothing happened" nor sent again. Against `FakeLGTV` on loopback.
@Suite("LG remote: sent, not confirmed (D104)")
struct LGUnconfirmedTests {

    private static let host = "127.0.0.1"
    private static let insertText = "ssap://com.webos.service.ime/insertText"
    private static let sendEnter = "ssap://com.webos.service.ime/sendEnterKey"

    private static func keys() -> MemoryRemoteKeyStore {
        let keys = MemoryRemoteKeyStore()
        keys.save(RemoteCredential(driver: "lg", clientKey: "K1"), for: host)
        return keys
    }

    /// `remote_*` tools with the fake TV as the only kind of remote; each call's result as an error text.
    private static func tools(_ tv: FakeLGTV) throws -> @Sendable (String, JSON) async throws -> String {
        let store = try LogStore(source: .inMemory)
        let remotes = TVRemotes(keys: keys(), drivers: [.lg(urls: { _ in [tv.url] }, requestTimeout: .seconds(1))])
        let server = MCPServer(tools: BeaverTools.all, context: makeContext(store, fakeUI: FakeUI(), remotes: remotes),
                               journal: AgentJournal(store: store))
        return { tool, arguments in
            let body = JSON.object(["jsonrpc": "2.0", "id": 1, "method": "tools/call",
                                    "params": ["name": .string(tool), "arguments": arguments]]).data()
            let data = try #require(await server.handle(body, client: "claude-code/2.1", protocolVersion: "2025-06-18"))
            let result = try #require(try JSON.parse(data)["result"])
            #expect(result["isError"] == true)
            return result["content"]?.array?.first?["text"]?.string ?? ""
        }
    }

    @Test("A text the TV never answers: not \"Nothing was typed\", not suggested again, check the TV")
    func textUnanswered() async throws {
        let tv = try await FakeLGTV.start()
        defer { tv.stop() }
        tv.register = .acceptsKey("K1")
        tv.silence(Self.insertText)
        let typed = try await Self.tools(tv)("remote_type", ["host": "127.0.0.1", "text": "s3cret", "submit": true])
        #expect(typed.contains("Beaver sent the text, and the TV didn't confirm it: it may have gone through"), "\(typed)")
        #expect(typed.contains("Check the TV before sending it again."), "\(typed)")
        #expect(typed.contains("Example: remote_screenshot(host: \"127.0.0.1\")"), "\(typed)")
        #expect(!typed.contains("Nothing was typed") && !typed.contains("remote_type(") && !typed.contains("s3cret"), "\(typed)")
        #expect(tv.requests(Self.insertText).count == 1)
        #expect(tv.requests(Self.sendEnter).isEmpty)
    }

    @Test("An Enter the TV never answers: the text went, Enter may not have been pressed")
    func enterUnanswered() async throws {
        let tv = try await FakeLGTV.start()
        defer { tv.stop() }
        tv.register = .acceptsKey("K1")
        tv.answer(Self.insertText, [:])
        tv.silence(Self.sendEnter)
        let entered = try await Self.tools(tv)("remote_type", ["host": "127.0.0.1", "text": "s3cret", "submit": true])
        #expect(entered.contains("Sent 6 character(s)") && entered.contains(", and Enter may not have been pressed: "), "\(entered)")
        #expect(entered.contains("Don't type it again."), "\(entered)")
        #expect(!entered.contains("remote_type(") && !entered.contains("Enter wasn't pressed"), "\(entered)")
    }

    @Test("A launch or close the TV never answers: check what is in front, don't repeat it")
    func appUnanswered() async throws {
        let tv = try await FakeLGTV.start()
        defer { tv.stop() }
        tv.register = .acceptsKey("K1")
        let call = try Self.tools(tv)
        for action in ["launch", "close"] {
            tv.silence("ssap://system.launcher/\(action)")
            let app = try await call("remote_app", ["host": "127.0.0.1", "action": .string(action), "appId": "com.x.y"])
            #expect(app.contains("Beaver sent the \(action) of com.x.y, and the TV didn't confirm it"), "\(app)")
            #expect(app.contains("Example: remote_status(host: \"127.0.0.1\")") && app.contains("foregroundApp"), "\(app)")
            #expect(!app.contains("remote_app("), "\(app)")
            #expect(tv.requests("ssap://system.launcher/\(action)").count == 1)
        }
    }

    @Test("A connection that drops while the TV has the text: unconfirmed, and the text isn't sent again")
    func aDropAfterTheTextWentOut() async throws {
        let tv = try await FakeLGTV.start()
        defer { tv.stop() }
        tv.register = .acceptsKey("K1")
        tv.silence(Self.insertText)
        let remote = LGRemote(host: Self.host, keys: Self.keys(), urls: { _ in [tv.url] })
        let typing = Task { try await remote.type("s3cret", replace: false) }
        let limit = ContinuousClock.now.advanced(by: .seconds(10))
        while tv.requests(Self.insertText).isEmpty, ContinuousClock.now < limit { try await Task.sleep(for: .milliseconds(10)) }
        tv.drop()
        await #expect(throws: TVRemoteError.unconfirmed(what: "the text")) { try await typing.value }
        #expect(tv.requests(Self.insertText).count == 1)
        #expect(tv.registers.count == 1)
        await remote.disconnect()
    }
}
