//
//  TLV8.swift
//  Beaver
//
//  D104: HomeKit's tag-length-value format, the `_pd` of every Apple TV
//  pairing frame (pyatv `auth/hap_tlv8.py`; wire notes §4).
//

import Foundation

enum TLV8 {
    struct Truncated: Error {}

    /// In order; a value over 255 bytes goes as consecutive 255-byte items with the same tag.
    static func encode(_ items: [(tag: UInt8, value: Data)]) -> Data {
        var out = Data()
        for (tag, value) in items {
            var rest = value[...]
            repeat {
                let chunk = rest.prefix(255)
                out.append(tag)
                out.append(UInt8(chunk.count))
                out.append(contentsOf: chunk)
                rest = rest.dropFirst(chunk.count)
            } while !rest.isEmpty
        }
        return out
    }

    /// Items with the same tag are joined, as pyatv joins them.
    static func decode(_ data: Data) throws -> [UInt8: Data] {
        let bytes = [UInt8](data)
        var items: [UInt8: Data] = [:]
        var position = 0
        while position < bytes.count {
            guard bytes.count - position >= 2 else { throw Truncated() }
            let tag = bytes[position], length = Int(bytes[position + 1])
            position += 2
            guard bytes.count - position >= length else { throw Truncated() }
            items[tag, default: Data()].append(contentsOf: bytes[position..<position + length])
            position += length
        }
        return items
    }
}
