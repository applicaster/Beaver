//
//  RemoteTools.swift
//  Beaver
//
//  D101: drive a TV like its remote — keys, text, apps, a screenshot. A
//  remote belongs to a TV address, not to a session: the TV can be driven
//  while the app isn't running (design §4.1). Which kind of TV is a
//  `RemoteDriver` (D104): nothing here names a vendor.
//

import Foundation

enum RemoteTools {
    static let all: [MCPTool] = [status, pair, press, type, app, screenshot, power, tv]

    static let maxKeys = 30
    /// Keys and collected logs together. Plus the wait for a busy TV (5 s) and
    /// getting ready (10 s, `LGRemote.readyTimeout`), a call stays within 60 s (D53).
    static let maxSequenceMillis = 45_000
    /// A sequence stops once this has passed since its first key, even if its pauses fit `maxSequenceMillis`: a
    /// driver's key can take a second (D104). Task-local, so a test shortens it for its own calls only.
    @TaskLocal static var sequenceLimit: Duration = .milliseconds(maxSequenceMillis)
    /// How far past its time a sequence may run before it stops: the pauses alone add a few ms each.
    static let sequenceGrace = Duration.seconds(1)
    static let maxTextLength = 1_000
    static let maxTextBytes = 16_384
    static let maxPairMillis = 50_000

    private static let hostSchema = ToolSchema.string(
        "The TV: its name on Beaver's list (remote_status shows them), e.g. \"Living room\", or its IP address or host name, e.g. \"192.168.1.68\" (a URL or a port is stripped); a tvOS simulator on this Mac goes by its UDID. Omit it for the TV of deviceId, the default device, or the only connected one.")

    /// The kinds of TV Beaver drives, for descriptions: "LG TV".
    private static let kinds = RemoteDriver.names(RemoteDriver.all)

    private static let driverSchema = ToolSchema.string(
        "The kind of TV remote, when Beaver can't tell or guesses wrong. Default: the app's platform, else the kind the TV was paired as, else whichever kind answers.",
        oneOf: RemoteDriver.all.map(\.id))

    // MARK: remote_status

    static let status: MCPTool = MCPTool(
        name: "remote_status",
        title: "TV remote status",
        description: "Use to see whether a TV can be driven like its remote (\(kinds)): whether it answers and is paired, and once paired its model, OS version, foreground app, whether it says it is on, what the remote can do and its key names; canTurnOn says whether remote_power can turn it on; apps: true adds the installed apps' ids. Without host or deviceId it lists every candidate: connected TV apps of those kinds and the TVs on Beaver's list (saved or paired), with their names, models and whether each says it is on. It never asks the TV to pair: remote_pair does, once per TV.",
        kind: .read,
        inputSchema: ToolSchema.object([
            "apps": ToolSchema.boolean("Also list the installed apps (id, title), e.g. for remote_app's appId. Default false."),
            "driver": driverSchema,
            "host": hostSchema,
            "deviceId": ToolSchema.deviceId,
        ])
    ) { (args: ToolArguments, ctx: ToolContext) async throws -> ToolResult in
        let wantApps = try args.bool("apps") ?? false
        guard try args.string("host") != nil || args.string("deviceId") != nil else {
            return try await candidates(ctx, apps: wantApps)
        }
        var target = try await target(args, ctx, tool: "remote_status", driver: try args.string("driver"))
        let host = target.host
        var structured: [String: JSON] = ["host": .string(host), "reachable": true, "paired": true]
        if let session = target.session { structured["sessionId"] = JSON(session.id) }
        if let name = target.name { structured["name"] = .string(name) }
        var paired = await ctx.remotes.isPaired(host, driver: target.driver?.id)
        var unreachable: String?
        if paired {
            do {
                let (info, on, foreground, apps, noApps, capabilities, keys) = try await ctx.remotes.withRemote(host, driver: target.driver?.id) { remote in
                    let info = try await remote.info(), foreground = try await remote.foregroundApp()
                    // A remote that can't list its apps still has a status: the list's place says why, and what instead.
                    var apps: [RemoteApp]?, noApps: String?
                    if wantApps {
                        do {
                            apps = try await remote.apps()
                        } catch let error as TVRemoteError {
                            guard case .unsupported = error else { throw error }
                            noApps = error.localizedDescription
                        }
                    }
                    // Last: a question the TV leaves unanswered may cost the connection.
                    let on = try? await remote.isOn(by: .now.advanced(by: TVRemotes.probeTimeout))
                    return (info, on, foreground, apps, noApps,
                            RemoteCapability.allCases.filter(remote.capabilities.contains).map(\.rawValue), remote.keys.map(\.rawValue))
                }
                target.driver = RemoteDriver.known(info.driver) ?? target.driver
                await ctx.remotes.keepModel(info)
                let isSessionApp = target.session?.session.appPackage.map { $0 == foreground }
                structured.merge([
                    "model": JSON(info.model), "osVersion": JSON(info.osVersion), "foregroundApp": JSON(foreground),
                    "capabilities": .array(capabilities.map(JSON.string)), "keys": .array(keys.map(JSON.string)),
                    "driver": .string(info.driver), "power": .string(on.map { $0 ? "on" : "off" } ?? "unknown"),
                    "canTurnOn": .bool(await ctx.remotes.canTurnOn(host, driver: info.driver)),
                ]) { _, new in new }
                if let isSessionApp { structured["foregroundIsSessionApp"] = .bool(isSessionApp) }
                if let apps { structured["apps"] = .array(apps.map { ["id": .string($0.id), "title": .string($0.title)] }) }
                return ToolResult(
                    summary: "\(target.label(info)): paired, \(info.osVersion ?? "OS version unknown"); foreground app "
                        + (foreground ?? "unknown") + (isSessionApp == true ? " (the session's app)" : "")
                        + (on == false ? "; it says it is off" : "") + ".",
                    body: (["Keys: " + keys.joined(separator: " ")] + (apps ?? []).map { "\($0.id) — \($0.title)" }
                           + (noApps.map { ["Apps: \($0)"] } ?? []))
                        .joined(separator: "\n"),
                    structured: .object(structured),
                    next: [example("remote_press", host, "keys: [\"OK\"]")]
                        + (target.can(.screenshot) ? [example("remote_screenshot", host)] : [])
                        + (noApps != nil ? [] : [apps?.first.map { example("remote_app", host, "action: \"launch\", appId: \"\($0.id)\"") }
                               ?? example("remote_status", host, "apps: true") + " for the installed apps"]),
                    sessionId: target.session?.id
                )
            } catch TVRemoteError.notPaired {
                paired = false   // the TV no longer knows the key: pair again
            } catch TVRemoteError.unreachable(_, let reason) {
                unreachable = reason
            } catch TVRemoteError.noRemote(_, let driver) {
                unreachable = RemoteDriver.texts(of: driver).noRemote
            } catch {
                throw toolError(error, host: host, retry: example("remote_status", host), target: target)
            }
        } else {
            do {
                // Which kind of remote to probe: the one named, else one that answers (several: the caller says).
                target.driver = try await ctx.remotes.resolve(host, target.driver?.id)
                unreachable = await ctx.remotes.unreachableReason(host, driver: target.driver?.id)
            } catch TVRemoteError.noneAnswers(_, let drivers) {
                unreachable = TVRemoteError.noneAnswer(drivers)
            } catch TVRemoteError.refused(_, let text) {
                // No kind answers, and one's port takes a connection and closes it (`resolve`): that is why.
                unreachable = text
            } catch let error as TVRemoteError {
                throw toolError(error, host: host, retry: example("remote_status", host), target: target)
            }
        }
        if let driver = target.driver { structured["driver"] = .string(driver.id) }
        structured["paired"] = .bool(paired)
        structured["canTurnOn"] = .bool(await ctx.remotes.canTurnOn(host, driver: target.driver?.id, answering: unreachable == nil))
        // Not paired, or not reached: what asking quietly tells (D111). A Samsung in standby says so without a pairing.
        var power: TVPower?
        if let driver = target.driver { power = await ctx.remotes.power(of: host, driver: driver.id) }
        structured["power"] = .string(power == .on ? "on" : power == .off ? "off" : "unknown")
        let saysOff = power == .off ? " It says it is off." : ""
        if let unreachable {
            structured["reachable"] = false
            structured["problem"] = .string(unreachable)
        }
        if let foreign = target.foreign {
            return ToolResult(summary: foreign.text, structured: .object(structured), next: [foreign.example],
                              sessionId: target.session?.id)
        }
        if let unreachable {
            return ToolResult(
                summary: TVRemoteError.unreachable(host: host, reason: unreachable).localizedDescription + saysOff
                    + (paired ? "" : " It isn't paired yet either."),
                structured: .object(structured),
                next: [unreachableNext(unreachable, host: host, check: target.texts.check, then: example("remote_status", host))]
                    + (target.canWake ? [example("remote_power", host, "action: \"on\"") + " if it is off"] : []),
                sessionId: target.session?.id
            )
        }
        return ToolResult(
            summary: "\(target.label) answers but isn't paired.\(saysOff) Pair it once (\(target.texts.pairHow)).",
            structured: .object(structured),
            next: [example("remote_pair", host) + (target.driver?.pairing != .code
                ? " — ask the user to \(target.texts.accept)"
                : RemoteHost.simulatorUDID(host) != nil
                ? " — the simulator's screen shows a code: read it from a screenshot (`xcrun simctl io \(host) screenshot <file>`), then remote_pair again with code"
                : " — the TV shows a code; ask the user for it, then remote_pair again with code")],
            sessionId: target.session?.id
        )
    }

