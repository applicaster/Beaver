//
//  Simulators.swift
//  Beaver
//
//  D106: the simulators booted on this Mac, read from its process table:
//  which one an app's connection to Beaver comes from, and where a tvOS
//  simulator's Companion service (the Apple TV remote, D104) listens.
//  Beaver runs no command for it and sends nothing to the network.
//

import Darwin
import Foundation

enum Simulators {
    struct Process: Sendable, Equatable {
        var pid: Int32
        var parent: Int32
        var name: String
    }

    /// A TCP socket of a process: its ports, and whether it listens.
    struct Socket: Sendable, Equatable {
        var local: UInt16
        var remote: UInt16 = 0
        var listening = false
    }

    /// What Beaver reads of this Mac. `live` is the real one; a test gives its own.
    struct Table: Sendable {
        var processes: @Sendable () -> [Process]
        var arguments: @Sendable (Int32) -> [String]
        var sockets: @Sendable (Int32) -> [Socket]
        /// The name and the runtime id in a device folder's `device.plist`.
        var device: @Sendable (String) -> (name: String?, runtime: String?)
    }

    struct Simulator: Sendable, Equatable {
        /// Lowercased, as a `host` is (`RemoteHost.normalize`); `xcrun simctl` takes either case.
        var udid: String
        var name: String?
        /// "com.apple.CoreSimulator.SimRuntime.tvOS-27-0".
        var runtime: String?
        /// Its `launchd_sim`: every process of the simulator descends from it.
        var launchd: Int32

        var isTV: Bool { runtime?.lowercased().contains("tvos") ?? false }
    }

    /// A booted simulator is a `launchd_sim` started with a path inside its device folder
    /// (`…/Devices/<UDID>/data/var/run/launchd_bootstrap.plist`): the folder's name is the UDID.
    static func booted(among processes: [Process], _ table: Table) -> [Simulator] {
        processes.filter { $0.name == "launchd_sim" }.compactMap { launchd in
            for argument in table.arguments(launchd.pid) {
                let parts = argument.split(separator: "/")
                guard let at = parts.lastIndex(where: { RemoteHost.simulatorUDID(String($0)) != nil }) else { continue }
                let device = table.device("/" + parts[...at].joined(separator: "/"))
                return Simulator(udid: parts[at].lowercased(), name: device.name, runtime: device.runtime, launchd: launchd.pid)
            }
            return nil
        }
    }

    /// The simulator one of whose processes holds the TCP connection from `port` to `server`: an app's socket to
    /// Beaver, seen from the app's end. Nil when no simulator's process does (a browser, a proxy, a local build).
    static func owner(ofPort port: UInt16, connectedTo server: UInt16, in table: Table = .live) -> Simulator? {
        let processes = table.processes()
        let simulators = booted(among: processes, table)
        guard !simulators.isEmpty else { return nil }
        let parents = Dictionary(processes.map { ($0.pid, $0.parent) }, uniquingKeysWith: { first, _ in first })
        for process in processes {
            guard let simulator = simulator(of: process.pid, parents, simulators),
                  table.sockets(process.pid).contains(where: { !$0.listening && $0.local == port && $0.remote == server })
            else { continue }
            return simulator
        }
        return nil
    }

    /// Where a session's remote answers: the UDID of the tvOS simulator its app runs in, else the address it connects
    /// from. `peer` and `port` are the connection's other end, `server` the port Beaver listens on.
    static func host(ofPeer peer: String, port: UInt16?, server: UInt16, in table: Table = .live) -> String {
        guard RemoteHost.isThisMac(peer), let port,
              let simulator = owner(ofPort: port, connectedTo: server, in: table), simulator.isTV else { return peer }
        return simulator.udid
    }

    /// The Companion service of the booted tvOS simulator `udid`: the one port its own `rapportd` listens on, at
    /// loopback. Throws `.unreachable` with what is wrong: not booted, not tvOS, not listening yet.
    static func companion(_ udid: String, in table: Table = .live) throws(TVRemoteError) -> AppleTVRemote.Service {
        func unreachable(_ reason: String) -> TVRemoteError { .unreachable(host: udid, reason: reason) }
        let processes = table.processes()
        guard let simulator = booted(among: processes, table).first(where: { $0.udid == udid }) else {
            throw unreachable("no simulator with that UDID is booted on this Mac")
        }
        guard simulator.isTV else { throw unreachable("it isn't a tvOS simulator, and only those have a TV remote") }
        let ports = Set(processes.filter { $0.parent == simulator.launchd && $0.name == "rapportd" }
            .flatMap { table.sockets($0.pid) }.filter(\.listening).map(\.local))
        guard let port = ports.first, ports.count == 1 else {
            throw unreachable(ports.isEmpty
                ? "its remote service (rapportd) isn't listening yet: wait until the simulator has booted"
                : "its remote service (rapportd) listens on \(ports.count) ports, and Beaver can't tell which is the remote's")
        }
        return AppleTVRemote.Service(port: port, model: simulator.name.map { "\($0) (tvOS simulator)" } ?? "tvOS simulator",
                                     name: simulator.name, flags: nil, address: "127.0.0.1")
    }

