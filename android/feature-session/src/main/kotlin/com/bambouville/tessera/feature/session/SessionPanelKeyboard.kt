package com.bambouville.tessera.feature.session

internal data class SessionPanelKeyboardAction(
    val withdraw: Boolean = false,
    val hide: Boolean = false,
    val show: Boolean = false,
)

/**
 * The terminal keyboard across a side panel. A panel replaces the terminal in
 * composition, so a keyboard left up would type into nothing and outlive the
 * session: opening one takes the session's keyboard down. Closing it hands the
 * keyboard back to the terminal when the panel took it, or when the session
 * arrived (presented or connected) on the panel and its keyboard was deferred.
 */
internal class SessionPanelKeyboard {
    private var active = false
    private var panelVisible = false
    private var restoreKeyboard = false

    fun update(
        connected: Boolean,
        presented: Boolean,
        panelVisible: Boolean,
        sessionHasKeyboard: Boolean,
    ): SessionPanelKeyboardAction {
        val wasActive = active
        val wasPanelVisible = this.panelVisible
        active = connected && presented
        this.panelVisible = panelVisible
        if (!active) {
            restoreKeyboard = false
            return SessionPanelKeyboardAction(withdraw = true)
        }
        if (panelVisible) {
            if (!wasActive || !wasPanelVisible) {
                restoreKeyboard = sessionHasKeyboard || !wasActive
                return SessionPanelKeyboardAction(withdraw = true, hide = sessionHasKeyboard)
            }
            return SessionPanelKeyboardAction()
        }
        val show = !wasActive || (wasPanelVisible && restoreKeyboard)
        restoreKeyboard = false
        return SessionPanelKeyboardAction(show = show)
    }
}
