package com.bambouville.tessera.feature.artifacts

import com.bambouville.tessera.core.bridge.*
import java.io.File
import org.junit.Assert.*
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder

class ChangesetStateFileTest {
    @get:Rule val temporary = TemporaryFolder()
    @Test fun readerPlaceAndDraftBytesSurviveAndOlderWritesCannotReplaceNewer() {
        val path = ChangesetBytes(byteArrayOf(0xff.toByte(), 10))
        val anchor = ChangesetAnchor(path = path, side = "old", startLine = 2, endLine = 2, quotedLines = listOf(ChangesetBytes("old\r")))
        val state = ChangesetReviewState(file = path, drafts = listOf(ChangesetDraft(ChangesetComment("draft", anchor, "comment"), true)),
            selection = anchor, composer = true, composerText = "unfinished\ncomment", selectionOutdated = true,
            viewport = anchor, protectedViewport = anchor, viewportOffset = 13, listRow = 4, wrap = true, split = true, full = true, compareRef = "refs/heads/feature", compareSwapped = true, overall = "note", viewed = mapOf(path to "signature"),
            parked = mapOf(ChangesetBytes("other.kt") to ChangesetParkedComposer(anchor, "parked\ncomment", outdated = true, signature = "sig")))
        val file = ChangesetStateFile(File(temporary.root, "reviews"))
        file.save("key", state, 2, "host", path); file.save("key", ChangesetReviewState(), 1)
        val restored = file.load("key", "host", path)
        assertTrue(file.load("key", "another-host", path).drafts.isEmpty())
        assertEquals(state.drafts, restored.drafts); assertEquals(anchor, restored.viewport); assertEquals(anchor, restored.protectedViewport)
        assertEquals(anchor, restored.selection); assertTrue(restored.composer)
        assertEquals("unfinished\ncomment", restored.composerText); assertTrue(restored.selectionOutdated)
        assertEquals(path, restored.file); assertEquals(13, restored.viewportOffset); assertEquals(4, restored.listRow)
        assertEquals(state.viewed, restored.viewed); assertEquals(true, restored.wrap)
        assertTrue(restored.compareSwapped); assertEquals(state.compareRef, restored.compareRef)
        assertTrue(restored.full); assertTrue(restored.split); assertEquals("note", restored.overall)
        assertEquals(state.parked, restored.parked)
        file.remove("key", 3); assertTrue(file.load("key").drafts.isEmpty())
    }
    @Test fun legacyStateWithoutComposerLoadsAndOversizedComposerIsRejected() {
        val directory = File(temporary.root, "reviews").also { it.mkdirs() }
        val file = ChangesetStateFile(directory)
        file.save("legacy", ChangesetReviewState())
        val jsonFile = File(directory, "legacy.json")
        val json = org.json.JSONObject(jsonFile.readText())
        json.remove("compareSwapped"); json.remove("selection"); json.remove("composer"); json.remove("composerText"); json.remove("selectionOutdated")
        jsonFile.writeText(json.toString())
        assertFalse(file.load("legacy").compareSwapped)
        assertFalse(file.load("legacy").composer)
        assertNull(file.load("legacy").selection)
        json.remove("parked"); jsonFile.writeText(json.toString())
        assertTrue(file.load("legacy").parked.isEmpty())
        // An unfinished comment past the 16 KiB comment limit restores as the
        // editor saved it; only past what the editor takes is a file refused.
        val anchor = ChangesetAnchor(path = ChangesetBytes("a.kt"), startLine = 1, endLine = 1, quotedLines = listOf(ChangesetBytes("x")))
        val long = "x".repeat(20_000)
        file.save("long", ChangesetReviewState(composer = true, composerText = long,
            parked = mapOf(ChangesetBytes("b.kt") to ChangesetParkedComposer(anchor, long, outdated = false, signature = null))))
        assertEquals(long, file.load("long").composerText)
        assertEquals(long, file.load("long").parked[ChangesetBytes("b.kt")]?.text)
        json.put("composerText", "x".repeat(CHANGESET_COMPOSER_BYTES + 1))
        jsonFile.writeText(json.toString())
        assertThrows(java.io.IOException::class.java) { file.load("legacy") }
    }