    /// The simulator `pid` runs in: the one whose `launchd_sim` is among its ancestors.
    private static func simulator(of pid: Int32, _ parents: [Int32: Int32], _ simulators: [Simulator]) -> Simulator? {
        var pid = pid
        // Bounded: the table is read while it changes, so a reused pid can close a loop.
        for _ in 0..<32 {
            guard let parent = parents[pid], parent > 1 else { return nil }
            if let simulator = simulators.first(where: { $0.launchd == parent }) { return simulator }
            pid = parent
        }
        return nil
    }
}

// MARK: - This Mac's process table

extension Simulators.Table {
    /// The calls `ps` and `lsof` are made of. They answer for this user's processes, which a simulator's are.
    static let live = Simulators.Table(
        processes: {
            var pids = [pid_t](repeating: 0, count: Int(proc_listallpids(nil, 0)) + 64)
            let count = proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.size))
            return pids.prefix(Int(max(0, count))).compactMap { pid in
                var info = proc_bsdinfo()
                let size = Int32(MemoryLayout<proc_bsdinfo>.size)
                guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
                let name = text(info.pbi_name)
                return Simulators.Process(pid: pid, parent: pid_t(info.pbi_ppid), name: name.isEmpty ? text(info.pbi_comm) : name)
            }
        },
        arguments: { pid in
            // KERN_PROCARGS2: argc, the executable's path, then the arguments, each ending in a zero byte.
            var name = [CTL_KERN, KERN_PROCARGS2, pid], size = 0
            guard sysctl(&name, 3, nil, &size, nil, 0) == 0, size > 4 else { return [] }
            var bytes = [UInt8](repeating: 0, count: size)
            guard sysctl(&name, 3, &bytes, &size, nil, 0) == 0, size > 4 else { return [] }
            let count = bytes.withUnsafeBytes { $0.loadUnaligned(as: Int32.self) }
            let strings = bytes[4..<size].split(separator: 0).map { String(decoding: $0, as: UTF8.self) }
            return Array(strings.dropFirst().prefix(Int(max(0, count))))
        },
        sockets: { pid in
            let size = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
            guard size > 0 else { return [] }
            let each = MemoryLayout<proc_fdinfo>.size
            var files = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(size) / each + 16)
            let got = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, &files, Int32(files.count * each))
            return files.prefix(Int(max(0, got)) / each).compactMap { file in
                guard file.proc_fdtype == PROX_FDTYPE_SOCKET else { return nil }
                var info = socket_fdinfo()
                let size = Int32(MemoryLayout<socket_fdinfo>.size)
                guard proc_pidfdinfo(pid, file.proc_fd, PROC_PIDFDSOCKETINFO, &info, size) == size,
                      info.psi.soi_kind == SOCKINFO_TCP else { return nil }
                let tcp = info.psi.soi_proto.pri_tcp
                // A port sits in the low 16 bits, in network order.
                func port(_ raw: Int32) -> UInt16 { UInt16(bigEndian: UInt16(truncatingIfNeeded: raw)) }
                return Simulators.Socket(local: port(tcp.tcpsi_ini.insi_lport), remote: port(tcp.tcpsi_ini.insi_fport),
                                         listening: tcp.tcpsi_state == TSI_S_LISTEN)
            }
        },
        device: { folder in
            let file = URL(fileURLWithPath: folder).appendingPathComponent("device.plist")
            let plist = (try? Data(contentsOf: file)).flatMap { try? PropertyListSerialization.propertyList(from: $0, format: nil) }
                as? [String: Any]
            return (plist?["name"] as? String, plist?["runtime"] as? String)
        })

    /// A fixed-size C string field (a tuple of `CChar`) as text.
    private static func text<T>(_ field: T) -> String {
        withUnsafeBytes(of: field) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
    }
}
