/// Scalar-only touch-link policy. Twin: android/terminal/.../TerminalLinkDetector.kt.
/// SharedAssets/terminal-link-vectors.json is the specification's conformance set.
public enum TerminalLinkDetector {
    public struct Link: Equatable, Sendable {
        public let target: String
        public let displayHost: String
    }

    public static func find(
        _ text: String, target: Int, truncatedStart: Bool = false, truncatedEnd: Bool = false
    ) -> Link? {
        let scalars = text.unicodeScalars.map(\.value)
        guard target >= 0, target < scalars.count else { return nil }
        var start = 0
        var certainStart = !truncatedStart
        while start <= target {
            // Only a visible body boundary can disown a scheme outside the
            // cropped window. A slash before a nested scheme cannot do that.
            if delimiter(scalars[start]) || (scalars[start] == 44 && schemeLength(scalars, start + 1) > 0) {
                certainStart = true
            }
            let length = schemeLength(scalars, start)
            guard length > 0, start == 0 || !word(scalars[start - 1]) else { start += 1; continue }
            var end = start + length
            while end < scalars.count, !delimiter(scalars[end]) {
                if scalars[end] == 44, schemeLength(scalars, end + 1) > 0 { break }
                end += 1
            }
            let trimmed = trim(scalars, start, end)
            if target < trimmed, certainStart, !(end == scalars.count && truncatedEnd),
               let link = validateScalars(Array(scalars[start..<trimmed])) { return link }
            // A candidate owns its entire body, even if refused. Do not
            // salvage a nested URL from attacker-controlled invisible text.
            start = max(start + 1, end)
        }
        return nil
    }

    /// Whole OSC 8/stored targets: no trimming, delimiter, or partial match.
    public static func validate(_ text: String) -> Link? {
        validateScalars(text.unicodeScalars.map(\.value))
    }

    private static func validateScalars(_ s: [UInt32]) -> Link? {
        let length = schemeLength(s, 0)
        guard length > 0, !s.contains(where: { delimiter($0) || refused($0) }) else { return nil }
        for index in 0..<s.count where s[index] == 44 && schemeLength(s, index + 1) > 0 { return nil }
        let end = (length..<s.count).first(where: { s[$0] == 47 || s[$0] == 63 || s[$0] == 35 }) ?? s.count
        let authority = Array(s[length..<end])
        guard !authority.isEmpty, !authority.contains(64) else { return nil }
        let hostEnd: Int
        let displayName: [UInt32]
        if authority[0] == 91 {
            guard let bracket = authority.firstIndex(of: 93), validIPv6(Array(authority[1..<bracket])) else { return nil }
            hostEnd = bracket + 1
            displayName = Array(authority[..<hostEnd])
        } else {
            hostEnd = authority.firstIndex(of: 58) ?? authority.count
            let writtenHost = Array(authority[..<hostEnd])
            guard (1...253).contains(writtenHost.count) else { return nil }
            let host = writtenHost.last == 46 ? Array(writtenHost.dropLast()) : writtenHost
            // ASCII hosts reject homographs. Numeric/hex-looking hosts stay
            // as written: the shared classifier decides what they mean.
            guard !host.isEmpty, host.allSatisfy({ alnum($0) || $0 == 45 || $0 == 46 }) else { return nil }
            for label in host.split(separator: 46, omittingEmptySubsequences: false) {
                guard let first = label.first, let last = label.last, alnum(first), alnum(last) else { return nil }
            }
            displayName = host
        }
        if hostEnd < authority.count {
            guard authority[hostEnd] == 58 else { return nil }
            let port = Array(authority[(hostEnd + 1)...])
            guard (1...5).contains(port.count), port.allSatisfy(digit) else { return nil }
            let value = port.reduce(0) { $0 * 10 + Int($1 - 48) }
            guard (1...65535).contains(value) else { return nil }
        }
        var host = (displayName + authority.dropFirst(hostEnd)).map(lower)
        if host.count > 40 { host = [0x2026] + host.suffix(39) }
        let prefix: [UInt32] = length == 7 ? [104,116,116,112,58,47,47] : [104,116,116,112,115,58,47,47]
        return Link(target: string(prefix + s.dropFirst(length)), displayHost: string(host))
    }

    private static func validIPv6(_ s: [UInt32]) -> Bool {
        guard (2...45).contains(s.count) else { return false }
        var compression: Int?
        for index in 0..<(s.count - 1) where s[index] == 58 && s[index + 1] == 58 {
            guard compression == nil else { return false }
            compression = index
        }
        if let compression {
            guard let left = ipv6Groups(Array(s[..<compression]), ipv4Tail: false),
                  let right = ipv6Groups(Array(s.dropFirst(compression + 2)), ipv4Tail: true) else { return false }
            return left + right <= 7
        }
        return ipv6Groups(s, ipv4Tail: true) == 8
    }

