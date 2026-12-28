import Testing
import Foundation
import Network
@testable import BeaverCore

/// A client that hangs up before its reply cancels its call: the listener
/// cancels the request's task, tools stop, and the journal says so.
@Suite("MCP: a client that hangs up cancels its call", .serialized, .timeLimit(.minutes(1)))
struct MCPCancellationTests {

    // MARK: - Clients

    /// Sends one JSON POST and returns the connection without reading the
    /// reply, so the test can hang up mid-call.
    private func send(_ port: UInt16, _ body: String) async throws -> NWConnection {
        let connection = try await connect(toLocalPort: port)
        let head = "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Type: application/json\r\n"
            + "Content-Length: \(body.utf8.count)\r\n\r\n"
        connection.send(content: Data((head + body).utf8), completion: .contentProcessed { _ in })
        return connection
    }

    /// A whole call: the status and the reply.
    private func post(_ port: UInt16, _ body: String) async throws -> (Int, String) {
        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/mcp")!)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = Data(body.utf8)
        let (data, response) = try await URLSession.shared.data(for: request)
        return ((response as! HTTPURLResponse).statusCode, String(decoding: data, as: UTF8.self))
    }

    private func toolCall(_ name: String, _ arguments: String = "{}") -> String {
        #"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"\#(name)","arguments":\#(arguments)}}"#
    }

    /// Polls until `condition` holds; false when it didn't within `timeout`.
    private func eventually(within timeout: Duration = signalTimeout,
                            _ condition: () async throws -> Bool) async rethrows -> Bool {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if try await condition() { return true }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return try await condition()
    }

    /// The journal line `tool` wrote, once it is there.
    private func journalRow(_ store: LogStore, tool: String, within timeout: Duration = signalTimeout) async throws -> AgentActivity? {
        var row: AgentActivity?
        _ = try await eventually(within: timeout) {
            row = try await store.agentActivity().first { $0.tool == tool }
            return row != nil
        }
        return row
    }

    // MARK: - The listener

    @Test("The call's task is cancelled when its client hangs up before the reply",
          .timeLimit(.minutes(1)), arguments: [false, true])
    func hangUpCancels(forced: Bool) async throws {
        let (starts, started) = AsyncStream<Void>.makeStream()
        let (outcomes, outcome) = AsyncStream<Bool>.makeStream()
        let listener = MCPHTTPListener { body, _ in
            started.yield()
            // Far longer than the test waits: only a cancel ends this sleep in time.
            do { try await Task.sleep(for: .seconds(120)); outcome.yield(false) } catch { outcome.yield(true) }
            return body
        }
        let port = try await listener.start(port: 0)
        defer { Task { await listener.stop() } }
        let connection = try await send(port, "{}")
        try await next(of: starts, "The call didn't reach the handler: the client's connection is \(connection.state)")
        // A plain close (FIN) is what an aborted fetch looks like; a reset is a killed client.
        if forced { connection.forceCancel() } else { connection.cancel() }
        #expect(try await next(of: outcomes, "The call wasn't cancelled after its client hung up") == true)
    }

    @Test("A call that completes normally is not cancelled")
    func normalCallUntouched() async throws {
        let listener = MCPHTTPListener { _, _ in
            do { try await Task.sleep(for: .milliseconds(300)); return Data("finished".utf8) }
            catch { return Data("cancelled".utf8) }
        }
        let port = try await listener.start(port: 0)
        defer { Task { await listener.stop() } }
        let (status, text) = try await post(port, "{}")
        #expect(status == 200)
        #expect(text == "finished")
    }

    // MARK: - The dispatcher

    private func slowTool(kind: AgentActivity.Kind, ignoresCancellation: Bool = false)
        -> (MCPTool, AsyncStream<Void>) {
        let (starts, started) = AsyncStream<Void>.makeStream()
        let tool = MCPTool(name: "slow", title: "Slow", description: "Use when testing.", kind: kind,
                           inputSchema: ToolSchema.object([:])) { _, _ in
            started.yield()
            if ignoresCancellation { try? await Task.sleep(for: .seconds(30)) }
            else { try await Task.sleep(for: .seconds(30)) }
            return ToolResult(summary: "done")
        }
        return (tool, starts)
    }

