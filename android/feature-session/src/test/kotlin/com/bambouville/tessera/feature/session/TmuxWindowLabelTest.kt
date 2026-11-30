package com.bambouville.tessera.feature.session

import com.bambouville.tessera.core.bridge.SharedTmuxGridAuthoritySnapshot
import com.bambouville.tessera.core.bridge.SharedTmuxPane
import com.bambouville.tessera.core.bridge.SharedTmuxSnapshot
import com.bambouville.tessera.core.bridge.SharedTmuxWindow
import org.junit.Assert.assertEquals
import org.junit.Test

class TmuxWindowLabelTest {
    @Test fun tabsAndSwitcherUseTheSharedWindowLabelVectors() {
        data class Case(val title: String?, val name: String?, val command: String?, val provider: String?,
            val expected: String, val defaultTitle: Boolean = false)
        val cases = listOf(
            Case("vim README", "sh", "sh", "claude", "vim README"),
            Case(null, "agent", "node", "claude", "agent"),
            Case(null, "sh", "sh", "claude", "claude"),
            Case(null, "sh", "sh", null, "sh"),
            Case(null, "", "zsh", "codex", "codex"),
            Case(null, null, null, null, "@7"),
            Case("devbox", "sh", "sh", "claude", "claude", defaultTitle = true),
            // A kitty graphics probe left as the pane title (peer r11b K9).
            Case("Gi=31,s=1,v=1,a=q,t=d,f=24;AAAA", "long-project-window", "bash", null, "long-project-window"),
            Case("Gi=31,s=1,v=1,a=q,t=d,f=24;AAAA", "Gi=31,s=1,v=1,a=q,t=d,f=24;AAAA", "node", "claude", "claude"),
            Case("Gi=31,s=1,v=1,a=q,t=d,f=24;AAAA", "Gi=31,s=1,v=1,a=q,t=d,f=24;AAAA", "node", null, "@7"),
            // Titles that only look similar stay.
            Case("Git status", "sh", "sh", null, "Git status"),
            Case("G", "sh", "sh", null, "G"),
            Case("Ga=q;not base64!", "sh", "sh", null, "Ga=q;not base64!"),
        )
        for (case in cases) {
            val window = SharedTmuxWindow(
                id = 7, index = 0, name = case.name, activePaneId = 70,
                panes = listOf(SharedTmuxPane(id = 70, title = null, currentCommand = case.command, active = true)),
                zoomed = false, layout = null, activePaneTitle = case.title,
                activePaneTitleIsDefault = case.defaultTitle,
            )
            val snapshot = SharedTmuxSnapshot(
                sessionName = "fixture", activeWindowId = 7, windows = listOf(window),
                authority = SharedTmuxGridAuthoritySnapshot.Mine(generation = 1), revision = 1, rawJson = ByteArray(0),
            )
            assertEquals(case.toString(), case.expected, window.agentDisplayName { case.provider })
            val row = snapshot.switcherWindows { case.provider }.single()
            assertEquals(case.toString(), "1:${case.expected}", row.title)
            assertEquals(case.name.orEmpty(), row.renameSeed)
        }
    }

    @Test fun graphicsPayloadRuleMatchesTheSwiftVectors() {
        // The same vectors as TmuxControllerTests.test_windowInfoDisplayNameIgnoresAGraphicsProbeTitle.
        for (title in listOf("Gi=31,s=1,v=1,a=q,t=d,f=24;AAAA", "Ga=q,i=1", "Gi=31,s=1,v=1,a=q,t=d,f=24;",
            " Gf=100,a=T;iVBORw0KGgo= ", " Ga=T,f=100,i=-1;iVBORw0KGgo= ")) {
            assertEquals(title, true, isGraphicsControlPayload(title))
        }
        for (title in listOf("Go", "Git status", "G=1", "Gi=31 build", "GPU monitor", "Ga=b;not base64!",
            "", "G", "G;AAAA", "Gi=", "Gi=31,", "Gid=31", "G1=31", "Gi=3.1", "Gi=31;AA AA", "gi=31")) {
            assertEquals(title, false, isGraphicsControlPayload(title))
        }
    }
}