    private static func ipv6Groups(_ s: [UInt32], ipv4Tail: Bool) -> Int? {
        if s.isEmpty { return 0 }
        let groups = s.split(separator: 58, omittingEmptySubsequences: false)
        var count = 0
        for (index, group) in groups.enumerated() {
            if group.contains(46) {
                guard ipv4Tail, index == groups.count - 1 else { return nil }
                let octets = group.split(separator: 46, omittingEmptySubsequences: false)
                guard octets.count == 4 else { return nil }
                for octet in octets {
                    // IPv6 dotted tails use canonical decimal octets; a
                    // zero-padded tail is rejected by standard IPv6 openers.
                    guard (1...3).contains(octet.count), octet.count == 1 || octet.first != 48,
                          octet.allSatisfy(digit),
                          octet.reduce(0, { $0 * 10 + Int($1 - 48) }) <= 255 else { return nil }
                }
                count += 2
            } else {
                guard (1...4).contains(group.count), group.allSatisfy({
                    digit($0) || (65...70).contains($0) || (97...102).contains($0)
                }) else { return nil }
                count += 1
            }
        }
        return count
    }

    private static func schemeLength(_ s: [UInt32], _ start: Int) -> Int {
        guard start >= 0, start + 7 <= s.count, lower(s[start]) == 104, lower(s[start + 1]) == 116,
              lower(s[start + 2]) == 116, lower(s[start + 3]) == 112 else { return 0 }
        let colon = start + (lower(s[start + 4]) == 115 ? 5 : 4)
        guard colon + 2 < s.count, s[colon] == 58, s[colon + 1] == 47, s[colon + 2] == 47 else { return 0 }
        return colon + 3 - start
    }

    private static func trim(_ s: [UInt32], _ start: Int, _ end: Int) -> Int {
        var balance = [0, 0, 0]
        for c in s[start..<end] {
            switch c {
            case 40: balance[0] -= 1
            case 41: balance[0] += 1
            case 91: balance[1] -= 1
            case 93: balance[1] += 1
            case 123: balance[2] -= 1
            case 125: balance[2] += 1
            default: break
            }
        }
        var result = end
        while result > start {
            let c = s[result - 1]
            let bracket = c == 41 ? 0 : c == 93 ? 1 : c == 125 ? 2 : -1
            if [46,44,58,59,33,63,42].contains(c) { result -= 1 }
            else if bracket >= 0, balance[bracket] > 0 { balance[bracket] -= 1; result -= 1 }
            else { break }
        }
        return result
    }

    private static func lower(_ c: UInt32) -> UInt32 { (65...90).contains(c) ? c + 32 : c }
    private static func digit(_ c: UInt32) -> Bool { (48...57).contains(c) }
    private static func alnum(_ c: UInt32) -> Bool { digit(c) || (65...90).contains(c) || (97...122).contains(c) }
    private static func word(_ c: UInt32) -> Bool { alnum(c) || c == 95 }
    private static func string(_ s: [UInt32]) -> String { String(String.UnicodeScalarView(s.compactMap(Unicode.Scalar.init))) }

    private static func delimiter(_ c: UInt32) -> Bool {
        (0...32).contains(c) || (127...159).contains(c) || [0xA0,0x1680,0x2028,0x2029,0x202F,0x205F,0x3000].contains(c)
        || (0x2000...0x200A).contains(c) || [60,62,34,39,96,92,124,94,0xAB,0xBB,0x2039,0x203A,0x2026].contains(c)
        || (0x2018...0x201F).contains(c) || (0x2500...0x259F).contains(c) || (0x3001...0x303F).contains(c)
        || ((0xFF00...0xFFEF).contains(c) && c != 0xFFA0) || (0xE000...0xF8FF).contains(c)
        || (0xF0000...0xFFFFD).contains(c) || (0x100000...0x10FFFD).contains(c)
    }

    private static func refused(_ c: UInt32) -> Bool {
        [0xAD,0x34F,0x61C,0x115F,0x1160,0x17B4,0x17B5,0x3164,0xFEFF,0xFFA0].contains(c)
        || (0x180B...0x180F).contains(c) || (0x200B...0x200F).contains(c) || (0x202A...0x202E).contains(c)
        || (0x2060...0x206F).contains(c) || (0xFDD0...0xFDEF).contains(c) || (0xFE00...0xFE0F).contains(c)
        || (0xFFF0...0xFFFF).contains(c) || (0x1BCA0...0x1BCA3).contains(c) || (0x1D173...0x1D17A).contains(c)
        || (0xE0000...0xE0FFF).contains(c) || c & 0xFFFF >= 0xFFFE || (0xD800...0xDFFF).contains(c)
    }
}
