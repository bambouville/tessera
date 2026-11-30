package com.bambouville.tessera.feature.session

/** Debug test transport only; no release source or network operations. */
internal object AgentLivePTYTransport {
    const val maximumLineBytes = 1000
    const val maximumUploadCommandBytes = 512
    fun quote(value: String) = "'" + value.replace("'", "'\\''") + "'"
    fun line(command: String, seconds: Int, token: String): String {
        val middle = token.length / 2
        val line = "timeout -k 2 $seconds sh -c ${quote(command)}; _tessera_rc=${'$'}?; " +
            "printf '%s%s=%s\\n' ${quote(token.take(middle))} ${quote(token.drop(middle))} \"${'$'}_tessera_rc\"\n"
        require(line.encodeToByteArray().size <= maximumLineBytes && '\n' !in command && '\r' !in command) {
            "PTY line too long: ${line.encodeToByteArray().size} bytes"
        }
        return line
    }
    fun uploadCommands(base64: String, destination: String): List<String> {
        require(base64.all { it in 'A'..'Z' || it in 'a'..'z' || it in '0'..'9' || it in "+/=" })
        java.util.Base64.getDecoder().decode(base64)
        val path = quote("$destination.b64")
        val overhead = "printf %s '' >> $path".encodeToByteArray().size
        val size = minOf(384, (maximumUploadCommandBytes - overhead) / 4 * 4)
        require(size >= 4)
        return listOf(": > $path") + base64.chunked(size).map { "printf %s '$it' >> $path" } +
            listOf("base64 -d < $path > ${quote(destination)} && rm -- $path")
    }
    fun exitStatus(output: String, token: String): Int? = Regex(Regex.escape(token) + "=([0-9]+)\r?\n")
        .find(output)?.groupValues?.get(1)?.toIntOrNull()
    fun continuationPrompt(output: String): Boolean = output.replace(Regex("\u001b\\[[0-?]*[ -/]*[@-~]"), "")
        .trim().lineSequence().lastOrNull()?.trim() == ">"
}
