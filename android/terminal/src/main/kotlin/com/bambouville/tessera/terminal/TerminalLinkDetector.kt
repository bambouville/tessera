package com.bambouville.tessera.terminal

/** Scalar-only touch-link policy. Twin: TesseraArtifactsCore/TerminalLinkDetector.swift. */
object TerminalLinkDetector {
    data class Link(val target: String, val displayHost: String)
    internal data class Match(val link: Link, val start: Int, val end: Int)

    fun find(text: String, target: Int, truncatedStart: Boolean = false, truncatedEnd: Boolean = false): Link? =
        findMatch(text, target, truncatedStart, truncatedEnd)?.link

    internal fun findMatch(text: String, target: Int, truncatedStart: Boolean = false, truncatedEnd: Boolean = false): Match? {
        val s = text.codePoints().toArray()
        if (target !in s.indices) return null
        var start = 0
        var certainStart = !truncatedStart
        while (start <= target) {
            // A visible body boundary disowns schemes before a crop; a slash
            // before a nested scheme cannot establish a new body.
            if (delimiter(s[start]) || (s[start] == 44 && schemeLength(s, start + 1) > 0)) certainStart = true
            val length = schemeLength(s, start)
            if (length == 0 || (start > 0 && word(s[start - 1]))) { start++; continue }
            var end = start + length
            while (end < s.size && !delimiter(s[end])) {
                if (s[end] == 44 && schemeLength(s, end + 1) > 0) break
                end++
            }
            val trimmed = trim(s, start, end)
            if (target < trimmed && certainStart && !(end == s.size && truncatedEnd)) {
                val link = validateScalars(s.copyOfRange(start, trimmed))
                if (link != null) return Match(link, start, end)
            }
            // A candidate owns its entire body, even if refused. Never
            // salvage a nested URL from attacker-controlled invisible text.
            start = maxOf(start + 1, end)
        }
        return null
    }

    /** Whole OSC 8/stored targets: no trimming, delimiter, or partial match. */
    fun validate(text: String): Link? = validateScalars(text.codePoints().toArray())

    private fun validateScalars(s: IntArray): Link? {
        val length = schemeLength(s, 0)
        if (length == 0 || s.any { delimiter(it) || refused(it) }) return null
        for (index in s.indices) if (s[index] == 44 && schemeLength(s, index + 1) > 0) return null
        val end = (length until s.size).firstOrNull { s[it] == 47 || s[it] == 63 || s[it] == 35 } ?: s.size
        val authority = s.copyOfRange(length, end)
        if (authority.isEmpty() || 64 in authority) return null
        val hostEnd: Int
        val displayName: IntArray
        if (authority[0] == 91) {
            val bracket = authority.indexOf(93)
            if (bracket < 0 || !validIPv6(authority.copyOfRange(1, bracket))) return null
            hostEnd = bracket + 1
            displayName = authority.copyOfRange(0, hostEnd)
        } else {
            hostEnd = authority.indexOf(58).let { if (it < 0) authority.size else it }
            val writtenHost = authority.copyOfRange(0, hostEnd)
            if (writtenHost.size !in 1..253) return null
            val host = if (writtenHost.last() == 46) writtenHost.copyOfRange(0, writtenHost.size - 1) else writtenHost
            // ASCII hosts reject homographs. Numeric/hex-looking hosts stay
            // as written: the shared classifier decides what they mean.
            if (host.isEmpty() || !host.all { alnum(it) || it == 45 || it == 46 }) return null
            for (label in groups(host, 46)) {
                if (label.isEmpty() || !alnum(label.first()) || !alnum(label.last())) return null
            }
            displayName = host
        }
        if (hostEnd < authority.size) {
            if (authority[hostEnd] != 58) return null
            val port = authority.copyOfRange(hostEnd + 1, authority.size)
            if (port.size !in 1..5 || !port.all(::digit)) return null
            val value = port.fold(0) { value, c -> value * 10 + c - 48 }
            if (value !in 1..65535) return null
        }
        var host = (displayName + authority.copyOfRange(hostEnd, authority.size)).map(::lower).toIntArray()
        if (host.size > 40) host = intArrayOf(0x2026) + host.takeLast(39).toIntArray()
        val prefix = if (length == 7) intArrayOf(104,116,116,112,58,47,47) else intArrayOf(104,116,116,112,115,58,47,47)
        return Link(string(prefix + s.copyOfRange(length, s.size)), string(host))
    }

