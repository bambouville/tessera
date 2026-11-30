package com.bambouville.tessera.feature.agentcenter

import java.io.File
import javax.xml.parsers.DocumentBuilderFactory
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * Every shipped locale provides complete notification sentences with the same
 * positional metadata arguments, alongside the unchanged generic privacy copy.
 */
class AgentNotificationCopyTest {
    private val resources = File("src/main/res")
    private val locales = listOf("de", "es", "fr", "ja", "b+zh+Hans", "b+zh+Hant")

    @Test
    fun englishBodyIsTheContractsContentFreeCopy() {
        val english = strings("values")
        assertEquals(AndroidAgentAttentionNotifier.CONTENT_FREE_BODY, english["agent_notification_body"])
        assertEquals("Agent needs input", english["agent_notification_needs_input"])
        assertEquals("Agent finished", english["agent_notification_finished"])
        assertEquals("Agent failed", english["agent_notification_failed"])
    }

    @Test
    fun everyShippedLanguageTranslatesEveryStringWithMatchingPositionalPlaceholders() {
        val english = strings("values")
        assertEquals(19, english.size)
        for (locale in locales) {
            val localized = strings("values-$locale")
            assertEquals(locale, english.keys, localized.keys)
            for ((key, value) in localized) {
                assertTrue("$locale/$key is blank", value.isNotBlank())
                val placeholders = Regex("%[0-9]+[$]s")
                assertEquals("$locale/$key placeholders", placeholders.findAll(english.getValue(key)).map { it.value }.toList().sorted(),
                    placeholders.findAll(value).map { it.value }.toList().sorted())
                assertTrue("$locale/$key copies the English source", value != english[key])
            }
        }
        // Translations, not copies of the English source.
        assertTrue(locales.all { strings("values-$it")["agent_notification_body"] != english["agent_notification_body"] })
    }

    @Test
    fun everyPercentIsAPositionalStringArgumentAndArgumentFreeCopyHasNone() {
        val placeholders = Regex("%[1-9][0-9]*[$]s")
        val argumentFreeKeys = setOf("agent_notification_channel_name", "agent_notification_channel_description",
            "agent_notification_needs_input", "agent_notification_finished", "agent_notification_failed",
            "agent_notification_body", "agent_notification_review")
        val directories = resources.listFiles().orEmpty().filter { File(it, "agent_notifications.xml").isFile }
        assertTrue("notification resources missing", directories.isNotEmpty())
        for (directory in directories) {
            for ((key, value) in strings(directory.name)) {
                assertFalse("${directory.name}/$key has a non-positional percent", placeholders.replace(value, "").contains('%'))
                if (key in argumentFreeKeys) {
                    assertFalse("${directory.name}/$key takes no arguments", value.contains('%'))
                }
            }
        }
    }

    private fun strings(directory: String): Map<String, String> {
        val file = File(resources, "$directory/agent_notifications.xml")
        assertTrue("missing ${file.path}", file.isFile)
        val nodes = DocumentBuilderFactory.newInstance().newDocumentBuilder().parse(file)
            .getElementsByTagName("string")
        return (0 until nodes.length).associate { index ->
            val node = nodes.item(index)
            node.attributes.getNamedItem("name").nodeValue to node.textContent
        }
    }
}
