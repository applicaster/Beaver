//
//  RTIPayload.swift
//  Beaver
//
//  D104: Apple TV text input. The `_tiD` of `_tiStart`'s reply and of a
//  `_tiC` event is an NSKeyedArchiver binary plist, which holds `CF$UID`
//  objects that `PropertyListSerialization` can't write. So: a small
//  binary-plist writer that lays objects out exactly as Python's
//  `plistlib` does (pyatv builds its payloads with it; the tests compare
//  bytes), and a reader bounded for what a TV sends. Templates from pyatv
//  `plist_payloads/rti_text_operations.py`; wire notes §7 "Text input".
//

import Foundation

enum RTIPayload {
    indirect enum Plist: Equatable, Sendable, ExpressibleByStringLiteral {
        case string(String), int(Int), real(Double), bool(Bool), data(Data), uid(Int)
        case array([Plist]), dictionary([(String, Plist)])

        init(stringLiteral value: String) { self = .string(value) }

        subscript(key: String) -> Plist? {
            guard case .dictionary(let pairs) = self else { return nil }
            return pairs.first { $0.0 == key }?.1
        }

        static func == (lhs: Plist, rhs: Plist) -> Bool {
            switch (lhs, rhs) {
            case let (.string(a), .string(b)): a == b
            case let (.int(a), .int(b)): a == b
            case let (.real(a), .real(b)): a == b
            case let (.bool(a), .bool(b)): a == b
            case let (.data(a), .data(b)): a == b
            case let (.uid(a), .uid(b)): a == b
            case let (.array(a), .array(b)): a == b
            case let (.dictionary(a), .dictionary(b)): a.count == b.count && zip(a, b).allSatisfy { $0.0 == $1.0 && $0.1 == $1.1 }
            default: false
            }
        }
    }

    enum Failure: Error, Equatable {
        case malformed
        /// The reply names no text-input session: nothing to type into.
        case noSession
    }

    /// The session `_tiC` must name: `$top.sessionUUID`, raw 16 bytes in pyatv's fake and real-TV reports.
    static func sessionUUID(inStart reply: Data) throws -> Data {
        var session = try value(inArchive: reply, at: ["sessionUUID"])
        // ponytail: an NSUUID object is accepted too, in case a tvOS archives it that way; seen on no TV.
        if let bytes = session?["NS.uuidbytes"] { session = bytes }
        guard case .data(let bytes)? = session, bytes.count == 16 else { throw Failure.noSession }
        return bytes
    }

    /// Empties the field (`textToAssert: ""`).
    static func clear(session: Data) -> Data {
        archive([
            "$null",
            .dictionary([("$class", .uid(7)), ("targetSessionUUID", .uid(5)), ("keyboardOutput", .uid(2)), ("textToAssert", .uid(4))]),
            .dictionary([("$class", .uid(3))]),
            classInfo("TIKeyboardOutput"),
            "",
            .dictionary([("NS.uuidbytes", .data(session)), ("$class", .uid(6))]),
            classInfo("NSUUID"),
            classInfo("RTITextOperations"),
        ])
    }

    /// Types `text` at the cursor.
    static func insert(_ text: String, session: Data) -> Data {
        archive([
            "$null",
            .dictionary([("keyboardOutput", .uid(2)), ("$class", .uid(7)), ("targetSessionUUID", .uid(5))]),
            .dictionary([("insertionText", .uid(3)), ("$class", .uid(4))]),
            .string(text),
            classInfo("TIKeyboardOutput"),
            .dictionary([("NS.uuidbytes", .data(session)), ("$class", .uid(6))]),
            classInfo("NSUUID"),
            classInfo("RTITextOperations"),
        ])
    }

