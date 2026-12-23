//
//  BigUInt.swift
//  Beaver
//

import Foundation

/// An unsigned integer of any size: what SRP-6a and Android's RSA key format need, nothing more.
// ponytail: not constant-time. Fine for a pairing on the LAN; replace before using it for anything long-lived.
struct BigUInt: Equatable, Comparable, Sendable {
    /// Little-endian 64-bit limbs with no high zero limbs, so `==` is limb equality and zero is `[]`.
    private var limbs: [UInt64]

    static let zero = BigUInt(limbs: [])

    private init(limbs: [UInt64]) {
        self.limbs = limbs
        normalize()
    }

    init(_ value: UInt64) {
        self.init(limbs: [value])
    }

    /// Big-endian; leading zeros allowed; empty is zero.
    init(bytes: some Sequence<UInt8>) {
        let bytes = Array(bytes)
        var limbs = [UInt64](repeating: 0, count: (bytes.count + 7) / 8)
        for (index, byte) in bytes.reversed().enumerated() {
            limbs[index / 8] |= UInt64(byte) << (8 * UInt64(index % 8))
        }
        self.init(limbs: limbs)
    }

    /// Any case; whitespace and newlines ignored, so a prime can be pasted as wrapped lines; "" is nil.
    init?(hex: String) {
        var nibbles: [UInt8] = []
        for character in hex where !character.isWhitespace {
            guard let nibble = character.hexDigitValue else { return nil }
            nibbles.append(UInt8(nibble))
        }
        guard !nibbles.isEmpty else { return nil }
        var limbs = [UInt64](repeating: 0, count: (nibbles.count + 15) / 16)
        for (index, nibble) in nibbles.reversed().enumerated() {
            limbs[index / 16] |= UInt64(nibble) << (4 * UInt64(index % 16))
        }
        self.init(limbs: limbs)
    }

    var isZero: Bool { limbs.isEmpty }

    var bitWidth: Int {
        guard let top = limbs.last else { return 0 }
        return limbs.count * 64 - top.leadingZeroBitCount
    }

    /// Big-endian, no leading zeros; zero is one 0x00 byte (what a wire field of "0" holds).
    var bytes: Data { bytes(count: max(1, (bitWidth + 7) / 8)) }

    /// Big-endian, left-padded with zeros, for fixed-width fields such as SRP's padded values.
    func bytes(count: Int) -> Data {
        precondition((bitWidth + 7) / 8 <= count, "BigUInt of \(bitWidth) bits doesn't fit in \(count) bytes")
        var out = Data(count: count)
        for index in 0..<min(count, limbs.count * 8) {
            out[count - 1 - index] = UInt8(truncatingIfNeeded: limbs[index / 8] >> (8 * UInt64(index % 8)))
        }
        return out
    }

    /// Little-endian 32-bit words, zero-padded: the layout of Android's RSA public-key struct.
    func words32(count: Int) -> [UInt32] {
        precondition((bitWidth + 31) / 32 <= count, "BigUInt of \(bitWidth) bits doesn't fit in \(count) words")
        var out = [UInt32](repeating: 0, count: count)
        for index in 0..<min(count, limbs.count * 2) {
            out[index] = UInt32(truncatingIfNeeded: limbs[index / 2] >> (32 * UInt64(index % 2)))
        }
        return out
    }

    private mutating func normalize() {
        while limbs.last == 0 { limbs.removeLast() }
    }

    static func < (a: BigUInt, b: BigUInt) -> Bool {
        if a.limbs.count != b.limbs.count { return a.limbs.count < b.limbs.count }
        for index in a.limbs.indices.reversed() where a.limbs[index] != b.limbs[index] {
            return a.limbs[index] < b.limbs[index]
        }
        return false
    }

    static func + (a: BigUInt, b: BigUInt) -> BigUInt {
        let (long, short) = a.limbs.count >= b.limbs.count ? (a.limbs, b.limbs) : (b.limbs, a.limbs)
        var sum = long
        var carry: UInt64 = 0
        for index in sum.indices {
            let (s1, c1) = sum[index].addingReportingOverflow(index < short.count ? short[index] : 0)
            let (s2, c2) = s1.addingReportingOverflow(carry)
            sum[index] = s2
            carry = (c1 ? 1 : 0) + (c2 ? 1 : 0)
            if carry == 0 && index >= short.count { break }
        }
        if carry != 0 { sum.append(carry) }
        return BigUInt(limbs: sum)
    }

    static func - (a: BigUInt, b: BigUInt) -> BigUInt {
        precondition(a >= b, "BigUInt subtraction would go below zero")
        var difference = a.limbs
        var borrow: UInt64 = 0
        for index in difference.indices {
            let (d1, b1) = difference[index].subtractingReportingOverflow(index < b.limbs.count ? b.limbs[index] : 0)
            let (d2, b2) = d1.subtractingReportingOverflow(borrow)
            difference[index] = d2
            borrow = (b1 ? 1 : 0) + (b2 ? 1 : 0)
            if borrow == 0 && index >= b.limbs.count { break }
        }
        return BigUInt(limbs: difference)
    }

