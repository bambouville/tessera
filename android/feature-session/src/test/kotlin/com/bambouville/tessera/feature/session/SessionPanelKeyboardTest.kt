package com.bambouville.tessera.feature.session

import org.junit.Assert.assertEquals
import org.junit.Test

class SessionPanelKeyboardTest {
    @Test fun openingPanelHidesAndClosingRestoresTerminalKeyboard() {
        val policy = SessionPanelKeyboard()
        assertEquals(SessionPanelKeyboardAction(show = true), policy.update(true, true, false, false))
        assertEquals(SessionPanelKeyboardAction(withdraw = true, hide = true), policy.update(true, true, true, true))
        assertEquals(SessionPanelKeyboardAction(show = true), policy.update(true, true, false, false))
        assertEquals(SessionPanelKeyboardAction(), policy.update(true, true, false, true))
    }

    @Test fun openingWithKeyboardDownWithdrawsButDoesNotRestore() {
        val policy = SessionPanelKeyboard()
        policy.update(true, true, false, false)
        assertEquals(SessionPanelKeyboardAction(withdraw = true), policy.update(true, true, true, false))
        assertEquals(SessionPanelKeyboardAction(), policy.update(true, true, false, false))
    }

    @Test fun visiblePanelDoesNotHideFilesSearchOrRestoreBetweenPanels() {
        val policy = SessionPanelKeyboard()
        policy.update(true, true, false, false)
        policy.update(true, true, true, true)
        // Files search can raise its own IME; Files -> forwarding is still a panel.
        assertEquals(SessionPanelKeyboardAction(), policy.update(true, true, true, false))
        assertEquals(SessionPanelKeyboardAction(), policy.update(true, true, true, true))
        assertEquals(SessionPanelKeyboardAction(show = true), policy.update(true, true, false, false))
    }

    @Test fun returningOnPanelDefersThePresentationKeyboardUntilItCloses() {
        val policy = SessionPanelKeyboard()
        policy.update(true, true, false, false)
        policy.update(true, true, true, true)
        assertEquals(SessionPanelKeyboardAction(withdraw = true), policy.update(true, false, true, false))
        // Back on the panel: nothing is raised under it, and nothing is queued.
        assertEquals(SessionPanelKeyboardAction(withdraw = true), policy.update(true, true, true, false))
        assertEquals(SessionPanelKeyboardAction(show = true), policy.update(true, true, false, false))
    }

    @Test fun closingFromAPanelOnlyWithdraws() {
        val policy = SessionPanelKeyboard()
        policy.update(true, true, false, false)
        policy.update(false, false, true, false)
        policy.update(true, true, true, false)
        // Close session: Terminated leaves Connected while the panel still shows.
        assertEquals(SessionPanelKeyboardAction(withdraw = true), policy.update(false, true, false, false))
    }

    @Test fun losingConnectionForgetsRestoration() {
        val policy = SessionPanelKeyboard()
        policy.update(true, true, false, false)
        policy.update(true, true, true, true)
        assertEquals(SessionPanelKeyboardAction(withdraw = true), policy.update(false, true, false, false))
        // Reconnecting behind the Files challenge defers the connect keyboard.
        assertEquals(SessionPanelKeyboardAction(withdraw = true), policy.update(true, true, true, false))
        assertEquals(SessionPanelKeyboardAction(show = true), policy.update(true, true, false, false))
    }

    @Test fun initiallyPresentedPanelRaisesNothingUntilItCloses() {
        val policy = SessionPanelKeyboard()
        assertEquals(SessionPanelKeyboardAction(withdraw = true), policy.update(true, true, true, false))
        assertEquals(SessionPanelKeyboardAction(), policy.update(true, true, true, false))
        assertEquals(SessionPanelKeyboardAction(show = true), policy.update(true, true, false, false))
        assertEquals(SessionPanelKeyboardAction(), policy.update(true, true, false, false))
    }
}