    /// Runs `slow` through the dispatcher and cancels it once its body runs.
    private func cancelMidCall(_ tool: MCPTool, _ starts: AsyncStream<Void>) async throws -> (JSON, [AgentActivity]) {
        let store = try LogStore(source: .inMemory)
        let server = MCPServer(tools: [tool], context: makeContext(store), journal: AgentJournal(store: store))
        let body = Data(toolCall("slow").utf8)
        let call = Task { await server.handle(body, client: "claude-code/2.1.0 (cli)", protocolVersion: nil) }
        try await next(of: starts, "The slow tool didn't start")
        call.cancel()
        let reply = try JSON.parse(try #require(await call.value))
        return (reply, try await store.agentActivity())
    }

    @Test("A cancelled call is journaled: one line that says it was cancelled", .timeLimit(.minutes(1)),
          arguments: [(AgentActivity.Kind.read, "Cancelled: the client disconnected before slow finished."),
                      (.change, "Cancelled: the client disconnected before slow finished. It may have run in part.")])
    func cancelledCallJournaled(kind: AgentActivity.Kind, line: String) async throws {
        let (tool, starts) = slowTool(kind: kind)
        let (reply, journal) = try await cancelMidCall(tool, starts)
        #expect(reply["result"]?["isError"] == true)
        #expect(journal.count == 1)
        #expect(journal.first?.tool == "slow")
        #expect(journal.first?.kind == kind)
        #expect(journal.first?.isError == true)
        #expect(journal.first?.summary == line)
    }

    @Test("A tool that finishes anyway keeps its own journal line", .timeLimit(.minutes(1)))
    func finishedDespiteCancellation() async throws {
        let (tool, starts) = slowTool(kind: .change, ignoresCancellation: true)
        let (reply, journal) = try await cancelMidCall(tool, starts)
        #expect(reply["result"]?["isError"] == false)
        #expect(journal.map(\.summary) == ["done"])
    }

    // MARK: - Beaver's tools, behind the listener

    private struct Served {
        let port: UInt16
        let store: LogStore
        let sessionId: Int64
        let device: FakeDevice
        let ui: FakeUI
        /// The tools whose calls reached the dispatcher.
        let reached: LockedBox<[String]>
        let listener: MCPHTTPListener
    }

    /// The real dispatcher behind the real listener, wired as AgentAccess does.
    private func serve() async throws -> Served {
        let store = try LogStore(source: .inMemory)
        let s = try await store.createSession(source: .live)
        try await seed(store, session: s.id, [(.info, "app", "", "hello")])
        let device = FakeDevice()
        let ui = FakeUI(value: HostSnapshot(liveSessionIds: [s.id]))
        let context = makeContext(store, fakeUI: ui, device: device)
        let server = MCPServer(tools: BeaverTools.all, context: context, journal: AgentJournal(store: store))
        let reached = LockedBox<[String]>([])
        let listener = MCPHTTPListener { body, headers in
            if let tool = (try? JSON.parse(body))?["params"]?["name"]?.string { reached.mutate { $0.append(tool) } }
            return await server.handle(body, client: headers["user-agent"], protocolVersion: headers["mcp-protocol-version"])
        }
        return Served(port: try await listener.start(port: 0), store: store, sessionId: s.id,
                      device: device, ui: ui, reached: reached, listener: listener)
    }

    @Test("logs_wait stops when its client hangs up, and the journal says it was cancelled",
          .timeLimit(.minutes(1)))
    func logsWaitCancelled() async throws {
        let served = try await serve()
        defer { Task { await served.listener.stop() } }
        let connection = try await send(served.port, toolCall("logs_wait", #"{"timeoutMs":20000}"#))
        // logs_wait reads the app's state twice on its way in, then once per
        // poll: the third read means it is waiting for events.
        #expect(await eventually { served.ui.snapshots >= 3 }, "logs_wait never got to waiting: \(connection.state)")
        connection.cancel()
        let row = try await journalRow(served.store, tool: "logs_wait")
        #expect(row?.isError == true)
        #expect(row?.summary == "Cancelled: the client disconnected before logs_wait finished.")
    }

    @Test("commands_send stops collecting when its client hangs up; the command it sent stays sent",
          .timeLimit(.minutes(1)))
    func collectCancelled() async throws {
        let served = try await serve()
        defer { Task { await served.listener.stop() } }
        let connection = try await send(served.port, toolCall("commands_send", #"{"command":"ping","collectLogsMs":20000}"#))
        // The command is out: all the call does from here is collect.
        #expect(await eventually { served.device.sent == ["ping"] })
        connection.cancel()
        let row = try await journalRow(served.store, tool: "commands_send")
        #expect(row?.kind == .change)
        #expect(row?.summary == "Cancelled: the client disconnected before commands_send finished. It may have run in part.")
        #expect(served.device.sent == ["ping"])
    }

    @Test("A watch started by an earlier call keeps running after a later call is cancelled",
          .timeLimit(.minutes(1)))
    func watchSurvives() async throws {
        let served = try await serve()
        defer { Task { await served.listener.stop() } }
        // Over HTTP as well: its own connection closing after the reply must not stop it either.
        let (status, started) = try await post(served.port, toolCall(
            "watch_start", #"{"name":"errs","filter":{"minLevel":"error"},"notify":{"onFirst":true}}"#))
        #expect(status == 200)
        #expect(started.contains(#""isError":false"#))

        let connection = try await send(served.port, toolCall("logs_wait", #"{"timeoutMs":20000}"#))
        // The watch reads the app's state too, so the count of reads says
        // nothing here. The call is in the dispatcher: hanging up cancels it.
        #expect(await eventually { served.reached.value.contains("logs_wait") },
                "logs_wait never reached the dispatcher: \(connection.state)")
        connection.cancel()
        let cancelled = try await journalRow(served.store, tool: "logs_wait")
        #expect(cancelled?.summary.hasPrefix("Cancelled") == true)

        try await seed(served.store, session: served.sessionId, [(.error, "a", "", "boom")])
        var notes: [AgentActivity] = []
        _ = try await eventually {
            notes = try await served.store.agentActivity().filter(\.isAttention)
            return !notes.isEmpty
        }
        #expect(notes.first?.summary.hasPrefix("Watch “errs”: 1 match") == true)
        let (_, status2) = try await post(served.port, toolCall("watch_status", #"{"name":"errs"}"#))
        #expect(status2.contains("fired"))
    }

    // MARK: - Tools that wait on the app

    private func liveContext() async throws -> (ToolContext, FakeDevice) {
        let store = try LogStore(source: .inMemory)
        let s = try await store.createSession(source: .live)
        let device = FakeDevice()   // an app that never answers storage.list
        return (makeContext(store, ui: HostSnapshot(liveSessionIds: [s.id]), device: device), device)
    }

    @Test("storage_snapshot stops waiting for the app when its call is cancelled", .timeLimit(.minutes(1)))
    func snapshotRefreshCancelled() async throws {
        let (ctx, device) = try await liveContext()
        let call = Task { try await StorageTools.snapshot.run(ToolArguments(["timeoutMs": 5000]), ctx) }
        #expect(await eventually { device.sent == ["storage.list"] })
        let cancelledAt = ContinuousClock.now
        call.cancel()
        await #expect(throws: CancellationError.self) { try await call.value }
        #expect(ContinuousClock.now - cancelledAt < .seconds(1))
    }

    @Test("storage_set cancelled while it re-reads storage says so, not that the app stayed silent",
          .timeLimit(.minutes(1)))
    func storageSetCancelled() async throws {
        let (ctx, device) = try await liveContext()
        let call = Task {
            try await StorageTools.set.run(ToolArguments(["layer": "local", "key": "k", "value": "v"]), ctx)
        }
        #expect(await eventually { device.sent == ["storage.local.set k v", "storage.list"] })
        call.cancel()
        await #expect(throws: CancellationError.self) { try await call.value }
    }

    @Test("A device request cancelled while it waits its turn is never sent to the app",
          .timeLimit(.minutes(1)))
    func cancelledInQueueNotSent() async throws {
        // The app holds "slow" until released, so the line stays taken.
        let (gate, release) = AsyncStream<Void>.makeStream()
        let device = ScriptedDevice { _, params in
            if params["name"] == "slow" { _ = await gate.first { _ in true } }
            return [:]
        }
        let client = DeviceMCPClient(setupTimeout: .milliseconds(200)) { await device.handle($0) }
        device.client.withLock { $0 = client }
        func sentCalls() -> [String] { device.frames.withLock { $0.compactMap { $0["params"]?["name"]?.string } } }

        let first = Task { try await client.request("tools/call", params: ["name": "slow"], timeout: .seconds(5)) }
        #expect(await eventually { sentCalls() == ["slow"] })
        let second = Task { try await client.request("tools/call", params: ["name": "second"], timeout: .seconds(5)) }
        try await Task.sleep(for: .milliseconds(100))   // queued behind the first
        second.cancel()
        release.yield()
        _ = try await first.value
        await #expect(throws: CancellationError.self) { try await second.value }
        #expect(sentCalls() == ["slow"])
    }
}
