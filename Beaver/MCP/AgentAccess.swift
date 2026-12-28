//
//  AgentAccess.swift
//  Beaver
//
//  The only thing the app calls (design §3.2, M24). Access control for
//  customers, when it is decided, is one check in start().

import Foundation

public actor AgentAccess {
    public static let defaultPort: UInt16 = 9081
    public static let enabledKey = "agentAccessEnabled"
    public static let portKey = "mcpPort"

    private let server: MCPServer
    private let watches: Watches
    private var listener: MCPHTTPListener?
    /// Bumped by every `start()`/`stop()`; the value a call bumped it to
    /// is its ticket. Checked against the current value at every point
    /// where that call is about to touch `self.listener` after an
    /// `await` — including inside `drain()`'s loop, not just before and
    /// after it — so a call whose ticket is no longer current backs off
    /// instead of undoing or redoing a later call's work. See `start()`.
    private var generation: UInt64 = 0
    /// Test seam only (production callers pass nothing): invoked once a
    /// `start()` has claimed its listener, before that listener is bound,
    /// so a test can pause a `start()` there and race a `stop()` against
    /// it deterministically.
    private let beforeBind: (@Sendable () async -> Void)?
    /// Test seam only (production callers pass nothing): invoked from
    /// `drain()` right after it clears `self.listener`, before it awaits
    /// that listener's `stop()`, so a test can pause a drain mid-flight
    /// and race another call against it deterministically.
    private let duringDrain: (@Sendable () async -> Void)?

    public init(store: LogStore, ui: any AgentUI, device: any DeviceLink, remotes: TVRemotes,
                beforeBind: (@Sendable () async -> Void)? = nil,
                duringDrain: (@Sendable () async -> Void)? = nil) {
        let watches = Watches()
        self.watches = watches
        server = MCPServer(tools: BeaverTools.all,
                           context: ToolContext(store: store, ui: ui, device: device, watches: watches, remotes: remotes),
                           journal: AgentJournal(store: store))
        self.beforeBind = beforeBind
        self.duringDrain = duringDrain
    }

    /// Starts (or restarts) the listener; returns the bound port.
    ///
    /// Reentrancy-safe the same way `MCPHTTPListener.start`/`stop` are,
    /// one level up, via a generation counter rather than a raw identity
    /// check alone: a `stop()` (or a later `start()`) that lands anywhere
    /// during this call — including while it is draining the previous
    /// listener, or while a *previous* call's drain is itself suspended
    /// mid-stop — bumps `generation` and wins. This call, and `drain()`
    /// on its behalf, notice the mismatch (checked after draining, inside
    /// `drain()`'s own loop, and again after the bind) and throw
    /// `CancellationError` instead of publishing, or leaving bound, a
    /// listener nobody asked for. Overlapping `start()`s are
    /// last-call-wins. Callers that only care about the latest
    /// `start()`/`stop()` should ignore a `CancellationError` thrown by a
    /// superseded `start()`.
    @discardableResult
    public func start(port: UInt16) async throws -> UInt16 {
        generation &+= 1
        let mine = generation
        await drain(mine)
        guard generation == mine else { throw CancellationError() }
        let server = self.server
        let listener = MCPHTTPListener { body, headers in
            await server.handle(body, client: headers["user-agent"], protocolVersion: headers["mcp-protocol-version"])
        }
        self.listener = listener
        await beforeBind?()
        do {
            let bound = try await listener.start(port: port)
            guard generation == mine, self.listener === listener else {
                throw CancellationError()
            }
            return bound
        } catch {
            if self.listener === listener { self.listener = nil }
            await listener.stop()
            throw error
        }
    }

    public func stop() async {
        generation &+= 1
        await drain(generation)
        // Turned off: no watch should notify the person afterwards.
        _ = await watches.removeAll()
    }

    /// Stops and clears whatever listener is currently claimed, as long
    /// as `mine` is still the current generation. Looped because a
    /// listener that shows up while we're awaiting a stop (another call
    /// raced in, saw the same generation as `mine`, and claimed one) must
    /// be stopped too before we're done — but gated on `generation` so
    /// that once a *later* call has moved the generation on, this loop
    /// stops touching `self.listener` and leaves it for that later call
    /// to manage, rather than tearing down a listener it never drained.
    private func drain(_ mine: UInt64) async {
        while generation == mine, let listener {
            self.listener = nil
            await duringDrain?()
            await listener.stop()
        }
    }

    public static func configuredPort(_ defaults: UserDefaults = .standard) -> UInt16 {
        let value = defaults.integer(forKey: portKey)
        return (1...65_535).contains(value) ? UInt16(value) : defaultPort
    }

    /// Settings → Agents → Port (D92): nil when Beaver can use it, else why not.
    public static func portProblem(_ port: Int) -> String? {
        guard (1024...65_535).contains(port) else { return "Use a port from 1024 to 65535." }
        guard port != 9080 else { return "9080 is Beaver's WebSocket port for devices." }
        return nil
    }

    public static func setupCommand(port: UInt16) -> String {
        "claude mcp add --scope user --transport http beaver http://127.0.0.1:\(port)/mcp"
    }

    /// One card on the Agent panel's "Connect agent" screen: a client (or a
    /// check), a short note, and the one thing to copy.
    public struct SetupStep: Sendable, Equatable {
        public let title: String
        public let note: String
        public let code: String
    }

    /// How to hand Beaver to an agent, for the port Beaver is on. The
    /// "Connect agent" screen shows these as cards; README.md → "Agent
    /// Access (MCP)" carries the same steps for the default port.
    public static func setupSteps(port: UInt16) -> [SetupStep] {
        let url = "http://127.0.0.1:\(port)/mcp"
        return [
            SetupStep(
                title: "Claude Code",
                note: "Run once in Terminal — it works in every project. Then just ask, e.g. “use beaver: what went wrong with login?”. Remove later with: claude mcp remove beaver",
                code: setupCommand(port: port)),
            SetupStep(
                title: "Cursor",
                note: "Add to ~/.cursor/mcp.json (merge into \"mcpServers\" if the file already exists), then enable beaver in Cursor Settings → MCP.",
                code: """
                    {
                      "mcpServers": {
                        "beaver": { "url": "\(url)" }
                      }
                    }
                    """),
            SetupStep(
                title: "Perplexity (Mac app)",
                note: "Settings → Connectors → install the PerplexityXPC helper → Add Connector → Simple. Name it beaver and paste this command. Needs Node.js; it bridges Perplexity's local connectors to Beaver.",
                code: "npx -y mcp-remote \(url)"),
            SetupStep(
                title: "Other MCP clients",
                note: "Add a Streamable HTTP server at this address. A client that only runs commands can use the Perplexity command instead.",
                code: url),
            SetupStep(
                title: "Check it answers",
                note: "Run in Terminal while Beaver is open. You should get a JSON list of Beaver's tools.",
                code: "curl -s -X POST \(url) -H 'Content-Type: application/json' -d '{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/list\"}'"),
            SetupStep(
                title: "First prompt",
                note: "Paste into your agent. Plain words are enough — it finds its way around Beaver on its own, and everything it does shows up in the Agent panel.",
                code: "Use beaver: look at the app's logs from the last 10 minutes and tell me about errors and failing network requests."),
        ]
    }

    /// The same steps as one plain text, for "Copy all".
    public static func setupInstructions(port: UInt16) -> String {
        let intro = """
            Connect an AI agent to Beaver

            Beaver runs an MCP server on this Mac at http://127.0.0.1:\(port)/mcp (loopback only). \
            Keep Beaver open with Agent Access (MCP) turned on in Beaver → Settings… → Agents.
            """
        let steps = setupSteps(port: port).map { step in
            "\(step.title)\n\(step.note)\n\n\(step.code)"
        }
        return ([intro] + steps).joined(separator: "\n\n")
    }

    public struct Capability: Sendable, Equatable {
        public let icon: String
        public let title: String
        public let note: String
        public let example: String
        public let tools: [String]
    }

    /// What an agent can do through Beaver, for the "What an agent can do"
    /// screen. Every tool in `BeaverTools.all` is on exactly one card (tested).
    public static let capabilities: [Capability] = [
        Capability(
            icon: "dot.radiowaves.left.and.right",
            title: "Know what's going on",
            note: "Which apps are connected — several at once — and which one is the default, which sessions are live, and what you're looking at in Beaver right now.",
            example: "Use beaver: what is connected, and what am I looking at?",
            tools: ["beaver_status", "ui_state", "beaver_guide"]),
        Capability(
            icon: "text.alignleft",
            title: "Read the logs",
            note: "Counts by level, subsystem and category, log lines by filter or time, and full payloads of the lines that matter.",
            example: "Use beaver: what did the app log about login in the last 15 minutes?",
            tools: ["logs_facets", "logs_query", "logs_get", "logs_clear"]),
        Capability(
            icon: "exclamationmark.triangle",
            title: "See what's broken",
            note: "The session's errors and warnings grouped by signature, with counts, first and last time — and, when you ask, mark one as known noise for this app.",
            example: "Use beaver: what's broken in this session?",
            tools: ["issues_list", "issues_ignore"]),
        Capability(
            icon: "network",
            title: "Inspect network requests",
            note: "Find requests by status, method, host or text, read headers and bodies, and copy one as cURL, fetch() or JSON.",
            example: "Use beaver: show the failing requests and give me the first one as cURL.",
            tools: ["network_query", "network_get", "network_copy"]),
        Capability(
            icon: "tray.2",
            title: "Read and change storage",
            note: "Session, local and keychain storage, fresh from the app, and what changed in it during the session. Set or delete a key and Beaver checks the app applied it.",
            example: "Use beaver: set local storage key onboardingSeen to false.",
            tools: ["storage_snapshot", "storage_diff", "storage_set", "storage_delete"]),
        Capability(
            icon: "terminal",
            title: "Drive the app",
            note: "Send the app's commands and collect the logs they cause — even across a restart — or wait for a log to show up. Disconnect an app, or connect a smart TV by its IP address, when asked.",
            example: "Use beaver: send cmdlist to the app and show me what it logged.",
            tools: ["commands_list", "commands_send", "logs_wait", "devices_disconnect", "devices_connect_tv"]),
        Capability(
            icon: "shippingbox",
            title: "Use the app's toolboxes",
            note: "See each connected app's toolboxes — storage, app, debug features, React ones — with every tool's arguments, and call a tool directly. With several apps connected, make one the default so it needn't be named each time; it stays the default when the app restarts. Deletes and kills show here as destructive. The same toolboxes are in the device popover on the toolbar.",
            example: "Use beaver: make the iPhone app the default, list its toolboxes, and read the volume key from storage.",
            tools: ["devices_set_default", "toolboxes_list", "tools_call"]),
        Capability(
            icon: "binoculars",
            title: "Watch over time",
            note: "Count matching logs for minutes or hours and notify you when they reach a count, even with Beaver in the background.",
            example: "Use beaver: watch for errors for an hour and tell me at the first one.",
            tools: ["watch_start", "watch_status", "watch_stop"]),
        Capability(
            icon: "clock.arrow.circlepath",
            title: "Sessions and files",
            note: "Read past sessions without a device, import Beaver, zapp-support or HAR files, export a session as JSON or HAR, delete sessions, and compare two: what one logged or requested that the other didn't.",
            example: "Use beaver: export this session's network requests as HAR to ~/Desktop.",
            tools: ["sessions_list", "sessions_import", "sessions_export", "sessions_delete", "sessions_compare"]),
        Capability(
            icon: "bookmark",
            title: "Bookmarks and saved filters",
            note: "See what you bookmarked, bookmark events and requests, and save or delete named filters.",
            example: "Use beaver: save a filter \"Auth warnings\" for warnings from *auth*.",
            tools: ["bookmarks_list", "bookmarks_set", "filters_list", "filters_save", "filters_delete"]),
        Capability(
            icon: "link",
            title: "Build deep links",
            note: "Deep links into the app, as the Scheme Generator builds them: fill the form for you, copy the link, or save a QR code to scan.",
            example: "Use beaver: build a myapp link to the movie screen for id 42 and show it in the Scheme Generator.",
            tools: ["scheme_build"]),
        Capability(
            icon: "info.circle",
            title: "Tell what app and device this is",
            note: "App and SDK versions, Zapp ids, screens, plugins, the device and its advertising id — each value with where it came from — and the app's config files as Zapp had them when it connected.",
            example: "Use beaver: which app version, SDK and plugins is this session running?",
            tools: ["app_info", "app_config"]),
        Capability(
            icon: "av.remote",
            title: "Drive a TV like its remote",
            note: "On a TV Beaver drives (\(RemoteDriver.names(RemoteDriver.all))): press remote keys and get the logs they cause, type into the TV's keyboard (the text is never shown or journaled), launch or close the app, look at the screen, and turn the TV off or on when you ask for it (on only from the same network, if the TV's settings allow it). Pair once — a person accepts the prompt on the TV, or types the code it shows.",
            example: "Use beaver: on the TV, open search, type \"news\" and show me the screen.",
            tools: ["remote_status", "remote_pair", "remote_press", "remote_type", "remote_app", "remote_screenshot", "remote_power", "remote_tv"]),
        Capability(
            icon: "hand.point.up.left",
            title: "Show you what it found",
            note: "Point Beaver's window at a tab, filter or row without taking focus, and leave notes here with clickable links.",
            example: "Use beaver: show me the failed requests — don't bring Beaver forward.",
            tools: ["ui_show", "journal_note"]),
    ]
}
