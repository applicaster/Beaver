//
//  LocalNetwork.swift
//  Beaver
//
//  D111: what turning a TV on needs of this Mac's network: the TV's MAC
//  address, read from the kernel's ARP table, and the magic packet
//  (Wake-on-LAN) with the addresses it goes to. Reading sends nothing.
//

import Darwin
import Foundation

/// `live` is the real one, which only the app gets: a registry without one sends nothing, so no test's packet leaves this Mac.
public struct LocalNetwork: Sendable {
    /// The MAC address of the TV at `host`, `aa:bb:cc:dd:ee:ff`. Nil unless `host` is an IPv4 address inside one of this
    /// Mac's subnets that answered lately. Never shown, logged or journaled.
    var mac: @Sendable (_ host: String) -> String?
    /// Where a magic packet for the TV at `host` goes; empty when no subnet of this Mac's holds it.
    var wakeTargets: @Sendable (_ host: String) -> [(host: String, port: UInt16)]

    public static let live = LocalNetwork(
        mac: { host in
            guard let address = ipv4(host), subnets().contains(where: { $0.holds(address) }) else { return nil }
            return mac(of: address, inTable: arpTable())
        },
        wakeTargets: { targets(for: $0, in: subnets()) })
    /// No subnet and no neighbours.
    public static let none = LocalNetwork(mac: { _ in nil }, wakeTargets: { _ in [] })

    // MARK: - The pure parts

    /// Addresses are numbers in the host's byte order.
    struct Subnet: Equatable {
        /// This Mac's own address there.
        var address: UInt32
        var mask: UInt32
        var broadcast: UInt32 { address | ~mask }

        /// Whether another device can have `other` there.
        func holds(_ other: UInt32) -> Bool {
            other & mask == address & mask && ![address, address & mask, broadcast].contains(other)
        }
    }

    /// The broadcast address of the subnet that holds the TV, every network's (`255.255.255.255`), and the TV's own.
    static func targets(for host: String, in subnets: [Subnet]) -> [(host: String, port: UInt16)] {
        guard let address = ipv4(host), let subnet = subnets.first(where: { $0.holds(address) }) else { return [] }
        return [text(subnet.broadcast), "255.255.255.255", host].map { ($0, 9) }
    }

    /// Six bytes of a MAC address however it is written (macOS drops leading zeros); nil for anything else, and for the
    /// all-zero and broadcast ones, which are nobody's.
    static func bytes(ofMAC text: String) -> [UInt8]? {
        let parts = text.split(separator: ":", omittingEmptySubsequences: false)
        let bytes = parts.compactMap { $0.count <= 2 && $0.allSatisfy(\.isHexDigit) ? UInt8($0, radix: 16) : nil }
        guard parts.count == 6, bytes.count == 6, Set(bytes) != [0], Set(bytes) != [0xFF] else { return nil }
        return bytes
    }

    static func normalizedMAC(_ text: String) -> String? {
        bytes(ofMAC: text)?.map { String(format: "%02x", $0) }.joined(separator: ":")
    }

    /// Six `FF`, then the MAC address sixteen times.
    static func magicPacket(_ mac: String) -> Data? {
        bytes(ofMAC: mac).map { Data(repeating: 0xFF, count: 6) + Data(repeatElement($0, count: 16).joined()) }
    }

    /// The entry of `address` in what `arpTable` reads: messages of an `rt_msghdr`, the IP address (`sockaddr_in`) and the
    /// link one (`sockaddr_dl`), each padded to 4 bytes. An incomplete entry has no link address.
    static func mac(of address: UInt32, inTable table: [UInt8]) -> String? {
        var start = 0
        while start + MemoryLayout<rt_msghdr>.size + 8 <= table.count {
            let end = start + Int(table[start]) + Int(table[start + 1]) << 8
            guard end > start, end <= table.count else { return nil }
            defer { start = end }
            let ip = start + MemoryLayout<rt_msghdr>.size, link = ip + (Int(table[ip]) + 3) / 4 * 4
            guard ip + 8 <= end, table[ip + 4..<ip + 8].reduce(0, { $0 << 8 | UInt32($1) }) == address, link + 8 <= end else { continue }
            // sdl_family, sdl_nlen, sdl_alen, then sdl_data: the interface's name and the address.
            let at = link + 8 + Int(table[link + 5])
            guard table[link + 1] == UInt8(AF_LINK), table[link + 6] == 6, at + 6 <= end else { continue }
            return normalizedMAC(table[at..<at + 6].map { String($0, radix: 16) }.joined(separator: ":"))
        }
        return nil
    }

