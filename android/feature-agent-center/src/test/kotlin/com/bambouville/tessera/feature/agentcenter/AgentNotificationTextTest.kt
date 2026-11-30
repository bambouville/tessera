package com.bambouville.tessera.feature.agentcenter

import java.io.File
import java.util.Locale
import javax.xml.parsers.DocumentBuilderFactory
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class AgentNotificationTextTest {
    private val english: Map<String, String> by lazy {
        val nodes = DocumentBuilderFactory.newInstance().newDocumentBuilder()
            .parse(File("src/main/res/values/agent_notifications.xml")).getElementsByTagName("string")
        (0 until nodes.length).associate { index ->
            val node = nodes.item(index)
            node.attributes.getNamedItem("name").nodeValue to node.textContent
        }
    }
    private fun localize(resource: Int, arguments: Array<out Any>): String {
        val name = R.string::class.java.fields.single { it.getInt(null) == resource }.name
        return if (arguments.isEmpty()) english.getValue(name) else String.format(Locale.ENGLISH, english.getValue(name), *arguments)
    }

    private fun row(provider: String = "Claude", title: String? = "Helper", host: String? = "mac mini",
                    provenance: String = "native"): AgentThreadRow = AgentThreadRow(
        key = "notification-thread", title = title.orEmpty(), provider = provider, model = null,
        preview = "DISTINCTIVE PRIVATE PREVIEW", status = "waitingForInput", attention = "needsYou",
        location = "DISTINCTIVE PRIVATE LOCATION", queuedCount = null, isFork = false,
        actionAvailable = true, spawnAvailable = false, forkAvailable = false, host = host.orEmpty(),
        titleProvenance = provenance, titleSeed = "DISTINCTIVE PRIVATE TITLE SEED",
    )

    @Test fun onlyGeneratedNativeAndPinnedTitlesIdentifyTheSession() {
        for (provenance in listOf("placeholder", "prompt", "generated", "native", "pinned", "unknown", "")) {
            val trusted = provenance in listOf("generated", "native", "pinned")
            val row = row(title = "Notification title", provenance = provenance)
            for ((reason, ending) in listOf("input" to "needs attention", "finished" to "just finished", "failed" to "failed")) {
                for (details in listOf(true, false)) {
                    val copy = AndroidAgentAttentionNotifier.text(reason, row, details, ::localize)
                    val session = if (trusted) " “Notification title”" else ""
                    assertEquals(provenance, if (details) "Claude session$session on mac mini $ending" else "Open Tessera to review.", copy.body)
                    assertFalse(copy.body.contains("DISTINCTIVE PRIVATE PREVIEW"))
                    assertFalse(copy.body.contains("DISTINCTIVE PRIVATE TITLE SEED"))
                    assertFalse(copy.body.contains("DISTINCTIVE PRIVATE LOCATION"))
                }
            }
        }
        for ((provenance, title) in listOf("prompt" to "PRIVATE OPENING PROMPT", "placeholder" to "Untitled", "placeholder" to "Claude Code")) {
            val copy = AndroidAgentAttentionNotifier.text("input", row(title = title, provenance = provenance), true, ::localize)
            assertEquals("Claude session on mac mini needs attention", copy.body)
        }
    }

    @Test fun localizationArgumentsAreProviderThenSessionThenHost() {
        for (reason in listOf("input", "finished", "failed")) {
            for ((session, host, expected) in listOf(
                Triple("Helper", "mac mini", listOf("Claude", "Helper", "mac mini")),
                Triple(null, "mac mini", listOf("Claude", "mac mini")),
                Triple("Helper", null, listOf("Claude", "Helper")),
                Triple(null, null, listOf("Claude")),
            )) {
                var calls = 0
                AndroidAgentAttentionNotifier.text(reason, row(title = session, host = host), true) { _, arguments ->
                    calls++
                    assertEquals(expected, arguments.toList())
                    "localized body"
                }
                assertEquals(1, calls)
            }
        }
    }

    @Test fun allKindsUseAllFourCompleteSentences() {
        for ((reason, ending) in listOf("input" to "needs attention", "finished" to "just finished", "failed" to "failed")) {
            val variants = listOf(
                Triple("Helper", "wsl", "Codex session “Helper” on wsl $ending"),
                Triple(null, "wsl", "Codex session on wsl $ending"),
                Triple("Helper", null, "Codex session “Helper” $ending"),
                Triple(null, null, "Codex session $ending"),
            )
            for ((session, host, expected) in variants) {
                val copy = AndroidAgentAttentionNotifier.text(reason, row("Codex", session, host), true, ::localize)
                assertNull(copy.title)
                assertEquals(expected, copy.body)
            }
        }
    }

    @Test fun detailsOffAndPublicVersionKeepGenericTextForEveryKind() {
        for ((reason, title) in listOf("input" to "Agent needs input", "finished" to "Agent finished", "failed" to "Agent failed")) {
            val publicCopy = AndroidAgentAttentionNotifier.publicText(reason, ::localize)
            assertEquals(title, publicCopy.title)
            assertEquals("Open Tessera to review.", publicCopy.body)
            assertEquals(publicCopy, AndroidAgentAttentionNotifier.text(reason, row(), false, ::localize))
            assertEquals(publicCopy, AndroidAgentAttentionNotifier.text(reason, row(provider = " \t\n"), true, ::localize))
        }
    }

    @Test fun labelsStripControlsBidiAndWhitespaceAndCapAtSixtyCharacters() {
        assertEquals("one two", AndroidAgentAttentionNotifier.boundedLabel("  one\n\t\u202Etwo\u0000\u0085\u2066  "))
        assertEquals("a".repeat(59) + "…", AndroidAgentAttentionNotifier.boundedLabel("a".repeat(200)))
        assertEquals("👩🏽‍💻".repeat(59) + "…", AndroidAgentAttentionNotifier.boundedLabel("👩🏽‍💻".repeat(61)))
        val copy = AndroidAgentAttentionNotifier.text("finished", row(title = "Helper\n\t\u202Etitle\u0000", host = " mac\tmini "), true, ::localize)
        assertEquals("Claude session “Helper title” on mac mini just finished", copy.body)
        val long = AndroidAgentAttentionNotifier.text("finished", row(title = "a".repeat(200), host = "h".repeat(200)), true, ::localize)
        assertEquals("Claude session “" + "a".repeat(59) + "…” on " + "h".repeat(59) + "… just finished", long.body)
        val empty = AndroidAgentAttentionNotifier.text("finished", row(title = " \n\t", host = "\u202E\u0000"), true, ::localize)
        assertEquals("Claude session just finished", empty.body)
        assertTrue(AndroidAgentAttentionNotifier.boundedLabel(" \n\t").isEmpty())
    }
}