    /// No target: connected apps on a kind of TV Beaver drives, and paired TVs, probed in parallel. Nothing registers.
    private static func candidates(_ ctx: ToolContext, apps: Bool) async throws -> ToolResult {
        struct Row { var host: String?; var session: Session?; var driver: RemoteDriver?; var tv: SavedTV? }
        let sessions = try await ctx.store.sessions()
        var rows: [Row] = []
        for id in await ctx.ui.snapshot().liveSessionIds {
            guard let session = sessions.first(where: { $0.id == id }),
                  RemoteDriver.forPlatform(session.platform, among: ctx.remotes.drivers) != nil else { continue }
            let host = await ctx.device.host(of: id).flatMap(RemoteHost.normalize)
            let driver = try await ctx.remotes.driver(for: host ?? "", platform: session.platform, explicit: nil)
            rows.append(Row(host: host, session: session, driver: driver, tv: await ctx.remotes.tv(at: host ?? "")))
        }
        for tv in await ctx.remotes.tvs() where !rows.contains(where: { $0.host == tv.host }) {
            rows.append(Row(host: tv.host, driver: try await ctx.remotes.driver(for: tv.host, platform: nil, explicit: nil), tv: tv))
        }
        // An app whose address is this Mac's has no TV: not probed.
        let probed = await withTaskGroup(of: (String, RemoteDriver?, Bool, String?, TVPower?).self) { group in
            for row in rows {
                guard let host = row.host, row.session == nil || !RemoteHost.isThisMac(host) else { continue }
                group.addTask {
                    // Here and not above: where a platform has two kinds of remote, it may take a probe.
                    var driver = row.driver
                    if let session = row.session { driver = await ctx.remotes.driver(forSession: session.platform, at: host) }
                    let paired = await ctx.remotes.isPaired(host, driver: driver?.id)
                    let problem = await ctx.remotes.unreachableReason(host, driver: driver?.id)
                    var power: TVPower?
                    if paired, problem == nil, let driver { power = await ctx.remotes.power(of: host, driver: driver.id, keeps: false) }
                    return (host, driver, paired, problem, power)
                }
            }
            var found: [String: (driver: RemoteDriver?, paired: Bool, problem: String?, power: String?)] = [:]
            for await (host, driver, paired, problem, power) in group {
                found[host] = (driver, paired, problem, power == .on ? "on" : power == .off ? "off" : nil)
            }
            return found
        }
        guard !rows.isEmpty else {
            return ToolResult(
                summary: "No app on a kind of TV Beaver drives (\(RemoteDriver.names(ctx.remotes.drivers))) is connected and no TV is saved or paired.",
                structured: ["tvs": []],
                next: ["ask the user for the TV's IP address, then remote_pair(host: \"<its IP>\") while they are at the TV",
                       "beaver_status()"])
        }
        // TVs (probed) and the rows that aren't one (no address, this Mac): only TVs are counted.
        var tvs: [String] = [], others: [String] = [], json: [JSON] = [], next: [String] = []
        var problems: [(problem: String, host: String, check: String)] = []
        for row in rows {
            let device = row.session.map { " — \(StatusTools.describeDevice($0)) (deviceId \"\($0.id)\")" } ?? " — no app connected"
            var o: [String: JSON] = ["host": JSON(row.host)]
            if let name = row.tv?.name { o["name"] = .string(name) }
            if let model = row.tv?.model ?? row.session?.deviceModel { o["model"] = .string(AppleTVRemote.product(model)) }
            if let session = row.session { o["deviceId"] = .string(String(session.id)); o["app"] = JSON(session.appName) }
            guard let host = row.host else {
                o["note"] = "Beaver doesn't know its network address: pass host"
                json.append(.object(o))
                others.append("address unknown\(device): Beaver doesn't know its network address; pass host, e.g. "
                    + example("remote_status", "192.168.1.68"))
                next.append("ask the user for the TV's IP address, then remote_status(host: \"<its IP>\")")
                continue
            }
            guard let state = probed[host] else {
                // An app Beaver couldn't tie to its simulator (D106) still has one: say how to name it.
                let simulator = row.driver?.drivesSimulators == true
                let note = simulator ? "runs on this Mac, and Beaver can't tell in which simulator: pass the simulator's UDID as host"
                                     : "runs on this Mac: no TV remote"
                o["note"] = .string(note)
                json.append(.object(o))
                others.append("\(host)\(device): " + (simulator ? note : "runs on this Mac, no TV remote"))
                continue
            }
            o["paired"] = .bool(state.paired); o["reachable"] = .bool(state.problem == nil); o["power"] = .string(state.power ?? "unknown")
            o["canTurnOn"] = .bool(await ctx.remotes.canTurnOn(host, driver: state.driver?.id, answering: state.problem == nil))
            if let problem = state.problem {
                o["problem"] = .string(problem)
                problems.append((problem, host, RemoteDriver.texts(of: state.driver?.id ?? "").check))
            }
            json.append(.object(o))
            tvs.append((row.tv.flatMap { $0.name == nil && $0.model == nil ? nil : described($0) } ?? host) + "\(device): " + (state.problem.map { "doesn't answer (\($0))" } ?? "answers") + ", "
                + (state.paired ? "paired" : "not paired") + (state.power.map { ", \($0)" } ?? ""))
            if state.problem == nil { next.append(state.paired ? example("remote_status", host) : example("remote_pair", host)) }
        }
        // apps lists one TV's: say which.
        if apps {
            let host = rows.lazy.compactMap(\.host).first { probed[$0] != nil } ?? "<its IP>"
            next.insert("apps needs one TV: pass its host, e.g. \(example("remote_status", host, "apps: true"))", at: 0)
        }
        if let first = problems.first {
            next.append(unreachableNext(first.problem, host: first.host, check: first.check, then: "remote_status()"))
        }
        let summary = (tvs.isEmpty ? "No TV to drive" : "\(tvs.count) TV(s) to drive: " + tvs.joined(separator: "; "))
            + (others.isEmpty ? "" : (tvs.isEmpty ? ": " : "; not a TV to drive: ") + others.joined(separator: "; "))
        return ToolResult(
            summary: summary + ".",
            body: (tvs + others).joined(separator: "\n"),
            structured: ["tvs": .array(json)],
            next: next.isEmpty ? ["ask the user whether the TV is on and on this Mac's network, then remote_status()"] : Array(next.prefix(3))
        )
    }

    /// What to do about a TV that doesn't answer; Beaver's own network access first when that is why.
    /// `check`: what the driver says to check on the TV (its `Texts.check`), or nothing. A simulator (D106) is on no
    /// network: it is booted, or its UDID is wrong.
    private static func unreachableNext(_ problem: String, host: String, check: String, then call: String) -> String {
        if RemoteHost.simulatorUDID(host) != nil {
            return "boot the simulator (`xcrun simctl boot \(host)`) or check its UDID (`xcrun simctl list devices`), then \(call)"
        }
        if RemoteHost.isThisMac(host) {
            return "for a tvOS simulator pass its UDID as host (`xcrun simctl list devices booted` lists them); for a real TV, its address"
        }
        return problem.contains("Local Network")
            ? "ask the user to turn Beaver on in System Settings → Privacy & Security → Local Network (macOS keeps it off "
                + "the local network), then \(call)"
            : "ask the user whether the TV is on and on this Mac's network" + (check.isEmpty ? "" : " (\(check))") + ", then \(call)"
    }

    // MARK: remote_pair

