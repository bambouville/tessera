package com.bambouville.tessera.core.bridge

import org.junit.Assert.assertEquals
import org.junit.Test

class SharedAgentComposerLiteralImageTest {
    @Test fun narrowStockFooterConfirmsOnlyAnEmptyComposer() {
        val rule = "─".repeat(36)
        val draft = "\"/tmp/a.png\" Caption."
        for (footer in listOf("  ⏸ manual mode on · esc to inter…", "  ⏸ manual mode on · ? for shortc…")) {
            fun assess(line: String, status: String) = SharedAgentComposerEvidence.assess(
                "claude", listOf("❯ Caption.[Image #1]", rule, line, rule, status).joinToString("\n"),
                line, draft, false, cursorRow = 2,
            )
            assertEquals(SharedAgentComposerEvidence.Assessment.ABSENT, assess("❯\u00a0", footer))
            assertEquals(SharedAgentComposerEvidence.Assessment.UNAVAILABLE, assess("❯\u00a0Caption.", footer))
            assertEquals(SharedAgentComposerEvidence.Assessment.UNAVAILABLE, assess("❯\u00a0", "  ⏸ manual mode on · deploy on en…"))
        }
    }

    @Test fun optionalLiteralImageModeRequiresEveryPathUnconverted() {
        val text = "\"/tmp/a.png\"\n\"/tmp/b.png\""
        for ((body, normal, literal) in listOf(
            Triple(text, SharedAgentComposerEvidence.Assessment.UNAVAILABLE, SharedAgentComposerEvidence.Assessment.RETURN),
            Triple("[Image #4]\n\"/tmp/b.png\"", SharedAgentComposerEvidence.Assessment.UNAVAILABLE, SharedAgentComposerEvidence.Assessment.UNAVAILABLE),
            Triple("[Image #4]\n[Image #5]", SharedAgentComposerEvidence.Assessment.RETURN, SharedAgentComposerEvidence.Assessment.UNAVAILABLE),
        )) {
            fun assess(literalOnly: Boolean) = SharedAgentComposerEvidence.assess("claude", "❯ $body\n────\n? for shortcuts",
                body.substringAfterLast('\n'), text, false, cursorRow = 1, safetyOnly = true, cursorVisible = true,
                literalImagePathsOnly = literalOnly)
            assertEquals(normal, assess(false))
            assertEquals(literal, assess(true))
        }
    }
}
