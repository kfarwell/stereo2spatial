import Foundation

/// Constant-time helpers for comparing secrets.
enum ConstantTime {
    /// Compares two strings without an early-exit on the first differing byte,
    /// so an attacker can't recover a secret one character at a time by timing
    /// responses. The number of loop iterations still depends on the longer
    /// input's length, but the per-byte comparison work is not short-circuited,
    /// which removes the practically exploitable side channel.
    static func equals(_ lhs: String, _ rhs: String) -> Bool {
        let a = Array(lhs.utf8)
        let b = Array(rhs.utf8)
        // Seed the accumulator with the length mismatch so differing lengths
        // can never compare equal.
        var difference: UInt8 = a.count == b.count ? 0 : 1
        let count = max(a.count, b.count)
        var i = 0
        while i < count {
            let x = i < a.count ? a[i] : 0
            let y = i < b.count ? b[i] : 0
            difference |= x ^ y
            i += 1
        }
        return difference == 0
    }
}
