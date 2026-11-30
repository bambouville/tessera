package com.bambouville.tessera.security

/** Release has no observer storage and can never emit a diagnostic callback. */
object SSHAgentDebugTrace {
    var observer: ((String, Int, Long) -> Unit)?
        get() = null
        set(@Suppress("UNUSED_PARAMETER") value) { }
    @Suppress("UNUSED_PARAMETER")
    fun emit(stage: String, request: Any? = null, value: Long = 0) { }
}