    static func ipv4(_ host: String) -> UInt32? {
        var address = in_addr()
        return inet_pton(AF_INET, host, &address) == 1 ? UInt32(bigEndian: address.s_addr) : nil
    }

    static func text(_ address: UInt32) -> String {
        [24, 16, 8, 0].map { String(address >> $0 & 0xFF) }.joined(separator: ".")
    }

    // MARK: - Reading this Mac

    private static func arpTable() -> [UInt8] {
        var mib = [CTL_NET, PF_ROUTE, 0, AF_INET, NET_RT_FLAGS, RTF_LLINFO], size = 0
        guard sysctl(&mib, UInt32(mib.count), nil, &size, nil, 0) == 0, size > 0 else { return [] }
        size += 4096   // entries that come meanwhile
        var table = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, UInt32(mib.count), &table, &size, nil, 0) == 0 else { return [] }
        return Array(table.prefix(size))
    }

    /// Of the interfaces that are up and have a broadcast address: no loopback, no VPN.
    private static func subnets() -> [Subnet] {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0 else { return [] }
        defer { freeifaddrs(list) }
        func number(_ address: UnsafeMutablePointer<sockaddr>?) -> UInt32? {
            guard let address, address.pointee.sa_family == UInt8(AF_INET) else { return nil }
            return address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { UInt32(bigEndian: $0.pointee.sin_addr.s_addr) }
        }
        return sequence(first: list, next: { $0?.pointee.ifa_next }).prefix { $0 != nil }.compactMap { entry in
            guard let entry = entry?.pointee, entry.ifa_flags & UInt32(IFF_UP) != 0, entry.ifa_flags & UInt32(IFF_BROADCAST) != 0,
                  let address = number(entry.ifa_addr), let mask = number(entry.ifa_netmask) else { return nil }
            return Subnet(address: address, mask: mask)
        }
    }

    // MARK: - Sending

    /// The magic packet for `mac` to each of `targets`, `rounds` times, 100 ms apart. Throws `cantTurnOn` when not one went out; an off TV's
    /// own address may refuse one while the broadcast goes through.
    static func wake(_ mac: String, to targets: [(host: String, port: UInt16)], for host: String, rounds: Int = 3) async throws {
        guard let packet = magicPacket(mac) else { return }
        let socket = Darwin.socket(AF_INET, SOCK_DGRAM, 0)
        defer { if socket >= 0 { close(socket) } }
        var on: Int32 = 1, sent = false, problem = socket < 0 ? errno : 0
        setsockopt(socket, SOL_SOCKET, SO_BROADCAST, &on, socklen_t(MemoryLayout<Int32>.size))
        for round in 0..<rounds where socket >= 0 {
            if round > 0 { try await Task.sleep(for: .milliseconds(100)) }
            for target in targets {
                guard let ip = ipv4(target.host) else { continue }
                var address = sockaddr_in()
                address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
                address.sin_family = sa_family_t(AF_INET)
                address.sin_port = target.port.bigEndian
                address.sin_addr.s_addr = ip.bigEndian
                let wrote = packet.withUnsafeBytes { bytes in
                    withUnsafePointer(to: &address) {
                        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                            sendto(socket, bytes.baseAddress, bytes.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                        }
                    }
                }
                if wrote == packet.count { sent = true } else if problem == 0 { problem = errno }
            }
        }
        guard sent else {
            throw TVRemoteError.cantTurnOn(host: host, why: "this Mac couldn't send the wake-up packet (\(String(cString: strerror(problem)))). "
                + "Check that Beaver is on in System Settings → Privacy & Security → Local Network, then try again")
        }
    }
}
