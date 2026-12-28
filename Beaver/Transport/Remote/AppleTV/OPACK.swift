//
//  OPACK.swift
//  Beaver
//
//  D104: Apple's binary object format, the payload of every Companion
//  frame. Ported from pyatv 0.18.0 `support/opack.py` with three changes
//  the wire notes (plans/2026-12-12-tv-remote-wire-companion.md §3) argue
//  for: integers by signed range (tvOS reads them signed, pyatv #2957), no
//  back-references written, and limits on what a TV sends.
//

import Foundation

enum OPACK {
    indirect enum Value: Hashable, Sendable {
        case null, bool(Bool), int(Int64), double(Double), string(String), data(Data), uuid(UUID), date(Date)
        case array([Value]), dictionary([Pair])

        /// Pairs in wire order: what a TV reads first may matter, and a dictionary would lose it.
        struct Pair: Hashable, Sendable {
            var key: Value
            var value: Value
        }

        /// The value under a string key, when this is a dictionary.
        subscript(key: String) -> Value? {
            guard case .dictionary(let pairs) = self else { return nil }
            return pairs.first { $0.key == .string(key) }?.value
        }

        var string: String? { if case .string(let text) = self { text } else { nil } }
        var int: Int64? { if case .int(let number) = self { number } else { nil } }
        var data: Data? { if case .data(let bytes) = self { bytes } else { nil } }
        var pairs: [Pair]? { if case .dictionary(let pairs) = self { pairs } else { nil } }
    }

    enum Failure: Error, Equatable {
        case truncated, tooDeep, tooMany, badReference, badText
        case unknownTag(UInt8)
    }

    /// Nested arrays and dictionaries a TV may send; Companion messages nest three or four deep.
    static let depthLimit = 32
    /// Values in one message, references included: a byte on the wire can be a value of 50 in memory.
    static let valueLimit = 50_000

    /// Repeats are written in full: pyatv's back-references count containers its own decoder doesn't.
    // ponytail: that a TV takes messages without back-references (pyatv always sends some) — check once on a TV.
    static func pack(_ value: Value) -> Data {
        var out = Data()
        append(value, to: &out)
        return out
    }

    /// Reads the first value; pyatv ignores bytes after it, and so does this.
    static func unpack(_ data: Data) throws(Failure) -> Value {
        var reader = Reader(bytes: [UInt8](data))
        return try reader.value(depth: 0)
    }

    // MARK: Writing

    private static func append(_ value: Value, to out: inout Data) {
        switch value {
        case .null: out.append(0x04)
        case .bool(let flag): out.append(flag ? 0x01 : 0x02)
        case .int(let number):
            if (0...39).contains(number) {
                out.append(UInt8(number + 8))
            } else {
                let width = Int8(exactly: number) != nil ? 1 : Int16(exactly: number) != nil ? 2 : Int32(exactly: number) != nil ? 4 : 8
                out.append(0x30 + UInt8(width.trailingZeroBitCount))
                appendLittleEndian(UInt64(bitPattern: number), width: width, to: &out)
            }
        case .double(let number):
            out.append(0x36)
            appendLittleEndian(number.bitPattern, width: 8, to: &out)
        case .string(let text):
            appendSized(Data(text.utf8), inline: 0x40, lengthTags: [(0x61, 1), (0x62, 2), (0x63, 3), (0x64, 4)], to: &out)
        case .data(let bytes):
            // pyatv's widths for 93/94; its own doc says 3/4 bytes. Strings that long never travel.
            // ponytail: data over 64 KB to an Apple TV — check that 0x93 means a 4-byte length.
            appendSized(bytes, inline: 0x70, lengthTags: [(0x91, 1), (0x92, 2), (0x93, 4), (0x94, 8)], to: &out)
        case .uuid(let uuid):
            out.append(0x05)
            withUnsafeBytes(of: uuid.uuid) { out.append(contentsOf: $0) }
        case .date(let date):
            out.append(0x06)
            appendLittleEndian(date.timeIntervalSinceReferenceDate.bitPattern, width: 8, to: &out)
        case .array(let items):
            out.append(0xD0 + UInt8(min(items.count, 15)))
            for item in items { append(item, to: &out) }
            if items.count >= 15 { out.append(0x03) }
        case .dictionary(let pairs):
            out.append(0xE0 + UInt8(min(pairs.count, 15)))
            for pair in pairs {
                append(pair.key, to: &out)
                append(pair.value, to: &out)
            }
            if pairs.count >= 15 { out.append(0x03) }
        }
    }

    private static func appendSized(_ bytes: Data, inline: UInt8, lengthTags: [(tag: UInt8, width: Int)], to out: inout Data) {
        if bytes.count <= 32 {
            out.append(inline + UInt8(bytes.count))
        } else {
            let (tag, width) = lengthTags.first { $0.width >= 8 || bytes.count >> (8 * $0.width) == 0 } ?? lengthTags[lengthTags.count - 1]
            out.append(tag)
            appendLittleEndian(UInt64(bytes.count), width: width, to: &out)
        }
        out.append(bytes)
    }

    private static func appendLittleEndian(_ value: UInt64, width: Int, to out: inout Data) {
        for index in 0..<width { out.append(UInt8(truncatingIfNeeded: value >> (8 * index))) }
    }

