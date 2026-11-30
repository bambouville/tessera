package com.bambouville.tessera.feature.artifacts

import com.bambouville.tessera.core.bridge.*
import com.bambouville.tessera.files.ChangesetExec
import com.bambouville.tessera.files.ChangesetExecResult
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.delay
import kotlinx.coroutines.sync.Semaphore
import kotlinx.coroutines.sync.withPermit

/** Shell-only fake: never executes a process or contacts a host. Every command costs >= 40 virtual ms. */
internal class ChangesetDelayedExec(
    fileCount: Int = 6, untrackedCount: Int = 1, transportConcurrency: Int = Int.MAX_VALUE,
    generated: Boolean = false, private val conflict: Boolean = false, val changedLines: Int = 2, val syntheticLines: Int = 0,
    val singleHunkLines: Int = 0, val trailingHunks: Int = 0,
    private val insertFirstLineOnChange: Boolean = false,
) : ChangesetExec {
    data class Call(val operation: String, val path: ChangesetBytes? = null, val paths: List<ChangesetBytes> = emptyList(),
        val checked: Boolean = false, val offset: Long = 0)
    val root = ChangesetBytes("/fixture/changeset-speed")
    var head = "a".repeat(40)
    val base = "b".repeat(40)
    val paths = (0 until fileCount).map { ChangesetBytes(if (generated && it == 0) "pnpm-lock.yaml" else "file-${fileCount - it}.kt") }
    private val tracked = paths.take(fileCount - untrackedCount)
    val calls = mutableListOf<Call>()
    val completed = mutableListOf<Call>()
    val events = mutableListOf<Pair<String, Call>>()
    var onStarted: (Call) -> Unit = {}
    var onCompleted: (Call) -> Unit = {}
    var latency: (Call) -> Long = { 40L }
    var holdWorktrees = false
    val worktreeGate = CompletableDeferred<Unit>()
    var peak = 0; private set
    var inFlight = 0; private set
    var returnedPatchBytes = 0; private set
    var version = 0
    var versionedPath: ChangesetBytes? = null
    private fun versionFor(path: ChangesetBytes, value: Int = version) =
        if (versionedPath == null || versionedPath == path) value else 0
    var failOperation: String? = null
    var holdLocatesAfter: Int? = null
    val locateGate = CompletableDeferred<Unit>()
    var holdChecked = false
    val checkedGate = CompletableDeferred<Unit>()
    var holdDiffs = false
    var holdPrefetch = false
    var cappedContents = false
    var contentsOverride: ByteArray? = null
    var attributeVersion: Int? = null
    var linkedWorktree = false
    val diffGate = CompletableDeferred<Unit>()
    var capBatchAbove = Int.MAX_VALUE
    private var locates = 0
    private val transport = Semaphore(transportConcurrency)

    fun status(version: Int = this.version) = (paths.joinToString("") { path ->
        if (conflict && path == paths.first()) "u UU N... 100644 100644 100644 100644 $head $head $head ${path.text}\u0000"
        else if (path in tracked && singleHunkLines > 0 && trailingHunks == 0)
            "1 A. N... 000000 100644 100644 ${"0".repeat(40)} $head ${path.text}\u0000"
        else if (path in tracked) "1 ${if (versionFor(path, version) == 0) ".M" else "M."} N... 100644 100644 100644 $head $head ${path.text}\u0000"
        else "? ${path.text}\u0000"
    } + (attributeVersion?.let { "1 .M N... 100644 100644 100644 $head $head nested/.gitattributes\u0000" } ?: "")).encodeToByteArray()
    private val contentCache = mutableMapOf<Int, ByteArray>()
    private val patchCache = mutableMapOf<Pair<ChangesetBytes, Int>, ByteArray>()
    private fun insertsFirstLine(version: Int) = insertFirstLineOnChange && version != 0
    private fun addedLineCount(version: Int) = singleHunkLines + if (insertsFirstLine(version)) 1 else 0
    private fun addedLines(version: Int) = sequence {
        if (insertsFirstLine(version)) yield("inserted")
        val lineVersion = if (insertFirstLineOnChange) 0 else version
        for (line in 1..singleHunkLines) yield("line-$lineVersion-$line")
    }
    fun content(version: Int = this.version) = contentCache.getOrPut(version) { (if (singleHunkLines > 0)
        addedLines(version).joinToString("\n", postfix = "\n")
        else if (version == 0) "new\n" else "new-B\n").encodeToByteArray() }
    fun hash(version: Int = this.version): ByteArray {
        val value = content(version)
        val digest = java.security.MessageDigest.getInstance("SHA-1")
        digest.update("blob ${value.size}\u0000".encodeToByteArray())
        return ("TESSERA_FP_V2\n-rw-r--r--\n" + digest.digest(value).joinToString("") { "%02x".format(it.toInt() and 255) } + "\n").encodeToByteArray()
    }
    fun patch(path: ChangesetBytes, version: Int = this.version): ByteArray = patchCache.getOrPut(path to version) { buildString {
        append("diff --git a/${path.text} b/${path.text}\n")
        if (singleHunkLines > 0 && trailingHunks == 0) append("new file mode 100644\n--- /dev/null\n")
        else append("--- a/${path.text}\n")
        append("+++ b/${path.text}\n")
        if (singleHunkLines > 0) {
            append("@@ -0,0 +1,${addedLineCount(version)} @@\n")
            for (line in addedLines(version)) append("+$line\n")
            repeat(trailingHunks) { index ->
                val n = singleHunkLines + (index + 1) * 10
                append("@@ -$n +$n @@\n-old-tail-$index\n+new-tail-$index\n")
            }
        } else if (syntheticLines > 0) {
            // Many separated hunks exercise every continuation boundary and positional ID.
            repeat(syntheticLines / 2) { index ->
                val n = index * 10 + 1
                append("@@ -$n +$n @@\n-old-$index\n+new-$index\n")
            }
        } else if (path in tracked) append("@@ -1 +1 @@\n-old\n+${if (version == 0) "new" else "new-B"}\n")
        else append("@@ -0,0 +1 @@\n+new\n")
    }.encodeToByteArray() }

    fun clear() { check(inFlight == 0); calls.clear(); completed.clear(); events.clear(); peak = 0; locates = 0; returnedPatchBytes = 0 }
    private fun paths(shell: String): List<ChangesetBytes> = Regex("review_path_\\d+=\\$\\(printf '([^']*)'").findAll(shell).map { match ->
        val bytes = Regex("\\\\([0-7]{3})").findAll(match.groupValues[1]).map { it.groupValues[1].toInt(8).toByte() }.toList().toByteArray()
        ChangesetBytes(bytes)
    }.toList()
    private fun path(shell: String): ChangesetBytes? = Regex("review_path=\\$\\(printf '([^']*)'").find(shell)?.let { match ->
        ChangesetBytes(Regex("\\\\([0-7]{3})").findAll(match.groupValues[1]).map { it.groupValues[1].toInt(8).toByte() }.toList().toByteArray())
    }
    private fun pForPrefetch(call: Call) = call.path != paths.last()
    private fun hex(bytes: ByteArray): String {
        val digits = "0123456789abcdef"
        return CharArray(bytes.size * 2).also { out -> bytes.forEachIndexed { index, byte ->
            val value = byte.toInt() and 255
            out[index * 2] = digits[value ushr 4]; out[index * 2 + 1] = digits[value and 15]
        } }.concatToString()
    }

    override suspend fun run(shell: String, maximumBytes: Int): ChangesetExecResult = transport.withPermit {
        val batch = paths(shell)
        val pageVersion = if ("TESSERA_DIFF_PAGE_V3" in shell) "TESSERA_DIFF_PAGE_V3" else "TESSERA_DIFF_PAGE_V2"
        val paged = pageVersion in shell
        val operation = when {
            "review_candidates()" in shell -> "pollStamp"
            "rev-parse --path-format=absolute --show-toplevel" in shell -> "locate"
            "worktree list --porcelain -z" in shell -> "worktrees"
            paged -> if ("no-index" in shell) "untrackedDiff" else "diff"
            batch.isNotEmpty() && "review_all_regular" in shell -> "fingerprints"
            "hash-object --no-filters --" in shell -> "fingerprint"
            "status --porcelain=v2 -z --branch" in shell -> "status"
            "--no-index --numstat -z" in shell -> if (batch.isEmpty()) "untrackedNumstat" else "untrackedNumstats"
            "--numstat -z" in shell -> "numstat"
            "--unified=" in shell -> if (batch.isEmpty()) "diff" else "diffs"
            "cat-file blob " in shell || "cat --" in shell -> "content"
            "merge-base " in shell -> "mergeBase"
            "rev-list --count " in shell -> "commitCount"
            "symbolic-ref --quiet refs/remotes/origin/HEAD" in shell -> "defaultBranch"
            "for-each-ref --format=" in shell -> "branches"
            else -> error("unrecognized changeset operation")
        }
        val pageFields = if (paged) shell.substringAfter("$pageVersion\\n").split("\\n") else emptyList()
        // Status and numstat are read as list pages (TESSERA_LIST_PAGE_V1).
        val listOffset = Regex("review_list_capture (\\d+) ").find(shell)?.groupValues?.get(1)?.toLong()
        val offset = if (paged) pageFields[1].toLong() else listOffset ?: 0L
        val checked = "review_before=\$review_capture_value" in shell
        val call = Call(operation, path(shell), batch, checked, offset)
        calls += call; inFlight++; peak = maxOf(peak, inFlight)
        try {
            events += "start" to call; onStarted(call)
            if (holdChecked && checked) checkedGate.await()
            val beforeVersion = version; val beforeHead = head
            if (operation == "locate") {
                locates++; if (holdLocatesAfter?.let { locates > it } == true) locateGate.await()
            }
            if (holdDiffs && operation == "diffs" || holdPrefetch && checked && pForPrefetch(call)) diffGate.await()
            if (operation == "worktrees" && holdWorktrees) worktreeGate.await()
            delay(latency(call))
            if (operation == failOperation) throw ChangesetReadFailure("fixture failure")
            val p = call.path ?: paths.first()
            val body = when (operation) {
                "pollStamp" -> java.security.MessageDigest.getInstance("SHA-256")
                    .digest("$version/$head/$linkedWorktree/$attributeVersion".encodeToByteArray()).let { (hex(it) + "\n").encodeToByteArray() }
                "locate" -> "${root.text}\u0000${root.text}/.git\u0000${root.text}/.git\u0000feature/speed\u0000$head\u0000".encodeToByteArray()
                "worktrees" -> ("worktree ${root.text}\u0000HEAD $head\u0000branch refs/heads/feature/speed\u0000\u0000" +
                    if (linkedWorktree) "worktree ${root.text}/.worktrees/fix\u0000HEAD $base\u0000branch refs/heads/fix\u0000\u0000" else "").encodeToByteArray()
                "status" -> status()
                "numstat" -> tracked.joinToString("") { "${if (singleHunkLines > 0) addedLineCount(versionFor(it)) else changedLines / 2}\t${if (singleHunkLines > 0) 0 else changedLines / 2}\t${it.text}\u0000" }.encodeToByteArray()
                // Git's real shape for an untracked file: a rename from /dev/null.
                "untrackedNumstat", "untrackedNumstats" -> (batch.ifEmpty { listOf(p) }).joinToString("") { "${maxOf(1, singleHunkLines)}\t0\t\u0000/dev/null\u0000${it.text}\u0000" }.encodeToByteArray()
                "fingerprint" -> hash()
                "fingerprints" -> batch.joinToString("") {
                    hex(if (it.text == "nested/.gitattributes") "TESSERA_FP_V2\n-rw-r--r--\n${attributeVersion}\n".encodeToByteArray() else hash(versionFor(it))) + "\n"
                }.encodeToByteArray()
                "diffs" -> batch.fold(byteArrayOf()) { bytes, item -> bytes + patch(item, versionFor(item, beforeVersion)) }
                "diff", "untrackedDiff" -> if (call.path == null) tracked.fold(byteArrayOf()) { bytes, item -> bytes + patch(item) } else patch(p, versionFor(p, beforeVersion))
                "content" -> if ("cat-file blob " in shell) "old\n".encodeToByteArray() else contentsOverride ?: content(versionFor(p, beforeVersion))
                "branches" -> "refs/heads/main\u0000$base\u0000\u0000\n".encodeToByteArray()
                "defaultBranch" -> "refs/heads/main\n".encodeToByteArray()
                "mergeBase" -> "$base\n".encodeToByteArray()
                "commitCount" -> "3\n".encodeToByteArray()
                else -> error(operation)
            }
            if (operation == "diffs") returnedPatchBytes += minOf(body.size, maximumBytes - 64)
            completed += call; events += "complete" to call; onCompleted(call)
            val listFrame = if (listOffset != null) changesetListFrame(shell, body) else null
            val wire = if (listFrame != null) listFrame else if (paged) {
                val cap = (maximumBytes - 8192 * 16 - 256) / 2
                val window = body.drop(offset.toInt()).take(cap).toByteArray()
                returnedPatchBytes += window.size
                val next = Regex("(?m)^@@ ").findAll(body.decodeToString()).map { it.range.first }.firstOrNull { it >= offset + cap } ?: -1
                val scoped = status(beforeVersion).decodeToString().split('\u0000').firstOrNull { it.endsWith(" ${p.text}") }?.let { "$it\u0000".encodeToByteArray() } ?: byteArrayOf()
                val after = status().decodeToString().split('\u0000').firstOrNull { it.endsWith(" ${p.text}") }?.let { "$it\u0000".encodeToByteArray() } ?: byteArrayOf()
                val evidence = if (checked) listOf("$beforeHead\n".encodeToByteArray(), "$head\n".encodeToByteArray(), hash(versionFor(p, beforeVersion)), hash(versionFor(p)), byteArrayOf(), byteArrayOf(), scoped, after)
                    else List(8) { byteArrayOf() }
                val prefix = if (pageVersion == "TESSERA_DIFF_PAGE_V3") listOf(java.util.zip.Adler32().apply {
                    update(body, 0, minOf(offset.toInt(), body.size))
                }.value.toString()) else emptyList()
                (listOf(pageVersion, pageFields[0], offset.toString(), body.size.toString(), next.toString()) + prefix + evidence.map(::hex) + hex(window)).joinToString("\n", postfix = "\n").encodeToByteArray()
            } else {
                val cap = maximumBytes - 64
                val capped = batch.size > capBatchAbove || body.size > cap || cappedContents && operation == "content"
                if (capped) body.copyOf(cap + 64) else body + "\nTESSERA_CHANGESET_EXIT:0\n".encodeToByteArray()
            }
            ChangesetExecResult(wire, byteArrayOf(), 0)
        } finally { inFlight-- }
    }
}