    /// Follows `path` from `$top`, resolving each UID in `$objects` (pyatv `keyed_archiver.read_archive_properties`);
    /// nil where the path ends.
    static func value(inArchive data: Data, at path: [String]) throws -> Plist? {
        let root = try read(data)
        guard let top = root["$top"], case .array(let objects)? = root["$objects"] else { throw Failure.malformed }
        var element = top
        for key in path {
            guard let next = element[key] else { return nil }
            element = next
            if case .uid(let index) = element {
                guard objects.indices.contains(index) else { return nil }
                element = objects[index]
            }
        }
        return element
    }

    private static func archive(_ objects: [Plist]) -> Data {
        binary(.dictionary([
            ("$version", .int(100_000)), ("$archiver", "RTIKeyedArchiver"),
            ("$top", .dictionary([("textOperations", .uid(1))])), ("$objects", .array(objects)),
        ]))
    }

    private static func classInfo(_ name: String) -> Plist {
        .dictionary([("$classname", .string(name)), ("$classes", .array([.string(name), "NSObject"]))])
    }

    // MARK: Writing, as plistlib does

    /// plistlib's object table: containers and UIDs each get their own object, numbered parent first and a
    /// dictionary's keys before its values; equal strings, ints, reals, booleans and data share one.
    static func binary(_ root: Plist) -> Data {
        var writer = Writer()
        _ = writer.add(root)
        return writer.output()
    }

    private struct Writer {
        enum Object { case scalar(Plist), array([Int]), dictionary(keys: [Int], values: [Int]) }
        enum Shared: Hashable { case string([UInt8]), int(Int), real(UInt64), bool(Bool), data(Data) }

        var objects: [Object] = []
        var shared: [Shared: Int] = [:]

        mutating func add(_ value: Plist) -> Int {
            let key: Shared
            switch value {
            case .array(let items):
                let ref = objects.count
                objects.append(.array([]))
                var refs: [Int] = []
                for item in items { refs.append(add(item)) }
                objects[ref] = .array(refs)
                return ref
            case .dictionary(let pairs):
                let ref = objects.count
                objects.append(.array([]))
                var keys: [Int] = [], values: [Int] = []
                for (name, _) in pairs { keys.append(add(.string(name))) }
                for (_, item) in pairs { values.append(add(item)) }
                objects[ref] = .dictionary(keys: keys, values: values)
                return ref
            case .uid:
                objects.append(.scalar(value))
                return objects.count - 1
            case .string(let text): key = .string(Array(text.utf8))
            case .int(let number): key = .int(number)
            case .real(let number): key = .real(number.bitPattern)
            case .bool(let flag): key = .bool(flag)
            case .data(let bytes): key = .data(bytes)
            }
            if let ref = shared[key] { return ref }
            objects.append(.scalar(value))
            shared[key] = objects.count - 1
            return objects.count - 1
        }

        func output() -> Data {
            let refSize = Self.width(objects.count)
            var out = Data("bplist00".utf8)
            var offsets: [Int] = []
            for object in objects {
                offsets.append(out.count)
                switch object {
                case .scalar(let value): Self.write(value, to: &out)
                case .array(let refs):
                    Self.writeMarker(0xA0, count: refs.count, to: &out)
                    for ref in refs { Self.appendBigEndian(UInt64(ref), width: refSize, to: &out) }
                case .dictionary(let keys, let values):
                    Self.writeMarker(0xD0, count: keys.count, to: &out)
                    for ref in keys + values { Self.appendBigEndian(UInt64(ref), width: refSize, to: &out) }
                }
            }
            let tableOffset = out.count, offsetSize = Self.width(tableOffset)
            for offset in offsets { Self.appendBigEndian(UInt64(offset), width: offsetSize, to: &out) }
            out.append(Data(count: 6))
            out.append(contentsOf: [UInt8(offsetSize), UInt8(refSize)])
            for field in [UInt64(objects.count), 0, UInt64(tableOffset)] { Self.appendBigEndian(field, width: 8, to: &out) }
            return out
        }