    static func * (a: BigUInt, b: BigUInt) -> BigUInt {
        if a.isZero || b.isZero { return .zero }
        let (x, y) = (a.limbs, b.limbs)
        var product = [UInt64](repeating: 0, count: x.count + y.count)
        for i in x.indices {
            var carry: UInt64 = 0
            for j in y.indices {
                // x·y + product + carry < 2^128, so the high half never overflows.
                let (high, low) = x[i].multipliedFullWidth(by: y[j])
                let (s1, c1) = low.addingReportingOverflow(product[i + j])
                let (s2, c2) = s1.addingReportingOverflow(carry)
                product[i + j] = s2
                carry = high &+ (c1 ? 1 : 0) &+ (c2 ? 1 : 0)
            }
            product[i + y.count] = carry
        }
        return BigUInt(limbs: product)
    }

    /// Knuth's Algorithm D (TAOCP vol. 2, 4.3.1), keeping only the remainder.
    static func % (a: BigUInt, m: BigUInt) -> BigUInt {
        precondition(!m.isZero, "BigUInt remainder by zero")
        if a < m { return a }
        if m.limbs.count == 1 {
            var remainder: UInt64 = 0
            for limb in a.limbs.reversed() {
                remainder = m.limbs[0].dividingFullWidth((remainder, limb)).remainder
            }
            return BigUInt(remainder)
        }
        // Shift so the divisor's top bit is set: that keeps each quotient-digit estimate at most 2 too big.
        let shift = UInt64(m.limbs.last!.leadingZeroBitCount)
        let v = shiftedLeft(m.limbs, by: shift)
        var u = shiftedLeft(a.limbs, by: shift)
        if u.count == a.limbs.count { u.append(0) }
        let n = v.count
        for j in stride(from: u.count - n - 1, through: 0, by: -1) {
            // Estimate the quotient digit from the top two limbs of u over the top limb of v,
            // then correct it with the next limb (step D3).
            var qhat: UInt64
            var rhat: UInt64
            var rhatOverflowed = false
            if u[j + n] >= v[n - 1] {
                qhat = .max
                (rhat, rhatOverflowed) = u[j + n - 1].addingReportingOverflow(v[n - 1])
            } else {
                (qhat, rhat) = v[n - 1].dividingFullWidth((u[j + n], u[j + n - 1]))
            }
            while !rhatOverflowed {
                let (high, low) = qhat.multipliedFullWidth(by: v[n - 2])
                guard high > rhat || (high == rhat && low > u[j + n - 2]) else { break }
                qhat -= 1
                (rhat, rhatOverflowed) = rhat.addingReportingOverflow(v[n - 1])
            }
            // u[j...j+n] -= qhat · v (step D4).
            var carry: UInt64 = 0
            var borrow: UInt64 = 0
            for i in 0..<n {
                let (high, low) = qhat.multipliedFullWidth(by: v[i])
                let (p, c) = low.addingReportingOverflow(carry)
                carry = high &+ (c ? 1 : 0)
                let (d1, b1) = u[i + j].subtractingReportingOverflow(p)
                let (d2, b2) = d1.subtractingReportingOverflow(borrow)
                u[i + j] = d2
                borrow = (b1 ? 1 : 0) + (b2 ? 1 : 0)
            }
            let (d1, b1) = u[j + n].subtractingReportingOverflow(carry)
            let (d2, b2) = d1.subtractingReportingOverflow(borrow)
            u[j + n] = d2
            // qhat was still one too big (rare, about 2 in 2^64): add v back (step D6).
            if b1 || b2 {
                var carry: UInt64 = 0
                for i in 0..<n {
                    let (s1, c1) = u[i + j].addingReportingOverflow(v[i])
                    let (s2, c2) = s1.addingReportingOverflow(carry)
                    u[i + j] = s2
                    carry = (c1 ? 1 : 0) + (c2 ? 1 : 0)
                }
                u[j + n] &+= carry
            }
        }
        return BigUInt(limbs: shiftedRight(Array(u[0..<n]), by: shift))
    }

    /// Left-to-right square-and-multiply; works for any modulus, odd or even.
    func power(_ exponent: BigUInt, modulus: BigUInt) -> BigUInt {
        precondition(!modulus.isZero, "BigUInt power with modulus zero")
        let base = self % modulus
        var result = BigUInt(1) % modulus
        for bit in stride(from: exponent.bitWidth - 1, through: 0, by: -1) {
            result = (result * result) % modulus
            if exponent.limbs[bit / 64] >> UInt64(bit % 64) & 1 == 1 {
                result = (result * base) % modulus
            }
        }
        return result
    }

    private static func shiftedLeft(_ limbs: [UInt64], by shift: UInt64) -> [UInt64] {
        guard shift > 0 else { return limbs }
        var out = [UInt64](repeating: 0, count: limbs.count + 1)
        for index in limbs.indices {
            out[index] |= limbs[index] << shift
            out[index + 1] = limbs[index] >> (64 - shift)
        }
        if out.last == 0 { out.removeLast() }
        return out
    }

    private static func shiftedRight(_ limbs: [UInt64], by shift: UInt64) -> [UInt64] {
        guard shift > 0 else { return limbs }
        var out = limbs
        for index in out.indices {
            out[index] = limbs[index] >> shift | (index + 1 < limbs.count ? limbs[index + 1] << (64 - shift) : 0)
        }
        return out
    }
}
