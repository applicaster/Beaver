//
//  StatusTools.swift
//  Beaver
//

import Foundation

enum StatusTools {
    static let all: [MCPTool] = [status, sessionsList]

    static let status: MCPTool = MCPTool(
        name: "beaver_status",
        title: "Beaver status",
        description: "Use first, and whenever you are unsure what is connected: which apps are connected (each with the deviceId to pass to device tools, and host: the address it connects from, a TV's for the remote_* tools), their live and the viewed session ids, the latest event id (a starting point for afterId), where the device should connect, why Beaver can't accept devices if it can't, recent connections that failed before becoming a device, and how long old sessions are kept.",
        kind: .read,
        inputSchema: ToolSchema.object([:])
    ) { (_: ToolArguments, ctx: ToolContext) async throws -> ToolResult in
        let host = await ctx.ui.snapshot()
        let sessions = try await ctx.store.sessions()
        var devices: [JSON] = []
        var described: [String] = []
        var lines: [String] = []
        var remoteHints: [String] = []
        // The one session device tools use, not every session with its uid.
        let defaultId = host.defaultDevice?.liveSession(in: sessions, live: await ctx.store.byRecency(host.liveSessionIds))
        for live in host.liveSessionIds {
            guard let session = sessions.first(where: { $0.id == live }) else { continue }
            let latest = try await ctx.store.latestEventId(sessionId: live)
            let isDefault = live == defaultId
            // D101: where the device connects from — its TV's address, for the remote tools.
            let peer = await ctx.device.host(of: live)
            if RemoteDriver.forPlatform(session.platform, among: ctx.remotes.drivers) != nil {
                remoteHints.append("remote_status(deviceId: \"\(live)\") to drive its TV like a remote")
            }
            devices.append([
                "host": JSON(peer),
                "id": .string(String(live)),
                "app": JSON(session.appName), "appVersion": JSON(session.appVersion),
                "model": JSON(session.deviceModel), "platform": JSON(session.platform),
                "osVersion": JSON(session.osVersion),
                "liveSessionId": JSON(live), "latestEventId": JSON(latest),
                "default": .bool(isDefault),
                "uid": JSON(session.deviceUID), "appPackage": JSON(session.appPackage),
            ])
            described.append("\(describeDevice(session)) (deviceId \"\(live)\")")
            lines.append("Device \"\(live)\": \(describeDevice(session)) — live session #\(live)"
                + (peer.map { ", from \($0)" } ?? "")
                + (latest.map { ", latest event #\($0)" } ?? ", no events yet")
                + (isDefault ? " (default)" : ""))
        }
        lines.append("Beaver \(host.beaverVersion) · WebSocket \(host.serverState)"
            + (host.deviceURLs.isEmpty ? " · this Mac has no network address a device can reach"
               : " · the device connects to \(host.deviceURLs.joined(separator: " or "))"))
        if !host.connectionProblems.isEmpty {
            lines.append("Recent connections that never became a device:")
            for problem in host.connectionProblems {
                lines.append("- \(problem.at.formatted(date: .omitted, time: .standard)) \(problem.peer): \(problem.reason)")
            }
        }
        if let viewing = host.viewingSessionId { lines.append("The user is viewing session #\(viewing).") }
        let storeBytes = try await ctx.store.databaseSize()
        let retentionDays: Int? = host.retention == .never ? nil : host.retention.rawValue
        lines.append("\(sessions.count) session(s) stored, \(storeBytes.formatted(.byteCount(style: .file))). "
            + (retentionDays.map { "Sessions older than \($0) days are deleted automatically, except imported, bookmarked and connected ones" }
               ?? "Sessions are kept until deleted")
            + " (the user sets this: Beaver → Settings… → General).")
        let notificationsSuffix: String = switch host.notifications {
        case .allowed: "."
        case .muted: " (the user muted them in Beaver)."
        case .notDetermined: " — Beaver asks the user the first time you send an attention note."
        case .denied: " — attention notes can't reach the user in the background. Turn on: \(AgentNotifications.howToEnable)."
        }
        lines.append("Agent notifications: \(host.notifications.rawValue)" + notificationsSuffix)

        var summary = switch devices.count {
        case 0: "No device is connected. \(sessions.isEmpty ? "No sessions are stored yet." : "Past sessions can still be read.")"
            + (host.connectionProblems.last.map {
                " Last failed connection at \($0.at.formatted(date: .omitted, time: .standard)): \($0.peer) \($0.reason)."
            } ?? "")
        case 1: "A device is connected: \(described[0])."
        default: "\(devices.count) devices are connected: \(described.joined(separator: "; ")). Pass deviceId to commands and storage changes."
        }
        let first = host.liveSessionIds.first
        var next: [String] = devices.isEmpty
            ? (sessions.isEmpty
                ? ["ask the user to connect the app to \(host.deviceURL ?? "Beaver") with remote assistance, then beaver_status()"]
                : ["sessions_list()", "logs_facets(sessionId: \(sessions[0].id))"])
            : devices.count == 1
                ? ["logs_facets(since: \"10m\")", "logs_query(filter: {minLevel: \"warning\"}, since: \"10m\")"]
                : ["commands_list(deviceId: \"\(first ?? 0)\")", "logs_facets(sessionId: \(first ?? 0), since: \"10m\")"]
        next += remoteHints
        // Leads: until it's fixed no device can connect, whatever else is true.
        if let problem = host.acceptProblem {
            summary = "Beaver can't accept devices: \(problem). " + summary
            next.insert(problem.contains("in use")
                ? "ask the user to quit the other app holding the port (another Beaver, the old Logger app or zapp-support's local server); Beaver re-binds by itself, then beaver_status()"
                : "ask the user to quit and reopen Beaver if this lasts (it retries by itself), then beaver_status()", at: 0)
        }
        let defaultNote: String
        if let preferred = host.defaultDevice {
            let described = try await ctx.describeDefault(preferred)
            defaultNote = " Default device: " + described + (defaultId != nil ? "." : " (not connected).")
        } else {
            defaultNote = ""
        }
        return ToolResult(
            summary: summary + defaultNote,
            body: lines.joined(separator: "\n"),
            structured: [
                "beaver": ["version": .string(host.beaverVersion), "mcpPort": JSON(host.mcpPort), "deviceId": "beaver"],
                "webSocket": [
                    "state": .string(host.serverState), "deviceURL": JSON(host.deviceURL),
                    "deviceURLs": .array(host.deviceURLs.map { .string($0) }),
                    "acceptProblem": JSON(host.acceptProblem),
                    "connectionProblems": .array(host.connectionProblems.map {
                        ["peer": .string($0.peer), "reason": .string($0.reason), "at": .string($0.at.ISO8601Format())]
                    }),
                ],
                "devices": .array(devices),
                "viewingSessionId": JSON(host.viewingSessionId),
                "sessionCount": JSON(sessions.count),
                "storeBytes": JSON(storeBytes),
                "retentionDays": JSON(retentionDays),
                "notifications": .string(host.notifications.rawValue),
            ],
            next: next,
            sessionId: host.liveSessionIds.max()
        )
    }