        private static func write(_ value: Plist, to out: inout Data) {
            switch value {
            case .string(let text):
                if text.utf8.allSatisfy({ $0 < 0x80 }) {
                    writeMarker(0x50, count: text.utf8.count, to: &out)
                    out.append(contentsOf: text.utf8)
                } else {
                    let units = Array(text.utf16)
                    writeMarker(0x60, count: units.count, to: &out)
                    for unit in units { appendBigEndian(UInt64(unit), width: 2, to: &out) }
                }
            case .int(let number): writeInt(number, to: &out)
            case .real(let number):
                out.append(0x23)
                appendBigEndian(number.bitPattern, width: 8, to: &out)
            case .bool(let flag): out.append(flag ? 0x09 : 0x08)
            case .data(let bytes):
                writeMarker(0x40, count: bytes.count, to: &out)
                out.append(bytes)
            case .uid(let index):
                let width = width(index)
                out.append(0x80 + UInt8(width - 1))
                appendBigEndian(UInt64(index), width: width, to: &out)
            case .array, .dictionary:
                preconditionFailure("containers are written by reference")
            }
        }

        private static func writeInt(_ number: Int, to out: inout Data) {
            let width = number < 0 ? 8 : width(number)
            out.append(0x10 + UInt8(width.trailingZeroBitCount))
            appendBigEndian(UInt64(bitPattern: Int64(number)), width: width, to: &out)
        }

        private static func writeMarker(_ type: UInt8, count: Int, to out: inout Data) {
            if count < 15 {
                out.append(type | UInt8(count))
            } else {
                out.append(type | 0x0F)
                writeInt(count, to: &out)
            }
        }

        /// plistlib's `_count_to_size`, also its int and UID widths.
        private static func width(_ count: Int) -> Int {
            count < 1 << 8 ? 1 : count < 1 << 16 ? 2 : count < 1 << 32 ? 4 : 8
        }

        private static func appendBigEndian(_ value: UInt64, width: Int, to out: inout Data) {
            for index in (0..<width).reversed() { out.append(UInt8(truncatingIfNeeded: value >> (8 * index))) }
        }
    }

    // MARK: Reading

    /// Every standard object type, so an unexpected one elsewhere in a TV's archive doesn't stop the read.
    static func read(_ data: Data) throws -> Plist {
        var reader = try Reader(bytes: [UInt8](data))
        return try reader.object(reader.top, depth: 0)
    }

    private struct Reader {
        static let depthLimit = 32
        /// Shared objects are read once per reference; this caps how many that makes.
        static let nodeLimit = 100_000
        /// Bytes of data and strings, counted at every reference too: each one copies them.
        static let byteLimit = 4 << 20

        let bytes: [UInt8]
        let offsetSize: Int, refSize: Int, count: Int, top: Int, tableOffset: Int
        var nodes = 0, copied = 0

        init(bytes: [UInt8]) throws {
            guard bytes.count >= 8 + 32, bytes.starts(with: Array("bplist00".utf8)) else { throw Failure.malformed }
            self.bytes = bytes
            let trailer = bytes.count - 32
            offsetSize = Int(bytes[trailer + 6])
            refSize = Int(bytes[trailer + 7])
            func field(_ at: Int) -> UInt64 { bytes[at..<at + 8].reduce(0) { $0 << 8 | UInt64($1) } }
            let (count, top, tableOffset) = (field(trailer + 8), field(trailer + 16), field(trailer + 24))
            guard (1...8).contains(offsetSize), (1...8).contains(refSize), count >= 1, top < count,
                  tableOffset >= 8, tableOffset <= UInt64(trailer),
                  count <= (UInt64(trailer) - tableOffset) / UInt64(offsetSize) else { throw Failure.malformed }
            (self.count, self.top, self.tableOffset) = (Int(count), Int(top), Int(tableOffset))
        }

        private func bigEndian(_ at: Int, _ width: Int) throws -> UInt64 {
            guard at >= 0, width <= 8, at + width <= tableOffset else { throw Failure.malformed }
            return bytes[at..<at + width].reduce(0) { $0 << 8 | UInt64($1) }
        }