    @Test fun manyValidParkedCommentsDoNotPreventNewerReviewStateFromSaving() {
        val file = ChangesetStateFile(File(temporary.root, "reviews"))
        val text = "x".repeat(14 * 1024)
        val parked = (1..20).associate { number ->
            val path = ChangesetBytes("file-$number.kt")
            path to ChangesetParkedComposer(ChangesetAnchor(path = path, startLine = 1, endLine = 1,
                quotedLines = listOf(ChangesetBytes("line"))), text)
        }
        file.save("large", ChangesetReviewState(parked = parked), generation = 1)
        val viewed = mapOf(ChangesetBytes("file-1.kt") to "revision")
        file.save("large", ChangesetReviewState(parked = parked, viewed = viewed, overall = "new note"), generation = 2)
        val restored = file.load("large")
        assertEquals(parked, restored.parked)
        assertEquals(viewed, restored.viewed)
        assertEquals("new note", restored.overall)
    }

    @Test fun exhaustedParkingBudgetKeepsSavedTextAndAllowsOtherChangesToSave() {
        val file = ChangesetStateFile(File(temporary.root, "reviews"), parkedByteLimit = 1_024)
        fun parked(path: ChangesetBytes, text: String) = ChangesetParkedComposer(
            ChangesetAnchor(path = path, startLine = 1, endLine = 1, quotedLines = listOf(ChangesetBytes("x"))), text)
        val a = ChangesetBytes("first")
        val b = ChangesetBytes("second")
        val earlier = mapOf(a to parked(a, "kept"))
        assertTrue(file.save("review", ChangesetReviewState(parked = earlier)))
        assertFalse(file.save("review", ChangesetReviewState(parked = earlier + (b to parked(b, "x".repeat(2_000))), overall = "new note")))
        val restored = file.load("review")
        assertEquals("new note", restored.overall)
        assertEquals(earlier, restored.parked)
    }

    @Test fun absentStateIsWritableButReadFailureFencesReplacementUntilPublishedRestore() {
        val directory = File(temporary.root, "reviews")
        val disk = ChangesetStateFile(directory)
        assertEquals(ChangesetReviewState(), disk.load("absent"))
        val saved = ChangesetReviewState(composerText = "keep my draft")
        disk.save("key", saved, 1)
        val path = File(directory, "key.json")
        val bytes = path.readBytes()
        var unavailable = true
        val file = ChangesetStateFile(directory, readBytes = {
            if (unavailable) throw java.io.IOException("temporarily locked")
            it.readBytes()
        })
        assertThrows(java.io.IOException::class.java) { file.load("key") }
        assertThrows(java.io.IOException::class.java) { file.save("key", ChangesetReviewState(), 2) }
        assertArrayEquals(bytes, path.readBytes())
        // Another tree's state is independent of the unreadable key.
        file.save("other", ChangesetReviewState(overall = "other"), 3)
        unavailable = false
        assertEquals(saved, file.load("key"))
        assertThrows(java.io.IOException::class.java) { file.save("key", ChangesetReviewState(), 4) }
        file.resumeWrites("key", 5)
        file.save("key", ChangesetReviewState(), 4) // stale pre-restore debounce
        assertArrayEquals(bytes, path.readBytes())
        file.save("key", saved.copy(composerText = "new edit"), 6)
        assertEquals("new edit", file.load("key").composerText)
    }

    @Test fun statFailureIsNotAbsenceAndExplicitDiscardCanRemoveFencedState() {
        val directory = File(temporary.root, "reviews")
        ChangesetStateFile(directory).save("key", ChangesetReviewState(composerText = "keep"))
        val file = ChangesetStateFile(directory, attributes = { throw SecurityException("temporarily denied") })
        assertThrows(java.io.IOException::class.java) { file.load("key") }
        assertThrows(java.io.IOException::class.java) { file.save("key", ChangesetReviewState()) }
        file.remove("key", 1)
        assertFalse(File(directory, "key.json").exists())
    }

    @Test fun unconfirmedDeliveryGateSurvivesPersistenceAndExplicitAcknowledgement() {
        val file = ChangesetStateFile(File(temporary.root, "reviews"))
        val pending = ChangesetReviewState(composerText = "keep", deliveryUnconfirmed = true)
        file.save("key", pending, 1)
        val restored = file.load("key")
        assertTrue(restored.deliveryUnconfirmed)
        assertEquals("keep", restored.composerText)
        file.save("key", restored.copy(deliveryUnconfirmed = false), 2)
        assertFalse(file.load("key").deliveryUnconfirmed)
    }

}