    static let sessionsList: MCPTool = MCPTool(
        name: "sessions_list",
        title: "List sessions",
        description: "Use when you need a session other than the live one, or to see what Beaver has stored: every session, newest first, with its app, device, and event and request counts.",
        kind: .read,
        inputSchema: ToolSchema.object([
            "limit": ToolSchema.integer("How many, newest first. Default 20, max 200."),
            "source": ToolSchema.string("Only live or only imported sessions.", oneOf: ["live", "imported", "any"]),
        ])
    ) { (args: ToolArguments, ctx: ToolContext) async throws -> ToolResult in
        let limit = try args.limit(default: 20, max: 200)
        let sourceStr = try args.string("source")
        let source: Session.Source?
        if let s = sourceStr {
            let normalized = s.lowercased()
            if normalized == "any" {
                source = nil
            } else if normalized == "live" {
                source = .live
            } else if normalized == "imported" {
                source = .imported
            } else {
                throw ToolError("source must be live, imported or any. Example: sessions_list(source: \"live\").")
            }
        } else {
            source = nil
        }
        let all = try await ctx.store.sessions().filter { source == nil || $0.source == source }
        guard !all.isEmpty else {
            return ToolResult(summary: "Beaver has no sessions yet.",
                              structured: ["sessions": []],
                              next: ["beaver_status() to see how the device connects"])
        }
        // `Session.isActive` (no endedAt) isn't enough on its own: a crash
        // can leave an old session unended even though it's no longer the
        // device's current one. Only the host's own liveSessionIds say
        // which session is actually live now.
        let host = await ctx.ui.snapshot()
        var rows: [JSON] = []
        var lines: [String] = []
        for session in all.prefix(limit) {
            let events = try await ctx.store.eventCount(sessionId: session.id, filter: .none)
            let requests = try await ctx.store.networkEntryCount(sessionId: session.id)
            let liveNow = host.liveSessionIds.contains(session.id)
            rows.append([
                "id": JSON(session.id), "source": .string(session.source.rawValue),
                "startedAt": .string(session.startedAt.ISO8601Format()),
                "endedAt": JSON(session.endedAt?.ISO8601Format()),
                "app": JSON(session.appName), "appVersion": JSON(session.appVersion),
                "device": JSON(session.deviceModel), "platform": JSON(session.platform),
                "events": JSON(events), "requests": JSON(requests),
                "liveNow": .bool(liveNow),
            ])
            lines.append("#\(session.id) \(session.source.rawValue)\(liveNow ? " (live now)" : "")"
                + " · started \(session.startedAt.ISO8601Format())"
                + " · \(describeDevice(session)) · \(events) events · \(requests) requests")
        }
        return ToolResult(
            summary: "\(all.count) session(s), newest first" + (all.count > limit ? "; showing \(limit)." : "."),
            body: lines.joined(separator: "\n"),
            structured: ["sessions": .array(rows), "total": JSON(all.count)],
            next: ["logs_facets(sessionId: \(all[0].id))"]
        )
    }

    static func describeDevice(_ s: Session) -> String {
        let app = [s.appName, s.appVersion].compactMap { $0 }.joined(separator: " ")
        let device = [s.deviceModel, [s.platform, s.osVersion].compactMap { $0 }.joined(separator: " ")]
            .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: ", ")
        switch (app.isEmpty, device.isEmpty) {
        case (true, true): return "unknown app"
        case (false, true): return app
        case (true, false): return device
        case (false, false): return "\(app) (\(device))"
        }
    }
}