        mutating func object(_ ref: Int, depth: Int) throws -> Plist {
            nodes += 1
            guard ref >= 0, ref < count, depth <= Self.depthLimit, nodes <= Self.nodeLimit else { throw Failure.malformed }
            let start = tableOffset + ref * offsetSize
            let offset = bytes[start..<start + offsetSize].reduce(0) { $0 << 8 | Int($1) }
            guard offset >= 8, offset < tableOffset else { throw Failure.malformed }
            let marker = bytes[offset], info = Int(marker & 0x0F)
            var at = offset + 1

            func length() throws -> Int {
                guard info == 0x0F else { return info }
                guard at < tableOffset, bytes[at] >> 4 == 0x1, bytes[at] & 0x0F <= 3 else { throw Failure.malformed }
                let width = 1 << Int(bytes[at] & 0x0F)
                let value = try bigEndian(at + 1, width)
                at += 1 + width
                guard value <= UInt64(tableOffset - at) else { throw Failure.malformed }
                return Int(value)
            }
            func take(_ count: Int) throws -> ArraySlice<UInt8> {
                copied += count
                guard count <= tableOffset - at, copied <= Self.byteLimit else { throw Failure.malformed }
                defer { at += count }
                return bytes[at..<at + count]
            }

            switch marker >> 4 {
            case 0x0 where marker == 0x08 || marker == 0x09: return .bool(marker == 0x09)
            case 0x1 where info <= 3:
                let width = 1 << info, raw = try bigEndian(at, width)
                return .int(width == 8 ? Int(Int64(bitPattern: raw)) : Int(raw))
            case 0x1 where info == 4:
                // How Foundation writes an unsigned number over Int64.max.
                let high = try bigEndian(at, 8), low = try bigEndian(at + 8, 8)
                return high == 0 && low <= UInt64(Int.max) ? .int(Int(low)) : .real(Double(high) * 0x1p64 + Double(low))
            case 0x2 where info == 2: return .real(Double(Float(bitPattern: UInt32(try bigEndian(at, 4)))))
            case 0x2 where info == 3, 0x3 where info == 3: return .real(Double(bitPattern: try bigEndian(at, 8)))
            case 0x4: return .data(Data(try take(try length())))
            case 0x5:
                guard let text = String(bytes: try take(try length()), encoding: .ascii) else { throw Failure.malformed }
                return .string(text)
            case 0x6:
                let units = try length()
                guard units <= (tableOffset - at) / 2,
                      let text = String(bytes: try take(2 * units), encoding: .utf16BigEndian) else { throw Failure.malformed }
                return .string(text)
            case 0x8:
                // A UID indexes `$objects`, which can't be longer than the file's object count.
                let index = try bigEndian(at, info + 1)
                guard index < UInt64(count) else { throw Failure.malformed }
                return .uid(Int(index))
            case 0xA, 0xC:
                let refs = try references(try length(), at: &at)
                var items: [Plist] = []
                for ref in refs { items.append(try object(ref, depth: depth + 1)) }
                return .array(items)
            case 0xD:
                let entries = try length()
                let refs = try references(2 * entries, at: &at)
                var pairs: [(String, Plist)] = []
                for index in 0..<entries {
                    guard case .string(let key) = try object(refs[index], depth: depth + 1) else { throw Failure.malformed }
                    pairs.append((key, try object(refs[entries + index], depth: depth + 1)))
                }
                return .dictionary(pairs)
            default:
                throw Failure.malformed
            }
        }

        private func references(_ count: Int, at: inout Int) throws -> [Int] {
            guard count <= (tableOffset - at) / refSize else { throw Failure.malformed }
            var refs: [Int] = []
            for index in 0..<count {
                let ref = try bigEndian(at + index * refSize, refSize)
                guard ref < UInt64(self.count) else { throw Failure.malformed }
                refs.append(Int(ref))
            }
            at += count * refSize
            return refs
        }
    }
}
