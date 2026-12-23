//
//  Protobuf.swift
//  Beaver
//
//  D107: as much of protobuf as the Android TV Remote service's messages
//  need: varints, and fields with a length in front. Written and read by
//  field number, no schema: `GoogleTVWire` names the fields.
//

import Foundation

enum Protobuf {
    /// What came can't be read: past it nothing on that connection can be trusted.
    struct Malformed: Error, Equatable { let reason: String }

    static func varint(_ value: UInt64) -> Data {
        var rest = value, data = Data()
        while rest >= 0x80 {
            data.append(UInt8(rest & 0x7f) | 0x80)
            rest >>= 7
        }
        data.append(UInt8(rest))
        return data
    }

    /// The varint at the front of `bytes`, taken off it. Nil when it isn't all there yet: `bytes` is then as it was.
    static func takeVarint(_ bytes: inout Data) throws -> UInt64? {
        var value: UInt64 = 0
        for (i, byte) in bytes.prefix(10).enumerated() {
            // Ten bytes hold 70 bits: what is past 64 is dropped, as every protobuf reader does.
            value |= UInt64(byte & 0x7f) << (7 * UInt64(i))
            if byte < 0x80 {
                bytes.removeFirst(i + 1)
                return value
            }
        }
        if bytes.count >= 10 { throw Malformed(reason: "a number over 10 bytes long") }
        return nil
    }

    /// A message being written. A number of 0 is left out, as proto3 does: it is what a missing field reads as.
    struct Writer {
        private(set) var data = Data()

        mutating func number(_ field: UInt64, _ value: Int) {
            guard value != 0 else { return }
            // A negative int32 goes as 64 bits.
            data += varint(field << 3) + varint(UInt64(bitPattern: Int64(value)))
        }

        mutating func bytes(_ field: UInt64, _ value: Data) { data += varint(field << 3 | 2) + varint(UInt64(value.count)) + value }

        mutating func string(_ field: UInt64, _ value: String) { bytes(field, Data(value.utf8)) }

        mutating func message(_ field: UInt64, _ write: (inout Writer) -> Void) { bytes(field, Protobuf.message(write)) }
    }

    static func message(_ write: (inout Writer) -> Void) -> Data {
        var writer = Writer()
        write(&writer)
        return writer.data
    }

    /// A message read: its numbers and its fields with a length. 32- and 64-bit fields are skipped (no message here has
    /// one), and so is any field nobody asks for. Of a field sent twice the last counts.
    struct Message {
        private var numbers: [UInt64: UInt64] = [:]
        private var blocks: [UInt64: Data] = [:]

        init(_ data: Data) throws {
            var rest = data
            func skip(_ count: UInt64) throws -> Data {
                guard count <= UInt64(rest.count) else { throw Malformed(reason: "a field cut short") }
                defer { rest.removeFirst(Int(count)) }
                return Data(rest.prefix(Int(count)))
            }
            func number() throws -> UInt64 {
                guard let value = try takeVarint(&rest) else { throw Malformed(reason: "a number cut short") }
                return value
            }
            while !rest.isEmpty {
                let tag = try number(), field = tag >> 3
                guard field > 0 else { throw Malformed(reason: "a field without a number") }
                switch tag & 7 {
                case 0: numbers[field] = try number()
                case 1: _ = try skip(8)
                case 2: blocks[field] = try skip(try number())
                case 5: _ = try skip(4)
                default: throw Malformed(reason: "a field of an unknown kind")
                }
            }
        }

        func has(_ field: UInt64) -> Bool { blocks[field] != nil }
        /// An int32, as every number here is; 0 when it isn't there.
        func number(_ field: UInt64) -> Int { Int(Int32(truncatingIfNeeded: numbers[field] ?? 0)) }
        func bytes(_ field: UInt64) -> Data? { blocks[field] }
        func string(_ field: UInt64) -> String { String(decoding: blocks[field] ?? Data(), as: UTF8.self) }
        func message(_ field: UInt64) throws -> Message? { try blocks[field].map(Message.init) }
    }

    /// A message with its length in front: what goes over the socket.
    static func framed(_ message: Data) -> Data { varint(UInt64(message.count)) + message }

    /// Cuts what the socket brought, in pieces of any size, into messages.
    struct FrameReader {
        /// One message at most. The real ones are under a few KB.
        static let limit = 1 << 20

        private var buffer = Data()

        mutating func append(_ data: Data) { buffer += data }

        /// The next whole message; nil until more of it comes. Throws once the bytes make no sense: where the message
        /// after it starts is then unknown.
        mutating func next() throws -> Data? {
            var rest = buffer
            guard let length = try takeVarint(&rest) else { return nil }
            guard length <= UInt64(Self.limit) else { throw Malformed(reason: "a message over \(Self.limit >> 20) MiB") }
            guard rest.count >= Int(length) else { return nil }
            // Copied, so indices start at 0 and the buffer doesn't keep what was read.
            buffer = Data(rest.dropFirst(Int(length)))
            return Data(rest.prefix(Int(length)))
        }
    }
}
