package com.bambouville.tessera.security

/** Opt-in instrumentation metadata only; never payload, host, user or key text. */
object SSHAgentDebugTrace {
    @Volatile var observer: ((String, Int, Long) -> Unit)? = null
    fun emit(stage: String, request: Any? = null, value: Long = 0) {
        runCatching { observer?.invoke(stage, request?.let { System.identityHashCode(it) } ?: 0, value) }
    }
}