    private fun validIPv6(s: IntArray): Boolean {
        if (s.size !in 2..45) return false
        var compression: Int? = null
        for (index in 0 until s.size - 1) if (s[index] == 58 && s[index + 1] == 58) {
            if (compression != null) return false
            compression = index
        }
        if (compression != null) {
            val left = ipv6Groups(s.copyOfRange(0, compression), false) ?: return false
            val right = ipv6Groups(s.copyOfRange(compression + 2, s.size), true) ?: return false
            return left + right <= 7
        }
        return ipv6Groups(s, true) == 8
    }

    private fun groups(s: IntArray, separator: Int): List<IntArray> {
        val result = mutableListOf<IntArray>()
        var start = 0
        for (index in s.indices) if (s[index] == separator) {
            result += s.copyOfRange(start, index)
            start = index + 1
        }
        result += s.copyOfRange(start, s.size)
        return result
    }

    private fun ipv6Groups(s: IntArray, ipv4Tail: Boolean): Int? {
        if (s.isEmpty()) return 0
        val parts = groups(s, 58)
        var count = 0
        for ((index, group) in parts.withIndex()) {
            if (46 in group) {
                if (!ipv4Tail || index != parts.lastIndex) return null
                val octets = groups(group, 46)
                if (octets.size != 4) return null
                for (octet in octets) {
                    // IPv6 tails use canonical decimal octets; numeric DNS
                    // hosts are still delegated to the shared classifier.
                    if (octet.size !in 1..3 || (octet.size > 1 && octet.first() == 48) || !octet.all(::digit) || octet.fold(0) { value, c -> value * 10 + c - 48 } > 255) return null
                }
                count += 2
            } else {
                if (group.size !in 1..4 || !group.all { digit(it) || it in 65..70 || it in 97..102 }) return null
                count++
            }
        }
        return count
    }

    private fun schemeLength(s: IntArray, start: Int): Int {
        if (start < 0 || start + 7 > s.size || lower(s[start]) != 104 || lower(s[start + 1]) != 116 ||
            lower(s[start + 2]) != 116 || lower(s[start + 3]) != 112) return 0
        val colon = start + if (lower(s[start + 4]) == 115) 5 else 4
        if (colon + 2 >= s.size || s[colon] != 58 || s[colon + 1] != 47 || s[colon + 2] != 47) return 0
        return colon + 3 - start
    }

    private fun trim(s: IntArray, start: Int, end: Int): Int {
        val balance = intArrayOf(0, 0, 0)
        for (index in start until end) when (s[index]) {
            40 -> balance[0]--; 41 -> balance[0]++
            91 -> balance[1]--; 93 -> balance[1]++
            123 -> balance[2]--; 125 -> balance[2]++
        }
        var result = end
        while (result > start) {
            val c = s[result - 1]
            val bracket = when (c) { 41 -> 0; 93 -> 1; 125 -> 2; else -> -1 }
            if (c in intArrayOf(46,44,58,59,33,63,42)) result--
            else if (bracket >= 0 && balance[bracket] > 0) { balance[bracket]--; result-- }
            else break
        }
        return result
    }

    private fun lower(c: Int): Int = if (c in 65..90) c + 32 else c
    private fun digit(c: Int): Boolean = c in 48..57
    private fun alnum(c: Int): Boolean = digit(c) || c in 65..90 || c in 97..122
    private fun word(c: Int): Boolean = alnum(c) || c == 95
    private fun string(s: IntArray): String = String(s, 0, s.size)

    private fun delimiter(c: Int): Boolean =
        c in 0..32 || c in 127..159 || c in intArrayOf(0xA0,0x1680,0x2028,0x2029,0x202F,0x205F,0x3000) ||
        c in 0x2000..0x200A || c in intArrayOf(60,62,34,39,96,92,124,94,0xAB,0xBB,0x2039,0x203A,0x2026) ||
        c in 0x2018..0x201F || c in 0x2500..0x259F || c in 0x3001..0x303F || (c in 0xFF00..0xFFEF && c != 0xFFA0) ||
        c in 0xE000..0xF8FF || c in 0xF0000..0xFFFFD || c in 0x100000..0x10FFFD

    private fun refused(c: Int): Boolean =
        c in intArrayOf(0xAD,0x34F,0x61C,0x115F,0x1160,0x17B4,0x17B5,0x3164,0xFEFF,0xFFA0) ||
        c in 0x180B..0x180F || c in 0x200B..0x200F || c in 0x202A..0x202E || c in 0x2060..0x206F ||
        c in 0xFDD0..0xFDEF || c in 0xFE00..0xFE0F || c in 0xFFF0..0xFFFF ||
        c in 0x1BCA0..0x1BCA3 || c in 0x1D173..0x1D17A || c in 0xE0000..0xE0FFF ||
        (c and 0xFFFF) >= 0xFFFE || c in 0xD800..0xDFFF
}
