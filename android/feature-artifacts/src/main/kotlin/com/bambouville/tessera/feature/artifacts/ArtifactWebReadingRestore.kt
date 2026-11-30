package com.bambouville.tessera.feature.artifacts

/** Twin: Swift ArtifactWebReadingRestore; keep its decision vectors identical. */
internal object ArtifactWebReadingRestore {
    enum class Decision { RESTORE, WAIT, CANCEL, CLAMP }
    fun decide(remembered: Double, current: Double, atLoad: Double, maximum: Double,
               tracking: Boolean, addressMatches: Boolean, remaining: Int,
               committed: Boolean = true, completed: Boolean = true, horizontalMoved: Boolean = false): Decision {
        if (tracking || (committed && !addressMatches) || (completed && (current != atLoad || horizontalMoved))) return Decision.CANCEL
        if (!completed) return Decision.WAIT
        if (maximum.coerceAtLeast(0.0) >= remembered) return Decision.RESTORE
        return if (remaining > 0) Decision.WAIT else Decision.CLAMP
    }
}

/** A new native view receives the current state once, even if the value did not change. */
internal class ArtifactSurfaceActivation {
    private var view = java.lang.ref.WeakReference<Any>(null)
    private var active: Boolean? = null
    fun apply(view: Any, active: Boolean, action: () -> Unit) {
        if (this.view.get() === view && this.active == active) return
        this.view = java.lang.ref.WeakReference(view)
        this.active = active
        action()
    }
}
