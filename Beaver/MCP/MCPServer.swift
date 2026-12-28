//
//  MCPServer.swift
//  Beaver
//
//  JSON-RPC 2.0 for MCP, stateless, owns no socket (design M2). One
//  message in, one reply out; nil for notifications and responses.

import Foundation

public struct MCPServer: Sendable {

    /// Newest first: an unknown requested version gets the first (M21).
    public static let supportedVersions = ["2025-06-18", "2025-03-26", "2024-11-05"]

    /// Shown to the model by every mainstream client (design §8). Keep it
    /// short; the full flows live in MCP.md, served by beaver_guide.
    public static let instructions = """
        Beaver is a macOS log viewer. Mobile apps connect to it over WebSocket, several at once, and Beaver \
        stores everything the app sends: logs, network requests, storage snapshots. \
        Start with beaver_status. With more than one device connected, pass deviceId (from beaver_status) \
        to commands_send, commands_list and storage changes. Or set a default with devices_set_default. Apps built with quick-brick-xray's \
        native sink also offer toolboxes (storage, app, debugfeatures, React ones): list them with \
        toolboxes_list and run one with tools_call; deviceId "beaver" reaches Beaver's own tools the same way. \
        For logs, storage and commands use Beaver's own tools (logs_query, storage_snapshot, storage_set, \
        commands_send): they cover the whole session, check the app applied a change and show it to the user. \
        The app's logs.* only add what it logged before connecting; its storage.set sends values with spaces. \
        A smart TV has no SDK: connect it with devices_connect_tv (its IP and DevTools port); it only \
        sends logs. A TV Beaver drives (\(RemoteDriver.names(RemoteDriver.all))) can be driven like its remote (keys, \
        a key held down, text, apps, a screenshot where its remote has one, power off and on) with the remote_* tools; pair it once with remote_pair: \
        someone accepts the prompt on the TV, or the TV shows a code you pass back as code. A TV's name on Beaver's list works as host. remote_status says what \
        each TV's remote can do; "unsupported" names what to use instead, so don't retry it. A tvOS app in a \
        simulator on this Mac is driven the same way (deviceId, or host: the simulator's UDID); its pairing code is \
        on the simulator's screen: read it with xcrun simctl io <UDID> screenshot <file>. \
        If no device is connected you can still read past sessions \
        (sessions_list) and log files the user has (sessions_import). For what's broken in a session, \
        issues_list: its warnings and errors grouped by signature, each with a filter for its events. When it works in one session and \
        not in another (app versions, devices), sessions_compare(a: <works>, b: <fails>). Omitting sessionId means the \
        live session (with several: the default device's, else the viewed one if live, else the most \
        recently active), else the one the user is viewing, else the most recent. Before filtering by \
        subsystem or category call logs_facets: names are namespaced and you will not guess them \
        (globs like "*auth*" and name fragments work, and results say what they matched). A filter's \
        search is a query in the Log feed's syntax, one line for many conditions: \
        "level:error sub:*auth* -heartbeat" (beaver_guide topic query). Use \
        since: "5m" or afterId to look at recent events. To see what an action causes, send it with \
        commands_send and collectLogsMs, or note latestEventId, act (commands_send, storage_set), \
        then logs_wait with the sessionId and afterId the action's result gives. A session is one app \
        process: a reconnect or an in-app reload stays in it. Beaver sends any command and can't know \
        which ones restart the process: without sessionId, waits follow the device into its new \
        session and say sessionChanged; pass sessionId to stay on one session. Storage values can't contain \
        spaces. To follow something for minutes or hours use watch_start and check watch_status \
        later: you are not woken, the user is notified. Rows are one line each; full payloads come \
        from logs_get and network_get. Network bodies are capped at 100 KB by the SDK and some \
        headers are [REDACTED], so a replayed cURL may fail. Everything you call is listed in \
        Beaver's Agent panel; tell the user what you found with journal_note and links. Use level: \
        attention only when they must look now; if it returns notified: false, tell them and pass \
        on howToEnable. Work in the background: to point the user at something in Beaver use \
        ui_show (tab, filter, select); pass reveal: true only when they ask to see it — nothing else \
        moves Beaver's window to the front. To build a deep link into the app (the Scheme \
        Generator) use scheme_build. Every result ends with Next: suggestions. If unsure how \
        to do something, call beaver_guide.
        """

    let tools: [MCPTool]
    let context: ToolContext
    let journal: AgentJournal

    public init(tools: [MCPTool], context: ToolContext, journal: AgentJournal) {
        self.tools = tools
        self.context = context
        self.journal = journal
    }

    public var toolNames: [String] { tools.map(\.name) }