    // MARK: Reading

    private struct Reader {
        let bytes: [UInt8]
        var position = 0
        var values = 0
        /// Back-reference targets in decode order. Every literal goes in, repeats included, as Apple's encoder
        /// replaces repeats with references (pyatv skips a repeat; the two differ only for streams nobody writes).
        // ponytail: containers stay out of the table, as in pyatv's decoder; check against a TV reply that has
        // a reference after a nested dictionary (an app list with two apps of the same name).
        var table: [Value] = []

        mutating func take(_ count: UInt64) throws(Failure) -> ArraySlice<UInt8> {
            guard count <= UInt64(bytes.count - position) else { throw .truncated }
            defer { position += Int(count) }
            return bytes[position..<position + Int(count)]
        }

        mutating func littleEndian(_ width: Int) throws(Failure) -> UInt64 {
            try take(UInt64(width)).reversed().reduce(0) { $0 << 8 | UInt64($1) }
        }

        mutating func value(depth: Int) throws(Failure) -> Value {
            values += 1
            guard values <= OPACK.valueLimit else { throw .tooMany }
            let tag = try take(1).first!
            switch tag {
            case 0x01: return .bool(true)
            case 0x02: return .bool(false)
            case 0x04: return .null
            case 0x07: return .int(-1)
            case 0x08...0x2F: return .int(Int64(tag) - 8)
            case 0xA0...0xC0: return try referenced(UInt64(tag - 0xA0))
            // pyatv reads 1/2/3/4 index bytes here and writes 1/2/4/8; no TV message has that many objects.
            case 0xC1...0xC4: return try referenced(littleEndian(Int(tag - 0xC0)))
            case 0xD0...0xEF: return try collection(tag, depth: depth + 1)
            default:
                let literal = try literal(tag)
                table.append(literal)
                return literal
            }
        }

        private func referenced(_ index: UInt64) throws(Failure) -> Value {
            guard index < UInt64(table.count) else { throw .badReference }
            return table[Int(index)]
        }

        private mutating func literal(_ tag: UInt8) throws(Failure) -> Value {
            switch tag {
            case 0x05:
                let bytes = Array(try take(16))
                return .uuid(bytes.withUnsafeBufferPointer { NSUUID(uuidBytes: $0.baseAddress) as UUID })
            case 0x06:
                // ponytail: pyatv only skips these 8 bytes; Float64 seconds since 2001 is a guess to check on a TV.
                return .date(Date(timeIntervalSinceReferenceDate: Double(bitPattern: try littleEndian(8))))
            case 0x30...0x33:
                let width = 1 << Int(tag - 0x30), unused = UInt64(64 - 8 * width)
                return .int(Int64(bitPattern: try littleEndian(width) << unused) >> unused)
            case 0x35: return .double(Double(Float(bitPattern: UInt32(try littleEndian(4)))))
            case 0x36: return .double(Double(bitPattern: try littleEndian(8)))
            case 0x40...0x60: return try text(UInt64(tag - 0x40))
            case 0x61...0x64: return try text(littleEndian(Int(tag - 0x60)))
            case 0x70...0x90: return .data(Data(try take(UInt64(tag - 0x70))))
            case 0x91...0x94: return .data(Data(try take(littleEndian(1 << Int(tag - 0x91)))))
            default: throw .unknownTag(tag)
            }
        }

        private mutating func text(_ length: UInt64) throws(Failure) -> Value {
            guard let text = String(bytes: try take(length), encoding: .utf8) else { throw .badText }
            return .string(text)
        }

        /// D0–DE / E0–EE hold 0–14 items; DF / EF run to a 03.
        private mutating func collection(_ tag: UInt8, depth: Int) throws(Failure) -> Value {
            guard depth <= OPACK.depthLimit else { throw .tooDeep }
            let count = Int(tag & 0x0F), endless = count == 15
            let perItem = tag >= 0xE0 ? 2 : 1
            var items: [Value] = []
            while true {
                if endless {
                    guard position < bytes.count else { throw .truncated }
                    if bytes[position] == 0x03 { position += 1; break }
                } else if items.count == count * perItem {
                    break
                }
                items.append(try value(depth: depth))
                if endless && perItem == 2 { items.append(try value(depth: depth)) }
            }
            guard perItem == 2 else { return .array(items) }
            return .dictionary(stride(from: 0, to: items.count, by: 2).map { Value.Pair(key: items[$0], value: items[$0 + 1]) })
        }
    }
}

extension OPACK.Value: ExpressibleByStringLiteral, ExpressibleByIntegerLiteral, ExpressibleByFloatLiteral,
                       ExpressibleByBooleanLiteral, ExpressibleByArrayLiteral, ExpressibleByDictionaryLiteral {
    init(stringLiteral value: String) { self = .string(value) }
    init(integerLiteral value: Int64) { self = .int(value) }
    init(floatLiteral value: Double) { self = .double(value) }
    init(booleanLiteral value: Bool) { self = .bool(value) }
    init(arrayLiteral elements: OPACK.Value...) { self = .array(elements) }
    init(dictionaryLiteral elements: (String, OPACK.Value)...) {
        self = .dictionary(elements.map { Pair(key: .string($0.0), value: $0.1) })
    }
}
