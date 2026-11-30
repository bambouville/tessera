package com.bambouville.tessera.feature.artifacts

import android.os.SystemClock
import android.util.Log
import androidx.test.ext.junit.runners.AndroidJUnit4
import com.bambouville.tessera.core.bridge.*
import kotlinx.coroutines.*
import kotlinx.coroutines.flow.MutableStateFlow
import org.junit.Assert.*
import org.junit.Test
import org.junit.runner.RunWith

/** Debug-build measurement entry point. No network, process execution, or file writes. */
@RunWith(AndroidJUnit4::class)
class ChangesetRowsBenchmarkTest {
    @Test fun measureNinetySixKiBAndFortyThousandLinesFromBytesToPublishedRows(): Unit = runBlocking(Dispatchers.Default) {
        // Warm the JNI loader separately from parsing/rendering measurements.
        SharedChangesetReview.diffPage("diff --git a/warm b/warm\nold mode 100644\nnew mode 100755\n".encodeToByteArray())
        val first = buildString {
            append("diff --git a/page b/page\nnew file mode 100644\n--- /dev/null\n+++ b/page\n@@ -0,0 +1,400 @@\n")
            repeat(399) { append("+${"x".repeat(240)}\n") }
            append("+"); append("x".repeat(98304 - length - 1)); append("\n")
        }.encodeToByteArray()
        assertEquals(98304, first.size)
        val published = MutableStateFlow<ChangesetRenderedRows?>(null)
        val start = SystemClock.elapsedRealtimeNanos()
        val page = SharedChangesetReview.diffPage(first)
        val loaded = changesetAppendPage(null, page)
        val rendered = changesetRenderRows(loaded, false, emptySet())
        withContext(Dispatchers.Main.immediate) { published.value = rendered }
        val firstMillis = (SystemClock.elapsedRealtimeNanos() - start) / 1_000_000.0
        assertTrue(loaded.file.complete)

        val bytes = buildString {
            append("diff --git a/large b/large\n--- a/large\n+++ b/large\n")
            repeat(20000) { i -> val n = i * 10 + 1; append("@@ -$n +$n @@\n-old-$i\n+new-$i\n") }
        }.encodeToByteArray()
        var assembled: ChangesetLoadedFile? = null
        var offset = 0L
        var pages = 0
        val fullStart = SystemClock.elapsedRealtimeNanos()
        do {
            val end = minOf(bytes.size.toLong(), offset + SharedChangesetReview.MAXIMUM_BYTES).toInt()
            val window = bytes.copyOfRange(offset.toInt(), end)
            val evidence = ChangesetCheckedDiff("working", offset, null, null, byteArrayOf(), byteArrayOf(), null, null,
                byteArrayOf(), byteArrayOf(), window, end < bytes.size, null)
            val next = changesetWindowPage(evidence, assembled)
            assertFalse("fixture hunks must fit", next.requiresLargerWindow)
            assembled = changesetAppendPage(assembled, next)
            val rows = changesetRenderRows(assembled, false, emptySet())
            withContext(Dispatchers.Main.immediate) { published.value = rows }
            pages++
            offset = assembled.nextOffset ?: break
        } while (true)
        val fullMillis = (SystemClock.elapsedRealtimeNanos() - fullStart) / 1_000_000.0
        val final = checkNotNull(assembled)
        assertTrue(final.file.complete); assertEquals(40000, final.file.hunks.sumOf { it.lines.size })
        Log.i("ChangesetRowsBenchmark", "96KiB bytes->published rows: ${firstMillis}ms; 40k lines/$pages pages: ${fullMillis}ms; rows=${final.changes.rows.size}")
        Unit
    }
}
