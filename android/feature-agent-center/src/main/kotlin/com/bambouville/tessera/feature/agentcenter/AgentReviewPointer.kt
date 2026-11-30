package com.bambouville.tessera.feature.agentcenter

/** Identifies the authored line sent by Tessera's Send Review flow. */
internal object AgentReviewPointer {
    enum class Kind { Changeset, Document }

    private const val MAXIMUM_BYTES = 32 * 1024
    private const val PREFIX = "Review comments: "
    private const val CHANGESET_SUFFIX = " (tessera.changeset-review v1)."
    private const val DOCUMENT_SUFFIX = " (tessera.document-review v1)."

    fun kind(text: String): Kind? {
        if (text.length > MAXIMUM_BYTES || text.toByteArray(Charsets.UTF_8).size > MAXIMUM_BYTES) return null
        val message = text.trim(::isUnicodeWhitespace)
        if (!message.startsWith(PREFIX)) return null
        val (kind, suffix) = when {
            message.endsWith(CHANGESET_SUFFIX) -> Kind.Changeset to CHANGESET_SUFFIX
            message.endsWith(DOCUMENT_SUFFIX) -> Kind.Document to DOCUMENT_SUFFIX
            else -> return null
        }
        val end = message.length - suffix.length
        if (end <= PREFIX.length) return null
        val path = decodeJsonString(message.substring(PREFIX.length, end)) ?: return null
        if (!path.startsWith('/') || path.any { it == '\u0000' || it == '\r' || it == '\n' }) return null
        return kind
    }

    // Unicode White_Space, matching Swift's Unicode.Scalar.Properties.isWhitespace.
    private fun isUnicodeWhitespace(char: Char): Boolean = when (char) {
        in '\u0009'..'\u000d', ' ', '\u0085', '\u00a0', '\u1680', in '\u2000'..'\u200a',
        '\u2028', '\u2029', '\u202f', '\u205f', '\u3000' -> true
        else -> false
    }

    // Android's JSONTokener accepts extensions to JSON string syntax.
    private fun decodeJsonString(literal: String): String? {
        val end = literal.lastIndex
        if (end < 1 || literal.first() != '"' || literal.last() != '"') return null
        val decoded = StringBuilder(end - 1)
        var index = 1
        while (index < end) {
            val char = literal[index++]
            when {
                char == '\\' -> {
                    if (index == end) return null
                    val escaped = when (val escape = literal[index++]) {
                        '"', '\\', '/' -> escape
                        'b' -> '\b'
                        'f' -> '\u000c'
                        'n' -> '\n'
                        'r' -> '\r'
                        't' -> '\t'
                        'u' -> {
                            val unit = hexUnit(literal, index) ?: return null
                            index += 4
                            if (unit.isHighSurrogate()) {
                                if (!literal.startsWith("\\u", index)) return null
                                val low = hexUnit(literal, index + 2) ?: return null
                                if (!low.isLowSurrogate()) return null
                                index += 6
                                decoded.append(unit)
                                low
                            } else {
                                if (unit.isLowSurrogate()) return null
                                unit
                            }
                        }
                        else -> return null
                    }
                    decoded.append(escaped)
                }
                char == '"' || char < ' ' || char.isLowSurrogate() -> return null
                char.isHighSurrogate() -> {
                    if (index == end || !literal[index].isLowSurrogate()) return null
                    decoded.append(char).append(literal[index++])
                }
                else -> decoded.append(char)
            }
        }
        return decoded.toString()
    }

    private fun hexUnit(literal: String, start: Int): Char? {
        if (start + 4 > literal.lastIndex) return null
        var value = 0
        for (index in start until start + 4) {
            val digit = when (val char = literal[index]) {
                in '0'..'9' -> char - '0'
                in 'a'..'f' -> char - 'a' + 10
                in 'A'..'F' -> char - 'A' + 10
                else -> return null
            }
            value = value * 16 + digit
        }
        return value.toChar()
    }
}