    static let pair: MCPTool = MCPTool(
        name: "remote_pair",
        title: "Pair with a TV",
        description: "Use once per TV, before the other remote_* tools: Beaver asks the TV for its remote (\(kinds)) and keeps the TV's key in the Keychain. Most TVs show a prompt a person must accept; a TV that shows a code instead answers codeNeeded at once: ask the user for the code and call again with code. Ask the user to be at the TV. A tvOS simulator shows its code on the simulator's screen, where `xcrun simctl io <its UDID> screenshot <file>` reads it. A TV already paired answers at once. An address holds one pairing: pairing a TV as another kind (driver) replaces the first, and the result says what that loses.",
        kind: .change,
        idempotent: true,
        inputSchema: ToolSchema.object([
            "timeoutMs": ToolSchema.integer("How long the call may take, connecting and waiting for Accept included. Default and max 50000."),
            "code": ToolSchema.string("For the second call, to a TV that pairs with a code: the code it shows since the first call, as a string — an Apple TV's 4 digits (\"0427\"), a Google TV's 6 characters 0-9 and A-F (\"04A1F3\"). Never echoed back."),
            "driver": driverSchema,
            "name": ToolSchema.string("What to call the TV on Beaver's list from now on, e.g. \"Living room\"; every remote_* tool then takes it as host. Default: the name it has, or none."),
            "host": hostSchema,
            "deviceId": ToolSchema.deviceId,
        ])
    ) { (args: ToolArguments, ctx: ToolContext) async throws -> ToolResult in
        let timeout = min(maxPairMillis, max(1_000, try args.int("timeoutMs") ?? maxPairMillis))
        // A one-time secret: never in a summary, structured content or an error.
        let code = try args.string("code").flatMap(ToolContext.trimmedNonEmpty)
        let named = try args.string("driver")
        var target = try await target(args, ctx, tool: "remote_pair", driver: named)
        let host = target.host
        let name = try args.string("name").flatMap(ToolContext.trimmedNonEmpty)
        // Before anyone walks to the TV.
        if let name {
            do { try await ctx.remotes.checkName(name, for: host) } catch {
                throw ToolError("\(error.localizedDescription) Nothing was paired. Example: \(example("remote_pair", host, "name: \"Living room\"")).")
            }
        }
        // A code with no driver named finishes the pairing the remote kept for this TV started, whatever kind a stale
        // credential or the platform says: `TVRemotes.pair` picks that remote's driver first.
        let driver = code != nil && named == nil ? nil : target.driver?.id
        let old = await ctx.remotes.credentialDriver(host)
        let outcome: TVRemotes.PairOutcome
        do {
            outcome = try await ctx.remotes.pair(host, driver: driver, code: code, timeout: .milliseconds(timeout))
        } catch TVRemoteError.busy {
            throw ToolError("The TV at \(host) is busy: a pairing may already be waiting on it, or another remote sequence holds it. "
                + "Call remote_status in a moment. Example: \(example("remote_status", host)).")
        } catch TVRemoteError.unsupported(let what, let instead) where code != nil {
            // A code for a TV that pairs with a prompt: refused before anything was sent. Any other `unsupported` (a TV
            // that can't be paired at all) is `toolError`'s, which doesn't suggest pairing again.
            throw ToolError("\(TVRemoteError.unsupported(what: what, instead: instead).localizedDescription) "
                + "Example: \(example("remote_pair", host)).")
        } catch {
            throw toolError(error, host: host, retry: example("remote_pair", host), target: target)
        }
        let info: RemoteInfo, already: Bool
        switch outcome {
        case .alreadyPaired(let paired): (info, already) = (paired, true)
        case .paired(let paired): (info, already) = (paired, false)
        case .codeNeeded(let shown):
            // A simulator's screen is a file away (D106); a TV's needs a person in front of it.
            let simulator = RemoteHost.simulatorUDID(host) != nil
            let read = "`xcrun simctl io \(host) screenshot <file>`, then read the picture"
            var structured: [String: JSON] = ["outcome": "codeNeeded", "host": .string(host), "driver": .string(shown.driver),
                                              "timeoutMs": JSON(timeout)]
            var replaces = ""
            if let old, let new = RemoteDriver.known(shown.driver), old.id != new.id {
                structured["willReplace"] = .string(old.id)
                replaces = " Pairing with it will replace the TV's pairing as \(old.name) (\(old.id))\(lost(old, new)); without the code that one stays."
            }
            return ToolResult(
                // What the code looks like is the driver's to say: a person reads it out, or an agent off a picture.
                summary: "The \(shown.label) shows a code (\(RemoteDriver.texts(of: shown.driver).pairHow))" + (simulator
                    ? " on the simulator's screen, a second or two after this call. Read it from a screenshot (\(read)) or ask the user, then call remote_pair again with it."
                    : ". Ask the user for it, then call remote_pair again with it.") + replaces,
                structured: .object(structured),
                next: (simulator ? [read] : [])
                    + [example("remote_pair", host, "code: \"<the code on the TV>\", driver: \"\(shown.driver)\""
                               + (name.map { ", name: \(JSON.string($0).text)" } ?? ""))
                       + " — while the TV still shows it; it expires if the TV takes it off the screen. Send this TV nothing else "
                       + "until then: another call may end the pairing"],
                sessionId: target.session?.id
            )
        }
        // The kind that paired, which a code with no driver named may not have known beforehand.
        target.driver = RemoteDriver.known(info.driver) ?? target.driver
        if let name { target.tv = try await ctx.remotes.save(host, name: name, driver: info.driver) }
        let label = target.named(info.label)
        var structured: [String: JSON] = [
            "outcome": already ? "alreadyPaired" : "paired", "host": .string(host), "name": JSON(target.name), "model": JSON(info.model),
            "osVersion": JSON(info.osVersion), "timeoutMs": JSON(timeout), "driver": .string(info.driver)]
        var replaced = ""
        if let old, let new = RemoteDriver.known(info.driver), old.id != new.id {
            structured["replaced"] = .string(old.id)
            replaced = " This replaced the TV's pairing as \(old.name) (\(old.id))\(lost(old, new)); going back means pairing it again."
        }
        return ToolResult(
            summary: (already ? "Already paired with \(label)." : "Paired with \(label); Beaver keeps its key in the Keychain.") + replaced,
            structured: .object(structured),
            next: [example("remote_status", host) + (target.knowsForegroundApp ? " for its foreground app and keys" : " for its keys")]
                + (target.can(.screenshot) ? [example("remote_screenshot", host)] : []),
            sessionId: target.session?.id
        )
    }

    /// What a pairing that replaces another kind's ends: ", which ends …", or nothing.
    private static func lost(_ old: RemoteDriver, _ new: RemoteDriver) -> String {
        let lost = old.lost(to: new)
        return lost.isEmpty ? "" : ", and with it goes: " + lost.joined(separator: ", ")
    }

    // MARK: remote_press

    static let press: MCPTool = MCPTool(
        name: "remote_press",
        title: "Press TV remote keys",
        description: "Use to press remote keys on a TV, one after another, like its remote: move the focus, select, go back, play or pause. Beaver can't see whether the app got a key (the TV acknowledges none): check with the logs it returns (collectLogsMs) or remote_screenshot. holdMs holds one key down instead, a long press: apps open menus, seek or reorder with it. HOME and EXIT leave the app, and so does INPUT, the TV's next source: keys after it go to whatever is on screen then. Turning the TV off is remote_power, not a key. Keys: UP DOWN LEFT RIGHT OK BACK HOME MENU INFO EXIT PLAY PAUSE STOP REWIND FASTFORWARD RED GREEN YELLOW BLUE 0-9 VOLUMEUP VOLUMEDOWN MUTE CHANNELUP CHANNELDOWN INPUT (ENTER and SELECT are OK, RETURN is BACK); remote_status lists the ones a TV has. The TV must be paired once (remote_pair).",
        kind: .change,
        inputSchema: ToolSchema.object([
            "keys": ToolSchema.strings("The keys in order, e.g. [\"DOWN\", \"DOWN\", \"OK\"]; one string with spaces works too. At most 30."),
            "holdMs": ToolSchema.integer("Hold the key down this long, 500 to 5000: a long press, with exactly one key. Needs `hold` among the TV's capabilities (remote_status). An Android TV over ADB before Android 15 picks the length itself, often none, which an app may not take for a long press; the googletv kind holds the key for real."),
            "delayMs": ToolSchema.integer("Pause between keys. Default 500, 100 to 3000: keys sent back to back get lost on older TVs."),
            "collectLogsMs": ToolSchema.integer("With an app session on the TV, also collect the events logged for this long after the last key. Default 0, max 30000. The keys' pauses plus this: at most 45000."),
            "filter": ToolSchema.filter,
            "limit": ToolSchema.integer("Most events to return with collectLogsMs. Default 100, max 500."),
            "host": hostSchema,
            "deviceId": ToolSchema.deviceId,
        ], required: ["keys"])
    ) { (args: ToolArguments, ctx: ToolContext) async throws -> ToolResult in
        let names = (try args.strings("keys") ?? []).flatMap { $0.split(whereSeparator: \.isWhitespace).map(String.init) }
        guard !names.isEmpty else { throw ToolError("keys is required. Example: remote_press(keys: [\"DOWN\", \"OK\"]).") }
        guard names.count <= maxKeys else {
            throw ToolError("\(names.count) keys are too many for one call: at most \(maxKeys). Split the sequence into two calls. "
                + "Example: remote_press(keys: \(list(names.prefix(maxKeys)))).")
        }
        // Never a key (D108): a TV turned off by one name in a sequence may not come back.
        if names.contains(where: { ["POWER", "POWEROFF"].contains($0.uppercased().filter { $0 != "_" && $0 != "-" }) }) {
            // The caller's own target, by whatever named it: any other could be another TV.
            let place = try ["host", "deviceId"].compactMap { name in
                try args.string(name).flatMap(ToolContext.trimmedNonEmpty).map { "\(name): \(JSON.string($0).text), " }
            }.first ?? ""
            throw ToolError("POWER isn't one of remote_press's keys, and nothing was sent. When the user asks to turn the TV "
                + "off or on, call remote_power. Example: remote_power(\(place)action: \"off\").")
        }
        let keys = try names.map { name in
            guard let key = RemoteKey(parsing: name) else {
                throw ToolError("Unknown key \"\(name)\". Keys: \(RemoteKey.names.joined(separator: ", ")) (ENTER and SELECT are OK, "
                    + "RETURN is BACK). Example: remote_press(keys: [\"DOWN\", \"OK\"]).")
            }
            return key
        }
        let sent = keys.map(\.rawValue)
        let hold = try holdMillis(args, sent)
        // The call as it was, for the examples that repeat it.
        let call = "keys: \(list(sent))" + (hold.map { ", holdMs: \($0)" } ?? "")
        let delay = min(3_000, max(100, try args.int("delayMs") ?? 500))
        let collect = min(CommandTools.maxCollectMillis, max(0, try args.int("collectLogsMs") ?? 0))
        let millis = (keys.count - 1) * delay + collect
        guard millis <= maxSequenceMillis else {
            throw ToolError("\(keys.count) keys \(delay) ms apart" + (collect > 0 ? " plus \(collect) ms of logs" : "")
                + " take \(millis) ms; one call may take at most \(maxSequenceMillis). Split the sequence into two calls, "
                + "or shorten delayMs or collectLogsMs. Example: remote_press(keys: \(list(sent.prefix(keys.count / 2))), delayMs: \(delay)).")
        }
        let limit = try args.limit(default: 100, max: 500)
        let target = try await target(args, ctx, tool: "remote_press", rest: call)
        let host = target.host
        // The whole sequence or none of it: a key this kind of remote lacks is refused before the first goes out.
        if let driver = target.driver, case let missing = keys.filter({ !driver.keys.contains($0) }), !missing.isEmpty {
            let kept = sent.filter { name in !missing.contains { $0.rawValue == name } }
            throw ToolError("The remote of the \(driver.name) at \(host) has no "
                + missing.map(\.rawValue).joined(separator: ", ") + " key. Its keys: "
                + driver.keys.map(\.rawValue).joined(separator: ", ") + ". Nothing was sent. "
                + "Example: \(example("remote_press", host, "keys: \(list(kept.isEmpty ? ["OK"] : kept))")).")
        }
        var filter = ResolvedFilter(filter: .none, notes: [])
        if let session = target.session, collect > 0 { filter = try await ctx.resolveFilter(args, sessionId: session.id) }

        // All keys inside one hold of the TV: a click in Beaver can't land between them.
        let before: Int64?, held: LongPress?
        // The logs to collect come out of the keys' time; getting ready has its own budget (`withRemote`).
        let stopAfter = sequenceLimit - .milliseconds(collect)
        do {
            (before, held) = try await ctx.remotes.withRemote(host, driver: target.driver?.id) { remote in
                // Read once the TV is held, right before the first key: earlier events weren't caused by the keys.
                let before = try await latestEventId(target, ctx)
                if let hold {
                    do { return (before, try await remote.longPress(keys[0], for: .milliseconds(hold))) } catch {
                        throw PressFailed(sent: 0, error: error)
                    }
                }
                var first: ContinuousClock.Instant?
                for (i, key) in keys.enumerated() {
                    do {
                        if i > 0 { try await Task.sleep(for: .milliseconds(delay)) }
                        if let first, first.duration(to: .now) > stopAfter + sequenceGrace {
                            throw SequenceTooLong(limit: stopAfter)
                        }
                        try await remote.press(key)
                        first = first ?? .now
                    } catch {
                        throw PressFailed(sent: i, error: error)
                    }
                }
                return (before, nil)
            }
        } catch let failure as PressFailed where failure.sent > 0 || isUnconfirmed(failure.error) {
            let rest = Array(sent[failure.sent...])
            let why = (failure.error as? LocalizedError)?.errorDescription ?? failure.error.localizedDescription
            let unconfirmed = isUnconfirmed(failure.error)
            throw ToolError((failure.sent > 0 ? "Sent \(sent[..<failure.sent].joined(separator: ", ")); " : "")
                + rest[0] + (unconfirmed ? " may not have arrived" : " wasn't sent")
                // After a key that may have gone through, the ones behind it certainly didn't.
                + (rest.count > 1 ? (unconfirmed ? "; the \(rest.count - 1) key(s) after it weren't sent"
                                                 : ", nor the \(rest.count - 1) key(s) after it") : "") + ": \(why) "
                + (failure.sent > 0 ? "Don't repeat the keys that went. " : "") + "Example: "
                // The rest starts with a key that may have gone through: look before pressing anything.
                + (unconfirmed ? check(target)
                    : (target.can(.screenshot) ? "\(example("remote_screenshot", host)) to see where it got to, then " : "")
                        + example("remote_press", host, "keys: \(list(rest))")) + ".")
        } catch {
            throw toolError((error as? PressFailed)?.error ?? error, host: host,
                            retry: example("remote_press", host, call), lead: "Nothing was sent: ", target: target)
        }

        var structured: [String: JSON] = ["sent": .array(sent.map(JSON.string)), "host": .string(host), "delayMs": JSON(delay)]
        var summary: String
        switch held {
        case .held(let time)?:
            let millis = min(hold ?? 0, Int(time / .milliseconds(1)))
            summary = "Held \(sent[0]) for \(millis) ms on \(target.label)"
            structured["heldMs"] = JSON(millis)
        case .timedByTV(let system)?:
            summary = "Sent a long press of \(sent[0]) to \(target.label). The TV picked its length, not holdMs: it runs \(system), "
                + "and only Android 15 and newer take a time. Android 12 and older let go of the key at once, so an app that times the "
                + "press itself (a launcher) may not see a long press at all; the \(GoogleTVRemote.id) kind of remote, on a TV that has it, holds "
                + "the key for real"
            structured["timedByTV"] = .string(system)
        case nil: summary = "Sent \(sent.joined(separator: ", ")) to \(target.label)"
        }
        var body = ""
        var next = target.can(.screenshot)
            ? [example("remote_screenshot", host) + " to see whether they landed: the TV acknowledges no key"] : []
        var sessionId = target.session?.id
        if let session = target.session, let before {
            structured["sessionId"] = JSON(session.id)
            structured["afterId"] = JSON(before)
            if collect > 0 {
                let w = try await ctx.waitForEvents(from: session, afterId: before, filter: filter.filter, limit: limit,
                                                    timeout: .milliseconds(collect), untilFirst: false)
                let resolved = filter.notes.isEmpty ? "" : " Resolved: " + filter.notes.joined(separator: "; ") + "."
                summary += "; \(w.total) event(s) logged in \(collect) ms (\(ToolText.describe(filter.filter))).\(resolved)"
                    + (w.followText.isEmpty ? "" : " " + w.followText)
                body = w.events.map(ToolText.eventLine).joined(separator: "\n")
                structured.merge([
                    "sessionId": JSON(w.sessionId), "collectLogsMs": JSON(collect), "total": JSON(w.total),
                    "hasMore": .bool(w.total > w.events.count),
                    "events": .array(w.events.map { ["id": JSON($0.id), "line": .string(ToolText.eventLine($0))] }),
                    "resolved": .array(filter.notes.map(JSON.string)),
                ]) { _, new in new }
                structured.merge(w.followFields) { current, _ in current }
                sessionId = w.sessionId
            }
            next.insert("logs_wait(sessionId: \(sessionId ?? session.id), afterId: \(before), timeoutMs: 15000) for what the app logs", at: 0)
        } else if collect > 0 {
            summary += "; no app session comes from this TV, so no logs were collected"
        }
        return ToolResult(summary: summary + (summary.hasSuffix(".") ? "" : "."), body: body, structured: .object(structured),
                          next: next, sessionId: sessionId)
    }

    /// `holdMs`, refused before anything is sent when it can't be a long press of one key.
    private static func holdMillis(_ args: ToolArguments, _ keys: [String]) throws -> Int? {
        guard args["holdMs"] != nil else { return nil }
        let example = "Nothing was sent. Example: remote_press(keys: [\"\(keys[0])\"], holdMs: 1000)."
        guard let millis = try? args.int("holdMs"), (500...5_000).contains(millis) else {
            throw ToolError("holdMs is how long to hold the key: a whole number from 500 to 5000. \(example)")
        }
        guard keys.count == 1 else {
            throw ToolError("holdMs holds exactly one key, and this call has \(keys.count). Send the others in calls of their own. \(example)")
        }
        return millis
    }

    /// A key that didn't go out, after `sent` that did.
    private struct PressFailed: Error {
        let sent: Int
        let error: any Error
    }

    /// The keys ran past their time since the first one (`sequenceLimit` less the logs to collect): the rest isn't
    /// sent, so the call stays within 60 s.
    private struct SequenceTooLong: LocalizedError {
        let limit: Duration
        var errorDescription: String? {
            "the keys had run past \(Int(limit / .milliseconds(1))) ms since the first one, "
                + "the most one call has for them besides collecting logs."
        }
    }

    // MARK: remote_type

    static let type: MCPTool = MCPTool(
        name: "remote_type",
        title: "Type on a TV",
        description: "Use to type into the field the TV's on-screen keyboard is open for (focus a text field first, e.g. with remote_press): a search, a sign-in. The text never shows up in results or in Beaver's Agent panel, so a test password stays out of them. replace: true replaces what the field holds (text \"\" clears it; on Android it clears up to 200 characters); submit: true then presses the keyboard's Enter. Text reaches the field only while the TV's own keyboard is open; with no field focused the TV takes the text silently, so success means sent, not typed: check with remote_screenshot. A Google TV can say what its field holds: confirmedByTV. The text crosses the local network unencrypted on an Android TV or Fire TV, and on an LG TV that only offers plain ws.",
        kind: .change,
        inputSchema: ToolSchema.object([
            "text": ToolSchema.string("What to type, at most 1000 characters (16 KB). Never echoed back."),
            "replace": ToolSchema.boolean("Replace the field's content instead of adding to it. Default false."),
            "submit": ToolSchema.boolean("Then press the on-screen keyboard's Enter. Default false."),
            "host": hostSchema,
            "deviceId": ToolSchema.deviceId,
        ], required: ["text"])
    ) { (args: ToolArguments, ctx: ToolContext) async throws -> ToolResult in
        // The text itself never goes into an error, a summary or structured content.
        guard let text = try args.string("text") else {
            throw ToolError("text is required. Example: remote_type(text: \"news\", submit: true).")
        }
        // A TV's words that echo the text are the driver's to keep out of its errors: here they would shred Beaver's own.
        let replace = try args.bool("replace") ?? false
        let submit = try args.bool("submit") ?? false
        guard !text.isEmpty || replace else {
            throw ToolError("text is empty, so there is nothing to type. To clear the field, pass replace: true. "
                + "Example: remote_type(text: \"\", replace: true).")
        }
        guard text.count <= maxTextLength else {
            throw ToolError("text has \(text.count) characters; one call types at most \(maxTextLength). Split it into several calls. "
                + "Example: remote_type(text: \"<the first \(maxTextLength) characters>\").")
        }
        // One character can be megabytes of combining marks.
        guard text.utf8.count <= maxTextBytes else {
            throw ToolError("text has \(text.utf8.count) bytes of UTF-8; one call types at most \(maxTextBytes). Split it into several calls. "
                + "Example: remote_type(text: \"<the first part>\").")
        }
        let target = try await target(args, ctx, tool: "remote_type", rest: "text: \"…\"")
        let host = target.host
        if submit, let driver = target.driver, !driver.hasEnter {
            throw toolError(TVRemoteError.unsupported(
                what: "The remote keyboard of this kind of TV (\(driver.name)) has no Enter key",
                instead: "Type without submit, then move to the on-screen keyboard's Done key with remote_press and press OK"),
                host: host, retry: example("remote_type", host, "text: \"…\""), lead: "Nothing was typed: ", target: target)
        }
        let before: Int64?, confirmed: Bool?
        do {
            (before, confirmed) = try await ctx.remotes.withRemote(host, driver: target.driver?.id) { remote in
                // Read once the TV is held, right before the text: earlier events weren't caused by it.
                let before = try await latestEventId(target, ctx)
                let confirmed = try await remote.type(text, replace: replace)
                guard submit else { return (before, confirmed) }
                do { try await remote.enter() } catch { throw EnterFailed(error: error) }
                return (before, confirmed)
            }
        } catch let failure as EnterFailed {
            let error = failure.error, unconfirmed = isUnconfirmed(error)
            let why = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            throw ToolError("Sent \(text.count) character(s) to \(target.label), "
                + (unconfirmed ? "and Enter may not have been pressed" : "but Enter wasn't pressed") + ": \(why) Don't type it again. "
                // With no screenshot to look at first, OK could be a second Enter.
                + "Example: " + (unconfirmed && !target.can(.screenshot) ? check(target)
                    : (target.can(.screenshot) ? "\(example("remote_screenshot", host)) to see the field, then " : "")
                        + example("remote_press", host, "keys: [\"OK\"]")) + ".")
        } catch {
            throw toolError(error, host: host, retry: example("remote_type", host, "text: \"…\""), lead: "Nothing was typed: ",
                            target: target)
        }
        var structured: [String: JSON] = ["length": JSON(text.count), "replace": .bool(replace), "submit": .bool(submit),
                                          "host": .string(host)]
        var next = target.can(.screenshot) ? [example("remote_screenshot", host)
            + " to check the field: this means sent, not typed (with no field focused the TV takes the text silently)"] : []
        if let confirmed {
            structured["confirmedByTV"] = .bool(confirmed)
            if !confirmed { next.append("ask the user what the field shows before sending the text again") }
        }
        if let session = target.session, let before {
            structured["sessionId"] = JSON(session.id)
            structured["afterId"] = JSON(before)
            next.append("logs_wait(sessionId: \(session.id), afterId: \(before), timeoutMs: 15000) for what the app logs")
        }
        return ToolResult(
            summary: (confirmed == false ? "Sent \(text.count) character(s) to " : "Typed \(text.count) character(s) on ") + target.label
                + (replace ? ", replacing the field" : "") + (submit ? ", then pressed the keyboard's Enter" : "") + "."
                + (confirmed == false ? " The TV didn't confirm that the field took it: another remote connected to the same TV (a "
                    + "phone) can hold its keyboard." : ""),
            structured: .object(structured),
            next: next,
            sessionId: target.session?.id
        )
    }

    private struct EnterFailed: Error { let error: any Error }

    // MARK: remote_app

    static let app: MCPTool = MCPTool(
        name: "remote_app",
        title: "Launch or close a TV app",
        description: "Use to launch or close an app on the TV, e.g. to restart the app under test (close, then launch). appId defaults to the app of the session on that TV; with only host, remote_status(host: …, apps: true) lists the ids. Success is the TV's word for having taken the request; a Google TV gives none, so Beaver watches it for a few seconds and confirmed says whether the app came to the front. Closing the session's app ends its session (not an error); after a launch, beaver_status() shows the new one once the app connects.",
        kind: .change,
        inputSchema: ToolSchema.object([
            "action": ToolSchema.string("What to do.", oneOf: ["launch", "close"]),
            "appId": ToolSchema.string("The TV app's id, e.g. \"com.example.app\"; on a Google TV (googletv) rather a link the app handles, e.g. \"myapp://open\". Default: the app of the session on that TV (its appPackage)."),
            "host": hostSchema,
            "deviceId": ToolSchema.deviceId,
        ], required: ["action"])
    ) { (args: ToolArguments, ctx: ToolContext) async throws -> ToolResult in
        guard let action = try args.string("action").flatMap(ToolContext.trimmedNonEmpty)?.lowercased(),
              action == "launch" || action == "close" else {
            throw ToolError("action must be launch or close. Example: remote_app(action: \"launch\", appId: \"com.example.app\").")
        }
        let target = try await target(args, ctx, tool: "remote_app", rest: "action: \"\(action)\"")
        let host = target.host
        let sessionApp = target.session?.session.appPackage
        guard let appId = try args.string("appId").flatMap(ToolContext.trimmedNonEmpty) ?? sessionApp else {
            throw ToolError("No appId, and no app session comes from the TV at \(host) to take it from. "
                + "remote_status lists the installed apps' ids. Example: \(example("remote_status", host, "apps: true")).")
        }
        let seen: LaunchSeen?
        do {
            seen = try await ctx.remotes.withRemote(host, driver: target.driver?.id) { remote in
                if action == "launch" { return try await remote.launch(appId) }
                try await remote.close(appId)
                return nil
            }
        } catch {
            throw toolError(error, host: host, retry: example("remote_app", host, "action: \"\(action)\", appId: \"\(appId)\""),
                            target: target, check: target.knowsForegroundApp
                                ? example("remote_status", host) + " — its foregroundApp says whether \(appId) is in front"
                                : "beaver_status() for the app's session")
        }
        var structured: [String: JSON] = ["action": .string(action), "appId": .string(appId), "host": .string(host)]
        var ends = false
        if let session = target.session, appId == sessionApp {
            // Like commands_send: the Agent panel notes the app dropping, and where it came back.
            await ctx.watchForDisconnect(after: "remote_app \(action) \(appId)", sessionId: session.id)
            structured["sessionId"] = JSON(session.id)
            ends = action == "close"
        }
        structured["sessionEnds"] = .bool(ends)
        if let seen {
            structured["confirmed"] = .bool(seen.confirmed)
            structured["foreground"] = JSON(seen.foreground)
            if !seen.confirmed {
                let front = seen.foreground.map { $0 + (seen.changed ? " came to the front instead" : " is still in front") }
                    ?? "the TV names no app in front"
                return ToolResult(
                    summary: "Sent the launch of \(appId) to \(target.label), but \(front). \(seen.hint).",
                    structured: .object(structured),
                    next: [example("remote_app", host, "action: \"launch\", appId: \"<a link the app handles>\""),
                           example("remote_status", host) + " for what is in front now"],
                    sessionId: target.session?.id
                )
            }
        }
        let summary = action == "launch"
            ? (seen.map { $0.changed } == false
                ? "Sent the launch of \(appId) to \(target.label): it is in front, and may have been already (Beaver saw no change)."
                : "Launched \(appId) on \(target.label)" + (seen?.foreground.map { ": \($0) is in front." } ?? "."))
            : "Closed \(appId) on \(target.label)" + (target.session.map { ends ? "; its session #\($0.id) ends." : "." } ?? ".")
        return ToolResult(
            summary: summary,
            structured: .object(structured),
            next: action == "launch"
                // The TV's answer isn't proof the app is on screen: an id that never came to the front still succeeded.
                ? (target.knowsForegroundApp && seen == nil ? [example("remote_status", host) + " — its foregroundApp says whether \(appId) "
                       + "came to the front; the TV's answer only says it took the request"] : [])
                   + (target.can(.screenshot) ? [example("remote_screenshot", host)] : [])
                   + ["beaver_status() in a few seconds for its new session, once the app connects"]
                : [example("remote_app", host, "action: \"launch\", appId: \"\(appId)\"") + " to start it again", "beaver_status()"],
            sessionId: target.session?.id
        )
    }

    // MARK: remote_screenshot

    static let screenshot: MCPTool = MCPTool(
        name: "remote_screenshot",
        title: "TV screenshot",
        description: "Use to see what the TV shows: after remote_press or remote_type, or to read a screen the logs don't describe. Returns the picture as an image and saves it in Beaver's caches folder (the newest 20 are kept). Protected video may come out black.",
        kind: .read,
        inputSchema: ToolSchema.object([
            "host": hostSchema,
            "deviceId": ToolSchema.deviceId,
        ])
    ) { (args: ToolArguments, ctx: ToolContext) async throws -> ToolResult in
        let target = try await target(args, ctx, tool: "remote_screenshot")
        let host = target.host
        let image: RemoteImage
        do {
            image = try await ctx.remotes.withRemote(host, driver: target.driver?.id) { try await $0.screenshot() }
        } catch {
            throw toolError(error, host: host, retry: example("remote_screenshot", host), target: target)
        }
        var structured: [String: JSON] = ["mimeType": .string(image.mimeType), "bytes": JSON(image.data.count),
                                          "width": JSON(image.width), "height": JSON(image.height), "host": .string(host)]
        let saved: String
        do {
            let url = try await ctx.remotes.saveScreenshot(image, host: host, at: ctx.now())
            structured["path"] = .string(url.path)
            saved = "saved to \(url.path)."
        } catch {
            // The picture is still worth having: only the copy on disk is missing.
            saved = "not saved to a file, so this result is the only copy: \(error.localizedDescription)"
        }
        return ToolResult(
            summary: "Screenshot of \(target.label): \(image.width)×\(image.height), \(saved)",
            structured: .object(structured),
            next: [example("remote_press", host, "keys: [\"OK\"]") + " to act on what it shows"],
            sessionId: target.session?.id,
            images: [ToolImage(data: image.data, mimeType: image.mimeType)]
        )
    }

    // MARK: remote_power

    static let power: MCPTool = MCPTool(
        name: "remote_power",
        title: "Turn a TV off or on",
        description: "Use action \"off\" only when the user asks to turn a TV off. The app's session on that TV ends. The TV confirms nothing, so success means sent; a TV that says it is off already is sent nothing, and neither is one told less than 20 s ago (outcome toldJustNow): a second command could turn it back on. The result says whether Beaver can turn it on again. Action \"on\" turns a TV on, when it is on this Mac's network and its settings allow it (remote_status: canTurnOn), and waits up to 30 s for it to say so: outcome on, alreadyOn (nothing sent), sent (this TV can't be asked) or noAnswerYet (not on yet; the summary says what to check).",
        kind: .destructive,
        inputSchema: ToolSchema.object([
            "action": ToolSchema.string("What to do.", oneOf: ["off", "on"]),
            "host": hostSchema,
            "deviceId": ToolSchema.deviceId,
        ], required: ["action"])
    ) { (args: ToolArguments, ctx: ToolContext) async throws -> ToolResult in
        let action = try args.string("action").flatMap(ToolContext.trimmedNonEmpty)?.lowercased()
        guard action == "off" || action == "on" else {
            throw ToolError("action must be \"off\" or \"on\". Example: \(example("remote_power", "192.168.1.68", "action: \"off\"")).")
        }
        if action == "on" { return try await powerOn(args, ctx) }
        let target = try await target(args, ctx, tool: "remote_power", rest: "action: \"off\"")
        let host = target.host
        let outcome: TVRemotes.PowerOff
        do {
            outcome = try await ctx.remotes.powerOff(host, driver: target.driver?.id)
        } catch {
            throw toolError(error, host: host, retry: example("remote_power", host, "action: \"off\""),
                            lead: "The TV wasn't turned off: ", target: target)
        }
        let canTurnOn = await ctx.remotes.canTurnOn(host, driver: target.driver?.id), turnOn = example("remote_power", host, "action: \"on\"")
        let on = (target.driver?.drivesItsScreen == true ? "The TV it is plugged into may turn off with it. " : "")
            + (canTurnOn ? "\(turnOn) can turn it back on, if the TV allows it."
                         : "Beaver can't turn it back on: someone presses its remote.")
        let ends = target.session == nil ? "" : " The app's session on it ends."
        var structured: [String: JSON] = ["action": "off", "host": .string(host), "canTurnOn": .bool(canTurnOn),
                                          "sessionEnds": .bool(outcome != .alreadyOff && target.session != nil)]
        let summary: String
        switch outcome {
        case .sent:
            structured["outcome"] = "sent"
            summary = "Told \(target.label) to turn off (sent; a TV confirms nothing).\(ends) \(on)"
        case .alreadyOff:
            structured["outcome"] = "alreadyOff"
            summary = "\(target.label) says it is off already, so nothing was sent. \(on)"
        case .toldJustNow(let ago):
            structured["outcome"] = "toldJustNow"
            structured["secondsAgo"] = JSON(Int(ago / .seconds(1)))
            summary = "\(target.label) was told to turn off \(Int(ago / .seconds(1))) s ago, so nothing more was sent: a second command "
                + "could turn it back on.\(ends) \(on)"
        }
        if let session = target.session {
            structured["sessionId"] = JSON(session.id)
            if outcome == .sent { await ctx.watchForDisconnect(after: "remote_power off", sessionId: session.id) }
        }
        return ToolResult(
            summary: summary,
            structured: .object(structured),
            next: [canTurnOn ? "\(turnOn) when it is needed again"
                       : "ask the user to turn the TV on with its remote when it is needed again, then \(example("remote_status", host))",
                   "beaver_status()"],
            sessionId: target.session?.id
        )
    }

    private static func powerOn(_ args: ToolArguments, _ ctx: ToolContext) async throws -> ToolResult {
        let target = try await target(args, ctx, tool: "remote_power", rest: "action: \"on\"")
        let host = target.host, status = example("remote_status", host)
        let result: TVRemotes.PowerOn
        do {
            result = try await ctx.remotes.powerOn(host, driver: target.driver?.id)
        } catch {
            throw toolError(error, host: host, retry: example("remote_power", host, "action: \"on\""),
                            lead: "The TV wasn't turned on: ", target: target)
        }
        let sent = (result.packets ? ["magicPacket"] : []) + (result.command ? ["command"] : [])
        let what = "Sent \(target.label) " + [result.packets ? "a magic packet" : nil, result.command ? "its remote's command" : nil]
            .compactMap(\.self).joined(separator: " and ")
        let screen = target.driver?.drivesItsScreen == true ? " The TV it is plugged into may turn on with it." : ""
        var structured: [String: JSON] = ["action": "on", "host": .string(host), "sent": .array(sent.map(JSON.string))]
        if let session = target.session { structured["sessionId"] = JSON(session.id) }
        let summary: String, next: [String]
        switch result.outcome {
        case .alreadyOn:
            structured["outcome"] = "alreadyOn"
            summary = "\(target.label) says it is on already, so nothing was sent."
            next = [status]
        case .on(let after):
            structured["outcome"] = "on"
            structured["afterSeconds"] = JSON(Int(after / .seconds(1)))
            summary = "\(what): it is on, after \(Int(after / .seconds(1))) s.\(screen)"
            next = [status, "devices_connect_tv or launching the app again, if you need its logs"]
        case .sent:
            structured["outcome"] = "sent"
            summary = "\(what) to turn it on; it doesn't say whether it is on.\(screen)"
            next = ["\(status) in a few seconds"]
        case .noAnswerYet(let waited):
            structured["outcome"] = "noAnswerYet"
            structured["waitedSeconds"] = JSON(Int(waited / .seconds(1)))
            summary = "\(what) to turn it on, and \(Int(waited / .seconds(1))) s later it still doesn't say it is on. "
                + "If it stays off, check \(target.texts.wakeCheck).\(screen)"
            next = ["\(status) in a few seconds", "ask the user whether the TV came on, and to check \(target.texts.wakeCheck)"]
        }
        return ToolResult(summary: summary, structured: .object(structured), next: next, sessionId: target.session?.id)
    }

    // MARK: remote_tv

    static let tv: MCPTool = MCPTool(
        name: "remote_tv",
        title: "Change the list of TVs",
        description: "Use to change Beaver's list of TVs, which the user sees in its TV Remote window and remote_status lists: save adds a TV or renames it (nothing shows on the TV; remote_pair pairs it), move gives it a new address and keeps its pairing (the TV's IP changed), forget removes it and deletes its key, so it must be paired again. Forget a TV only when the user asked to.",
        kind: .change,
        destructiveHint: true,
        inputSchema: ToolSchema.object([
            "action": ToolSchema.string("What to do.", oneOf: ["save", "move", "forget"]),
            "host": ToolSchema.string("The TV: its name on Beaver's list, or its IP address or host name (a tvOS simulator: its UDID). Never guessed from the connected app."),
            "name": ToolSchema.string("save: what to call it, e.g. \"Living room\"; one TV per name, at most 60 characters. \"\" removes the name."),
            "newHost": ToolSchema.string("move: its new IP address or host name. Not for a simulator: its UDID never changes."),
            "driver": driverSchema,
        ], required: ["action", "host"])
    ) { (args: ToolArguments, ctx: ToolContext) async throws -> ToolResult in
        let usage = "Example: \(example("remote_tv", "192.168.1.68", "action: \"save\", name: \"Living room\""))."
        guard let action = try args.string("action").flatMap(ToolContext.trimmedNonEmpty)?.lowercased(),
              ["save", "move", "forget"].contains(action) else {
            throw ToolError("action must be save, move or forget. \(usage)")
        }
        guard let text = try args.string("host").flatMap(ToolContext.trimmedNonEmpty) else {
            throw ToolError("host is required: say which TV. \(usage)")
        }
        guard let host = try await address(text, ctx) else {
            throw ToolError("host \"\(text)\" isn't a TV address, nor the name of a TV on Beaver's list. \(usage)")
        }
        let old = await ctx.remotes.tvs().first { $0.host == host }
        do {
            switch action {
            case "save":
                let tv = try await ctx.remotes.save(host, name: try args.string("name"), driver: try args.string("driver"))
                let paired = await ctx.remotes.isPaired(tv.host, driver: tv.driver)
                return listed(tv, paired: paired, summary: (old == nil ? "Added " : "Saved ") + described(tv)
                    + (paired ? "." : "; it isn't paired yet."))
            case "move":
                guard let newHost = try args.string("newHost").flatMap(ToolContext.trimmedNonEmpty) else {
                    throw ToolError("newHost is required: the TV's new address. Example: \(example("remote_tv", host, "action: \"move\", newHost: \"192.168.1.70\"")).")
                }
                let tv = try await ctx.remotes.move(host, to: newHost)
                let paired = await ctx.remotes.isPaired(tv.host, driver: tv.driver)
                return listed(tv, paired: paired, summary: "\(described(tv)) was at \(host)"
                    + (paired ? "; its pairing moved along." : "; it isn't paired yet."))
            default:
                try await ctx.remotes.forget(host)
                return ToolResult(summary: "Forgot \(old.map(described) ?? "the TV at \(host)"): off the list, its key deleted.",
                                  structured: ["host": .string(host), "outcome": "forgotten"], next: ["remote_status()"])
            }
        } catch let error as TVRemoteError {
            switch error {
            case .notOnList: throw ToolError("\(error.localizedDescription) remote_status() lists them. Example: remote_status().")
            case .busy, .noneAnswers, .severalAnswer:
                // The same call again, whole.
                let given = try ["action", "name", "newHost"].compactMap { key in try args.string(key).map { "\(key): \"\(TVText.clean($0))\"" } }
                throw toolError(error, host: host, retry: example("remote_tv", host, given.joined(separator: ", ")),
                                target: Target(host: host, session: nil))
            default: throw ToolError("\(error.localizedDescription) Nothing changed. "
                + (action == "save" ? usage : "Example: remote_status() for the TVs on the list."))
            }
        }
    }

    private static func described(_ tv: SavedTV) -> String {
        tv.name.map { "\($0) (\(tv.kind) at \(tv.host))" } ?? tv.title
    }

    private static func listed(_ tv: SavedTV, paired: Bool, summary: String) -> ToolResult {
        ToolResult(summary: summary,
                   structured: ["host": .string(tv.host), "name": JSON(tv.name), "model": JSON(tv.product), "driver": .string(tv.driver), "paired": .bool(paired)],
                   next: [paired ? example("remote_status", tv.host) : example("remote_pair", tv.host)
                       + (RemoteHost.simulatorUDID(tv.host) == nil ? " while someone is at the TV" : ": its code comes up on the simulator's screen")])
    }

    // MARK: Helpers

    /// Which TV a call means (design §4.1), and the app session on it when one is live.
    private struct Target: Sendable {
        let host: String
        let session: ResolvedSession?
        /// The kind of remote, as far as the caller, the session's platform and the key store say (D104 §3.2, rules
        /// 1–3) or, for an app's session, the kind that answers there; else nil until a probe says.
        var driver: RemoteDriver?
        /// The target came from a device whose platform is known and is no kind of TV Beaver drives (design §4.2):
        /// what to say instead of "pair it", and an example call with `host`.
        var foreign: (text: String, example: String)?
        /// What Beaver's list says of it (D105).
        var tv: SavedTV?
        /// Whether `remote_power` can turn it on though it doesn't answer (D111).
        var canWake = false
        var name: String? { tv?.name }

        /// `OLED55C1 at 192.168.1.68 (Alpha 1.0, session #12)`.
        var label: String {
            label(RemoteInfo(driver: driver?.id ?? "", host: host, model: session?.session.deviceModel ?? tv?.model, osVersion: nil))
        }

        /// The driver's words, or words that fit any TV.
        var texts: RemoteDriver.Texts { RemoteDriver.texts(of: driver?.id ?? "") }

        /// Whether a Next line that needs `capability` can work; a kind not known yet keeps it.
        func can(_ capability: RemoteCapability) -> Bool { driver?.capabilities.contains(capability) ?? true }

        var knowsForegroundApp: Bool { driver?.knowsForegroundApp ?? true }

        /// The TV as `info` names it, then the session's app.
        func label(_ info: RemoteInfo) -> String {
            named(info.label) + (session.map { s in " (" + [s.session.appName, "session #\(s.id)"].compactMap { $0 }.joined(separator: ", ") + ")" } ?? "")
        }

        /// "Living room, OLED55C1 at 192.168.1.68" once it has a name.
        func named(_ label: String) -> String { name.map { "\($0), \(label)" } ?? label }
    }

    /// `host` as given (loopback too: a TV reached through a tunnel), else the
    /// device's peer address; and which driver, with `driver` the caller's (`remote_status`, `remote_pair`).
    /// `tool` and `rest` make the example calls.
    private static func target(_ args: ToolArguments, _ ctx: ToolContext, tool: String, rest: String = "",
                               driver: String? = nil) async throws -> Target {
        var target = try await place(args, ctx, tool: tool, rest: rest)
        target.tv = await ctx.remotes.tv(at: target.host)
        do {
            target.driver = try await ctx.remotes.driver(for: target.host, platform: target.session?.session.platform,
                                                         explicit: driver)
        } catch let error as TVRemoteError {
            guard case .unknownDriver(_, let known) = error else { throw error }
            throw ToolError("\(error.localizedDescription) Example: "
                + "\(example(tool, target.host, [rest, "driver: \"\(known.first ?? "")\""].filter { !$0.isEmpty }.joined(separator: ", "))).")
        }
        target.canWake = await ctx.remotes.canTurnOn(target.host, answering: false)
        // The session's platform has several kinds of remote and none of them is stored: never the one of another kind
        // that is (DHCP moved the TVs).
        if target.driver == nil, let session = target.session {
            target.driver = await ctx.remotes.driver(forSession: session.session.platform, at: target.host)
        }
        return target
    }

    /// A name on Beaver's list (D105) before an address: `checkName` keeps the two apart.
    private static func address(_ text: String, _ ctx: ToolContext) async throws -> String? {
        await ctx.remotes.address(ofTV: text) ?? RemoteHost.normalize(text)
    }

    /// Which TV (design §4.1): its address, and the live app session on it.
    private static func place(_ args: ToolArguments, _ ctx: ToolContext, tool: String, rest: String) async throws -> Target {
        let live = await ctx.ui.snapshot().liveSessionIds
        if let text = try args.string("host").flatMap(ToolContext.trimmedNonEmpty) {
            guard let host = try await address(text, ctx) else {
                throw ToolError("host \"\(text)\" isn't a TV address, nor the name of a TV on Beaver's list. Give the TV's IP address or host name, without a port, or its name. "
                    + "Example: \(example(tool, "192.168.1.68", rest)).")
            }
            // A live app from that address: the call knows its session.
            for id in live {
                if await ctx.device.host(of: id).flatMap(RemoteHost.normalize) == host {
                    return Target(host: host, session: try await ctx.liveSession(id))
                }
            }
            return Target(host: host, session: nil)
        }
        guard !live.isEmpty else {
            let paired = await ctx.remotes.pairedHosts()
            guard let first = paired.first else {
                throw ToolError("No device is connected and no TV is paired, so Beaver doesn't know which TV you mean. "
                    + "Ask the user for the TV's IP address and pair it once, while they are at the TV. "
                    + "Example: remote_pair(host: \"192.168.1.68\").")
            }
            throw ToolError("No device is connected, so say which TV with host. Paired: \(paired.joined(separator: ", ")). "
                + "Example: \(example(tool, first, rest)).")
        }
        let (_, id) = try await ctx.requireDevice(args, doing: "drive its TV", call: "\(tool)(\(rest))", logsOnlyOK: true)
        let session = try await ctx.liveSession(id)
        let device = "\(StatusTools.describeDevice(session.session)) (device \"\(id)\")"
        guard let host = await ctx.device.host(of: id).flatMap(RemoteHost.normalize) else {
            throw ToolError("Beaver doesn't know the network address of \(device), so it can't tell which TV that is. "
                + "Pass the TV's host. Example: \(example(tool, "192.168.1.68", rest)).")
        }
        var target = Target(host: host, session: session)
        // A hint, not proof (a Vidaa build says lg_tv at first): only a known platform no driver has changes the words.
        if let platform = session.session.platform, RemoteDriver.forPlatform(platform, among: ctx.remotes.drivers) == nil {
            let paired = await ctx.remotes.pairedHosts()
            target.foreign = (
                text: "Device \"\(id)\"" + (session.session.appName.map { " (\($0))" } ?? "")
                    + " is \(platform), which has no TV remote in Beaver (it drives \(RemoteDriver.names(ctx.remotes.drivers))). "
                    + (paired.isEmpty ? "Pass the address of a TV it drives as host (pair it once with remote_pair)."
                                      : "Paired TVs: \(paired.joined(separator: ", ")); pass one as host."),
                example: example(tool, paired.first ?? "192.168.1.68", rest))
        }
        guard !RemoteHost.isThisMac(host) else {
            if let foreign = target.foreign { throw ToolError("\(foreign.text) Example: \(foreign.example).") }
            // D106: an app in a tvOS simulator gets the simulator's UDID as its host by itself. Here its connection
            // isn't held by a simulator's process (a proxy?), and Beaver doesn't guess among the booted ones.
            if RemoteDriver.forPlatform(session.session.platform, among: ctx.remotes.drivers)?.drivesSimulators == true {
                throw ToolError("\(device) runs on this Mac, and Beaver can't tell in which simulator: its connection doesn't "
                    + "come from a simulator's own process. Pass the simulator's UDID as host (`xcrun simctl list devices "
                    + "booted` lists them); for a real TV, its address. "
                    + "Example: \(example(tool, "<the simulator's UDID>", rest)).")
            }
            throw ToolError("\(device) runs on this Mac, so it has no TV remote. "
                + "For a TV, pass its address. Example: \(example(tool, "192.168.1.68", rest)).")
        }
        return target
    }

    /// The latest event id of the target's session (0 before its first event); nil without a session.
    private static func latestEventId(_ target: Target, _ ctx: ToolContext) async throws -> Int64? {
        guard let session = target.session else { return nil }
        return try await ctx.store.latestEventId(sessionId: session.id) ?? 0
    }

    /// `remote_press(host: "192.168.1.68", keys: ["OK"])`.
    private static func example(_ tool: String, _ host: String, _ rest: String = "") -> String {
        "\(tool)(host: \"\(host)\"" + (rest.isEmpty ? "" : ", \(rest)") + ")"
    }

    /// `["DOWN","OK"]`.
    private static func list<S: Sequence<String>>(_ names: S) -> String { JSON.array(names.map(JSON.string)).text }

    /// The call that shows what the TV did with something it didn't confirm.
    private static func check(_ target: Target) -> String {
        target.can(.screenshot) ? example("remote_screenshot", target.host)
            : example("remote_status", target.host) + " to see the TV still answers; the app's logs (logs_query(since: \"1m\")) "
                + "show whether it arrived"
    }

    private static func isUnconfirmed(_ error: any Error) -> Bool {
        if case .unconfirmed? = error as? TVRemoteError { true } else { false }
    }

    /// A remote's failure as what to do next, with an example call; other errors pass through.
    /// A target from a device that is no kind of TV Beaver drives is told so, instead of to pair or check that
    /// device's address. What the remote can't do (`unsupported`) is never worth a retry. What went out and wasn't
    /// confirmed isn't "nothing happened" (no `lead`), and is checked (`check`, or by looking at the TV), not repeated.
    private static func toolError(_ error: any Error, host: String, retry: String, lead: String = "",
                                  target: Target, check: String? = nil) -> any Error {
        guard let error = error as? TVRemoteError else { return error }
        if let foreign = target.foreign {
            switch error {
            case .notPaired, .noRemote, .noneAnswers, .unreachable: return ToolError("\(lead)\(foreign.text) Example: \(foreign.example).")
            default: break
            }
        }
        switch error {
        case .busy:
            return ToolError("\(lead)The TV at \(host) is busy with another remote sequence (another call, or a click in Beaver). "
                + "Call again in a moment. Example: \(retry).")
        case .notPaired, .pairingTimedOut, .pairingDeclined, .certificateChanged, .keyNotKept, .wrongCode, .noPairingWaiting:
            return ToolError("\(lead)\(error.localizedDescription) Example: \(example("remote_pair", host)).")
        case .codeMistyped(_, let driver):
            // The second call again: without a code the TV would drop this pairing and show a new one.
            return ToolError("\(lead)\(error.localizedDescription) Example: "
                + "\(example("remote_pair", host, "code: \"<the 6 characters>\", driver: \"\(driver)\"")).")
        case .unconfirmed, .mayBeDown:
            return ToolError("\(error.localizedDescription) Example: \(check ?? Self.check(target)).")
        case .unsupported:
            let status = example("remote_status", host)
            return ToolError("\(lead)\(error.localizedDescription) Example: "
                // The status call itself failing: calling it again says the same.
                + (retry == status ? "beaver_status() for the devices connected." : "\(status) for what this TV's remote can do."))
        case .severalAnswer(_, let drivers):
            // Only a pairing or a status read probes; its call again, naming the kind.
            return ToolError("\(lead)\(error.localizedDescription) Example: "
                + "\(retry.dropLast())" + ", driver: \"\(drivers.first ?? "")\")" + ".")
        default:
            let status = example("remote_status", host), on = example("remote_power", host, "action: \"on\"")
            if case .unreachable = error, target.canWake, retry != on {
                return ToolError("\(lead)\(error.localizedDescription) If it is off, Beaver can turn it on. "
                    + "Example: \(on), then \(retry).")
            }
            return ToolError("\(lead)\(error.localizedDescription) Example: \(status)\(retry == status ? "" : ", then \(retry)").")
        }
    }
}