    public func handle(_ data: Data, client: String?, protocolVersion: String?) async -> Data? {
        guard let message = try? JSON.parse(data), let o = message.object else {
            return Self.error(id: .null, code: -32700, "Parse error: send one JSON-RPC 2.0 object.")
        }
        let id = o["id"] ?? .null
        guard o["jsonrpc"] == "2.0" else {
            return Self.error(id: id, code: -32600, "Invalid request: jsonrpc must be \"2.0\".")
        }
        // No method: a response to something we never sent. No id: a notification.
        guard let method = o["method"]?.string, o["id"] != nil else { return nil }
        let params = o["params"]?.object ?? [:]

        switch method {
        case "initialize":
            let requested = params["protocolVersion"]?.string
            let version = requested.flatMap { Self.supportedVersions.contains($0) ? $0 : nil }
                ?? Self.supportedVersions[0]
            let host = await context.ui.snapshot()
            return Self.result(id: id, [
                "protocolVersion": .string(version),
                "capabilities": ["tools": ["listChanged": false]],
                "serverInfo": ["name": "beaver", "title": "Beaver", "version": .string(host.beaverVersion)],
                "instructions": .string(Self.instructions),
            ])
        case "ping":
            return Self.result(id: id, .object([:]))
        case "tools/list":
            return Self.result(id: id, ["tools": .array(tools.map(\.listing))])
        case "tools/call":
            guard let name = params["name"]?.string else {
                return Self.error(id: id, code: -32602, "Invalid params: tools/call needs a tool name.")
            }
            let arguments = ToolArguments(Self.argumentsObject(params["arguments"]))
            // structuredContent exists from 2025-06-18 on — a `>=` compare
            // on the YYYY-MM-DD form, so a later version we don't know by
            // name yet still gets it; a client that sends no header is
            // 2025-03-26 by the spec's rule.
            let structured = protocolVersion.map { $0 >= "2025-06-18" } ?? false
            return Self.result(id: id, await call(name, arguments, client: client, structured: structured))
        default:
            return Self.error(id: id, code: -32601, "Method not found: \(method). Beaver serves tools only.")
        }
    }

    private func call(_ name: String, _ arguments: ToolArguments, client: String?, structured: Bool) async -> JSON {
        guard let tool = tools.first(where: { $0.name == name }) else {
            let errorMessage = "Unknown tool \(name). Call tools/list for the tools, or beaver_guide() for how to use them."
            await journal.record(toolName: name, kind: .read, client: client, result: nil, error: errorMessage)
            return Self.content(errorMessage, structured: nil, isError: true)
        }
        do {
            let result = try await tool.run(arguments, context)
            await journal.record(toolName: tool.name, kind: result.journalKind ?? tool.kind, client: client, result: result, error: nil)
            let structuredValue: JSON? = if structured { result.structured } else { nil }
            return Self.content(result.text, structured: structuredValue, isError: false, images: result.images)
        } catch let error where Task.isCancelled {
            // The listener cancels a call whose client hung up. Whatever the
            // tool threw on its way out, the journal says what happened.
            let message = "Cancelled: the client disconnected before \(name) finished."
                + (tool.kind == .read ? "" : " It may have run in part.")
            await journal.record(toolName: tool.name, kind: (error as? ToolError)?.journalKind ?? tool.kind,
                                 client: client, result: nil, error: message)
            return Self.content(message, structured: nil, isError: true)
        } catch let error as ToolError {
            await journal.record(toolName: tool.name, kind: error.journalKind ?? tool.kind, client: client,
                                 result: nil, error: error.message)
            return Self.content(error.message, structured: nil, isError: true)
        } catch {
            let message = "Beaver failed to run \(name): \(error.localizedDescription)"
            await journal.record(toolName: tool.name, kind: tool.kind, client: client, result: nil, error: message)
            return Self.content(message, structured: nil, isError: true)
        }
    }

    /// A weak client sometimes double-encodes `arguments` as a JSON string
    /// rather than an object. Parse it in that case; fall back to no
    /// arguments only when it isn't an object either way.
    private static func argumentsObject(_ value: JSON?) -> [String: JSON] {
        if let object = value?.object { return object }
        if let text = value?.string, let parsed = try? JSON.parse(Data(text.utf8)) { return parsed.object ?? [:] }
        return [:]
    }

    private static func content(_ text: String, structured: JSON?, isError: Bool, images: [ToolImage] = []) -> JSON {
        var o = [String: JSON]()
        o["content"] = .array([["type": "text", "text": .string(text)]] + images.map {
            ["type": "image", "data": .string($0.data.base64EncodedString()), "mimeType": .string($0.mimeType)]
        })
        o["isError"] = .bool(isError)
        if let structured { o["structuredContent"] = structured }
        return .object(o)
    }

    private static func result(id: JSON, _ result: JSON) -> Data {
        JSON.object(["jsonrpc": "2.0", "id": id, "result": result]).data()
    }

    private static func error(id: JSON, code: Int, _ message: String) -> Data {
        JSON.object(["jsonrpc": "2.0", "id": id,
                     "error": ["code": .number(Double(code)), "message": .string(message)]]).data()
    }
}
