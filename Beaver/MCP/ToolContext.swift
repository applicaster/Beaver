//
//  ToolContext.swift
//  Beaver
//

import Foundation

/// The running app as the tools see it. `AppEnvironment` conforms in the
/// app target; tests pass a fake.
public protocol AgentUI: Sendable {
    func snapshot() async -> HostSnapshot
    /// Changes what the window shows. Brings Beaver forward only when
    /// `change.reveal` (M12); otherwise nothing takes focus.
    func show(_ change: UIChange) async
    /// A command reached the device from outside the command bar; it
    /// joins the command bar's history like a typed one (design §5.6).
    func didSendCommand(_ command: String) async
    /// Hide the viewed Log feed's events up to `eventId`, like its Clear
    /// button (⌘K). Nothing is deleted.
    func clearLogView(sessionId: Int64, through eventId: Int64) async
    /// An attention note for the person (design §7.2, M28): the app decides
    /// whether a macOS notification goes out, and says why not.
    func notify(_ note: AgentNote) async -> NotifyOutcome
    /// Puts `text` on the clipboard, like a Copy button. Takes no focus.
    func copyToClipboard(_ text: String) async
    /// Sets or clears the default device (D76). Doesn't change the window.
    func setDefaultDevice(_ device: DefaultDevice?) async
}

public struct HostSnapshot: Sendable, Equatable {
    public var serverState: String
    /// One per connected device, oldest first (D73). A device's MCP
    /// `deviceId` is its live session id.
    public var liveSessionIds: [Int64]
    /// Each live app's `cmdlist` answer.
    public var commandsBySession: [Int64: [CommandHint]]
    /// Live devices that only send logs: `register` clients such as the TV bridge (D89).
    public var logsOnly: Set<Int64> = []
    /// Every address a device on the network can connect to, best first.
    public var deviceURLs: [String]
    public var deviceURL: String? { deviceURLs.first }
    /// The last connections that went wrong before they became devices.
    public var connectionProblems: [WSServer.ConnectionProblem] = []
    public var beaverVersion: String
    public var mcpPort: UInt16
    /// What the window shows (design §7.1).
    public var ui: UIState
    /// The main window is open, on screen or in the Dock.
    public var windowOpen: Bool
    /// Beaver is the active app.
    public var frontmost: Bool

    public var deviceConnected: Bool { !liveSessionIds.isEmpty }

    /// Why no device can connect now (the listener failed or is stopped);
    /// nil while Beaver accepts devices.
    public var acceptProblem: String? {
        if serverState == "stopped" { return "its WebSocket server is stopped" }
        if serverState.hasPrefix("failed: ") { return String(serverState.dropFirst("failed: ".count)) }
        return nil
    }

    /// The session the window shows.
    public var viewingSessionId: Int64? {
        get { ui.sessionId }
        set { ui.sessionId = newValue }
    }
    public var notifications: AgentNotifications.State
    /// The agents' default device (D76), if set.
    public var defaultDevice: DefaultDevice?
    /// Settings → General → Delete sessions older than (D83, D92).
    public var retention: SessionRetention

    public init(serverState: String = "listening", liveSessionIds: [Int64] = [],
                viewingSessionId: Int64? = nil, commandsBySession: [Int64: [CommandHint]] = [:],
                deviceURL: String? = "ws://192.168.1.5:9080",
                beaverVersion: String = "dev", mcpPort: UInt16 = 9081,
                ui: UIState = UIState(), windowOpen: Bool = true, frontmost: Bool = false,
                notifications: AgentNotifications.State = .allowed, defaultDevice: DefaultDevice? = nil,
                retention: SessionRetention = .default) {
        self.serverState = serverState
        self.liveSessionIds = liveSessionIds
        self.commandsBySession = commandsBySession
        self.deviceURLs = deviceURL.map { [$0] } ?? []
        self.beaverVersion = beaverVersion; self.mcpPort = mcpPort
        self.ui = ui; self.windowOpen = windowOpen; self.frontmost = frontmost
        if let viewingSessionId { self.ui.sessionId = viewingSessionId }
        self.notifications = notifications
        self.defaultDevice = defaultDevice
        self.retention = retention
    }
}

/// How tools reach the connected apps (design M15, D57, D73). The app
/// environment routes to the right connection; tests use a fake.
public protocol DeviceLink: Sendable {
    /// Sends to the device whose live session is `sessionId`. False when
    /// nothing went out: the device is gone, or only sends logs.
    @discardableResult
    func send(command: String, to sessionId: Int64) async -> Bool
    /// Closes that device's connection; its session ends. No-op once it's gone.
    func disconnect(_ sessionId: Int64) async
    /// One MCP request to the app whose live session is `sessionId` (D75).
    /// Throws `DeviceMCPError`; `.notSent` once it's gone. `onSent` runs
    /// once the request's frame is out, before the reply is returned.
    func mcp(_ method: String, params: JSON, to sessionId: Int64, timeout: Duration,
             onSent: (@Sendable () async -> Void)?) async throws -> JSON
    /// Starts reading a smart TV over the Chrome DevTools Protocol (D94) and
    /// returns its live session id; an already connected TV returns its own.
    /// Throws `TVBridgeError`.
    func connectTV(host: String, port: Int, name: String?) async throws -> Int64
    /// The network address of the device whose live session is `sessionId`
    /// (D101): its connection's peer, where its TV's remote answers. Nil once
    /// it's gone.
    func host(of sessionId: Int64) async -> String?
}

extension DeviceLink {
    func mcp(_ method: String, params: JSON, to sessionId: Int64, timeout: Duration) async throws -> JSON {
        try await mcp(method, params: params, to: sessionId, timeout: timeout, onSent: nil)
    }
}


/// Everything a tool handler gets.
public struct ToolContext: Sendable {
    public let store: LogStore
    public let ui: any AgentUI
    public let device: any DeviceLink
    /// Design M29: in memory until Beaver quits (or Agent Access is turned off).
    public let watches: Watches
    public let now: @Sendable () -> Date
    /// Zapp's CMS and config bucket for `app_info` (D79).
    public let zapp: ZappHTTP
    /// The TVs Beaver drives like their remote (D101): the instance the UI's strip shares.
    public let remotes: TVRemotes

    public init(store: LogStore, ui: any AgentUI, device: any DeviceLink, watches: Watches = Watches(),
                now: @escaping @Sendable () -> Date = { Date() }, zapp: ZappHTTP = .live,
                remotes: TVRemotes = TVRemotes(keys: MemoryRemoteKeyStore())) {
        self.store = store
        self.ui = ui
        self.device = device
        self.watches = watches
        self.now = now
        self.zapp = zapp
        self.remotes = remotes
    }
}
