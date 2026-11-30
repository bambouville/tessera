package com.bambouville.tessera.feature.artifacts

import com.bambouville.tessera.design.ChangesetReviewDelivery

import android.graphics.Color
import android.os.Bundle
import androidx.activity.ComponentActivity
import androidx.activity.compose.setContent
import androidx.activity.enableEdgeToEdge
import androidx.compose.foundation.layout.*
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.runtime.*
import androidx.compose.ui.Modifier
import androidx.compose.ui.unit.dp
import com.bambouville.tessera.core.bridge.*
import com.bambouville.tessera.design.TesseraTheme
import com.bambouville.tessera.files.ChangesetExec
import com.bambouville.tessera.files.ChangesetExecResult
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext

/** Debug only. Every byte comes from this fixture; no host registry or connection is reachable. */
enum class ChangesetHarnessScene {
    List, File, Split, Full, LargeDiff, ReplacementDiff, Clean, Comparing, Generated, Oversized, Binary, Rename, Delete, Mode, Submodule,
    Removed, Failed, Loading, Live, Outdated, NoAgent, ReadOnly, NoRepository, Detached, BranchChanged, Conflict, Untracked,
    /** A list past the listed-entry cap: "N of M files" and "N more files not shown". */
    ListCapped,
    /** As [File], but main is strictly ahead of the checked-out branch: their merge base is HEAD,
     * so main...HEAD has no commits and only the swapped HEAD...main has any. */
    Behind,
}

/** The request one status/numstat list page is read with (the ABI bounds a page's wire). */
internal fun changesetListRequest(request: ChangesetCommandRequest, offset: Long = 0) =
    request.copy(offset = offset, maximumBytes = SharedChangesetReview.MAXIMUM_LIST_PAGE_BYTES)

/** Host-free TESSERA_LIST_PAGE_V1 frame for a list-page [shell] over the producer's whole
 * [output], as review_list_capture prints it: the window at the shell's offset/cap, total
 * bytes, the whole output's entry count on the first page (-1 later) and the Adler-32 of
 * the bytes before the window. Null when [shell] is not a list page. */
internal fun changesetListFrame(shell: String, output: ByteArray): ByteArray? {
    val match = Regex("review_list_capture (\\d+) (\\d+) ([sn]) review_produce").find(shell) ?: return null
    val offset = match.groupValues[1].toInt(); val cap = match.groupValues[2].toInt(); val status = match.groupValues[3] == "s"
    val start = minOf(offset, output.size)
    val window = output.copyOfRange(start, minOf(output.size, start + cap))
    val checksum = java.util.zip.Adler32().apply { update(output, 0, start) }.value
    val entries = if (offset == 0) changesetListEntries(output, status).toString() else "-1"
    val digits = "0123456789abcdef"
    val hex = CharArray(window.size * 2).also { out -> window.forEachIndexed { index, byte ->
        val value = byte.toInt() and 255
        out[index * 2] = digits[value ushr 4]; out[index * 2 + 1] = digits[value and 15]
    } }.concatToString()
    return "TESSERA_LIST_PAGE_V1\n${if (status) "status" else "numstat"}\n$offset\n${output.size}\n$entries\n$checksum\n$hex\n".encodeToByteArray()
}

/** Entries the capture's awk counts: status "#" headers are not entries and a "2" record
 * owns the next; a numstat record with an empty third field (a rename) owns the next two. */
internal fun changesetListEntries(output: ByteArray, status: Boolean): Int {
    var entries = 0; var pending = 0; var index = 0
    while (index < output.size) {
        var end = index
        while (end < output.size && output[end] != 0.toByte()) end++
        if (end == output.size) break
        if (pending > 0) pending--
        else if (end > index) {
            val first = output[index].toInt()
            if (status) { if (first == '2'.code) pending = 1; if (first != '#'.code) entries++ }
            else {
                var tabs = 0; var third = false
                for (at in index until end) { if (tabs < 2) { if (output[at] == 9.toByte()) tabs++ } else third = true }
                if (tabs == 2 && !third) pending = 2
                entries++
            }
        }
        index = end + 1
    }
    return entries
}
internal class ChangesetCannedExec(val scene: ChangesetHarnessScene = ChangesetHarnessScene.File) : ChangesetExec {
    val root = ChangesetBytes("/fixture/repo")
    private val responses = mutableMapOf<String, ByteArray>()
    private val fingerprintBatches = mutableMapOf<String, Int>()
    private val pages = mutableMapOf<String, ChangesetCommandRequest>()
    private val lists = mutableMapOf<String, ByteArray>()
    private var fixtureStatus = byteArrayOf()
    private fun signature(changed: Boolean = this.changed): ByteArray {
        val value = if (changed) "changed\n".encodeToByteArray() else new
        val digest = java.security.MessageDigest.getInstance("SHA-1")
        digest.update("blob ${value.size}\u0000".encodeToByteArray())
        return ("TESSERA_FP_V2\n-rw-r--r--\n" + hex(digest.digest(value)) + "\n").encodeToByteArray()
    }
    private fun hex(bytes: ByteArray): String {
        val digits = "0123456789abcdef"
        return CharArray(bytes.size * 2).also { out -> bytes.forEachIndexed { index, byte ->
            val value = byte.toInt() and 255
            out[index * 2] = digits[value ushr 4]; out[index * 2 + 1] = digits[value and 15]
        } }.concatToString()
    }
    val commands: MutableList<String> = java.util.Collections.synchronizedList(mutableListOf<String>())
    var reads = 0
    var writes = 0
    var failWrite = false
    var changed = false
    val head = "a".repeat(40)
    val base = "b".repeat(40)
    val chosen = "c".repeat(40)
    val chosenPath = ChangesetBytes("src/chosenOnly.kt")
    val path = ChangesetBytes(if (scene == ChangesetHarnessScene.Generated) "pnpm-lock.yaml" else "src/rateLimit.kt")
    val patch: ByteArray by lazy { when (scene) {
        ChangesetHarnessScene.LargeDiff -> buildString {
            append("diff --git a/${path.text} b/${path.text}\nnew file mode 100644\n--- /dev/null\n+++ b/${path.text}\n@@ -0,0 +1,40000 @@\n")
            repeat(40000) { append("+line-${it + 1}\n") }
        }
        ChangesetHarnessScene.ReplacementDiff -> buildString {
            append("diff --git a/${path.text} b/${path.text}\n--- a/${path.text}\n+++ b/${path.text}\n@@ -1,3500 +1,3500 @@\n")
            repeat(3500) { append("-old-${it + 1}-${"x".repeat(64)}\n") }
            repeat(3500) { append("+new-${it + 1}-${"x".repeat(64)}\n") }
        }
        ChangesetHarnessScene.Binary -> "diff --git a/${path.text} b/${path.text}\nindex $base..$head 100644\nBinary files a/${path.text} and b/${path.text} differ\n"
        ChangesetHarnessScene.Rename -> "diff --git a/src/oldLimit.kt b/${path.text}\nsimilarity index 100%\nrename from src/oldLimit.kt\nrename to ${path.text}\n"
        ChangesetHarnessScene.Untracked -> "diff --git a/${path.text} b/${path.text}\nnew file mode 100644\n--- /dev/null\n+++ b/${path.text}\n@@ -0,0 +1,3 @@\n+fun limit() {\n+    return 2\n+}\n"
        ChangesetHarnessScene.Delete -> "diff --git a/${path.text} b/${path.text}\ndeleted file mode 100644\n--- a/${path.text}\n+++ /dev/null\n@@ -1,3 +0,0 @@\n-fun limit() {\n-    return 1\n-}\n"
        ChangesetHarnessScene.Mode -> "diff --git a/${path.text} b/${path.text}\nold mode 100644\nnew mode 100755\n"
        ChangesetHarnessScene.Submodule -> "diff --git a/${path.text} b/${path.text}\nindex $base..$head 160000\n--- a/${path.text}\n+++ b/${path.text}\n@@ -1 +1 @@\n-Subproject commit $base\n+Subproject commit $head\n"
        else -> "diff --git a/${path.text} b/${path.text}\n--- a/${path.text}\n+++ b/${path.text}\n@@ -1,3 +1,3 @@\n fun limit() {\n-    return 1\n+    return 2\n }\n"
    }.encodeToByteArray() }
    val old = (if (scene == ChangesetHarnessScene.ReplacementDiff) (1..3500).joinToString("") { "old-$it-${"x".repeat(64)}\n" }
        else if (scene == ChangesetHarnessScene.LargeDiff) "" else if (scene in setOf(ChangesetHarnessScene.Rename, ChangesetHarnessScene.Mode)) "fun limit() {\n    return 2\n}\n" else "fun limit() {\n    return 1\n}\n").encodeToByteArray()
    val new = (if (scene == ChangesetHarnessScene.ReplacementDiff) (1..3500).joinToString("") { "new-$it-${"x".repeat(64)}\n" }
        else if (scene == ChangesetHarnessScene.LargeDiff) (1..40000).joinToString("") { "line-$it\n" }
        else "fun limit() {\n    return 2\n}\n").encodeToByteArray()
    private fun put(request: ChangesetCommandRequest, body: ByteArray) { responses[SharedChangesetReview.command(request).shell] = body }
    /** Status and numstat are read as list pages; the fixtures fit the first page. */
    private fun putList(request: ChangesetCommandRequest, body: ByteArray) { lists[SharedChangesetReview.command(changesetListRequest(request)).shell] = body }
    fun prepare() {
        val branch = when (scene) { ChangesetHarnessScene.Detached -> "HEAD"; ChangesetHarnessScene.BranchChanged -> "fix/next"; else -> "feature/rate-limit" }
        val repository = "${root.text}\u0000${root.text}/.git\u0000${root.text}/.git\u0000$branch\u0000$head\u0000".encodeToByteArray()
        val worktrees = "worktree ${root.text}\u0000HEAD $head\u0000branch refs/heads/feature/rate-limit\u0000\u0000worktree ${root.text}/.worktrees/fix\u0000HEAD $base\u0000branch refs/heads/fix\u0000\u0000".encodeToByteArray()
        val status = when (scene) {
            ChangesetHarnessScene.Clean -> ""
            ChangesetHarnessScene.LargeDiff -> "1 A. N... 000000 100644 100644 ${"0".repeat(40)} $head ${path.text}\u0000"
            ChangesetHarnessScene.Untracked -> "? ${path.text}\u0000"
            ChangesetHarnessScene.Conflict -> "u UU N... 100644 100644 100644 100644 $head $base $head ${path.text}\u0000"
            ChangesetHarnessScene.Rename -> "2 R. N... 100644 100644 100644 $head $head R100 ${path.text}\u0000src/oldLimit.kt\u0000"
            ChangesetHarnessScene.Delete -> "1 .D N... 100644 100644 000000 $head $head ${path.text}\u0000"
            ChangesetHarnessScene.Submodule -> "1 .M S.M. 160000 160000 160000 $head $head ${path.text}\u0000"
            ChangesetHarnessScene.Mode -> "1 .M N... 100644 100644 100755 $head $head ${path.text}\u0000"
            else -> "1 .M N... 100644 100644 100644 $head $head ${path.text}\u0000"
        }.encodeToByteArray()
        fixtureStatus = status
        val stat = when (scene) {
            ChangesetHarnessScene.Clean -> ""
            ChangesetHarnessScene.LargeDiff -> "40000\t0\t${path.text}\u0000"
            ChangesetHarnessScene.ReplacementDiff -> "3500\t3500\t${path.text}\u0000"
            ChangesetHarnessScene.Rename -> "0\t0\t\u0000src/oldLimit.kt\u0000${path.text}\u0000"
            ChangesetHarnessScene.Delete -> "0\t3\t${path.text}\u0000"
            ChangesetHarnessScene.Binary -> "-\t-\t${path.text}\u0000"
            ChangesetHarnessScene.Mode -> "0\t0\t${path.text}\u0000"
            else -> "1\t1\t${path.text}\u0000"
        }.encodeToByteArray()
        for (directory in listOf(root, ChangesetBytes("${root.text}/.git"))) {
            put(ChangesetCommandRequest("locate", directory), repository)
            put(ChangesetCommandRequest("worktrees", directory), worktrees)
        }
        putList(ChangesetCommandRequest("status", root), status)
        putList(ChangesetCommandRequest("numstat", root), if (scene == ChangesetHarnessScene.Untracked) byteArrayOf() else stat)
        put(ChangesetCommandRequest("untrackedNumstat", root, path = path), "3\t0\t\u0000/dev/null\u0000${path.text}\u0000".encodeToByteArray())
        put(ChangesetCommandRequest("untrackedDiff", root, path = path), patch)
        put(ChangesetCommandRequest("fingerprint", root, path = path), signature(false))
        put(ChangesetCommandRequest("diff", root, path = path), patch)
        put(ChangesetCommandRequest("diff", root, path = path, originalPath = ChangesetBytes("src/oldLimit.kt")), patch)
        put(ChangesetCommandRequest("content", root, path = ChangesetBytes("src/oldLimit.kt"), side = "old", base = head), old)
        put(ChangesetCommandRequest("content", root, path = path, side = "old", base = head), old)
        put(ChangesetCommandRequest("content", root, path = path), new)
        put(ChangesetCommandRequest("branches", root), "refs/heads/main\u0000$chosen\u0000\u0000\nrefs/heads/feature/rate-limit\u0000$head\u0000\u0000\n".encodeToByteArray())
        // A comparison probe resolves only its selected ref (ChangesetReader.comparison).
        for ((ref, oid) in listOf("refs/heads/main" to chosen, "refs/heads/feature/rate-limit" to head)) {
            put(ChangesetCommandRequest("branches", root, revision = ref), "$ref\u0000$oid\u0000\u0000\n".encodeToByteArray())
        }
        put(ChangesetCommandRequest("branches", root, revision = "refs/heads/deleted"), byteArrayOf())
        put(ChangesetCommandRequest("defaultBranch", root), "refs/heads/main\n".encodeToByteArray())
        // Where main and HEAD diverge. Behind: HEAD itself, so main...HEAD is empty.
        val behind = scene == ChangesetHarnessScene.Behind
        val forkPoint = if (behind) head else base
        put(ChangesetCommandRequest("mergeBase", root, base = chosen, revision = head), "$forkPoint\n".encodeToByteArray())
        put(ChangesetCommandRequest("commitCount", root, base = forkPoint, revision = head), (if (behind) "0\n" else "3\n").encodeToByteArray())
        putList(ChangesetCommandRequest("numstat", root, base = forkPoint, revision = head), if (behind) byteArrayOf() else stat)
        put(ChangesetCommandRequest("diff", root, base = forkPoint, revision = head, context = 0), if (behind) byteArrayOf() else patch)
        put(ChangesetCommandRequest("diff", root, path = path, base = forkPoint, revision = head), patch)
        put(ChangesetCommandRequest("content", root, path = path, side = "old", base = forkPoint), old)
        put(ChangesetCommandRequest("content", root, path = path, revision = head), new)
        val original = ChangesetBytes("src/oldLimit.kt").takeIf { scene == ChangesetHarnessScene.Rename }
        val hashPaths = listOfNotNull(path, original).distinct().sortedWith { a, b -> compareChangesetBytes(a.bytes, b.bytes) }
        val hashes = ChangesetCommandRequest("fingerprints", root, paths = hashPaths)
        put(hashes, hashPaths.joinToString("") { hex(signature(false)) + "\n" }.encodeToByteArray())
        fingerprintBatches[SharedChangesetReview.command(hashes).shell] = hashPaths.size
        put(ChangesetCommandRequest("untrackedNumstats", root, paths = listOf(path)), "3\t0\t\u0000/dev/null\u0000${path.text}\u0000".encodeToByteArray())
        put(ChangesetCommandRequest("mergeBase", root, base = head, revision = chosen), "$forkPoint\n".encodeToByteArray())
        put(ChangesetCommandRequest("commitCount", root, base = forkPoint, revision = chosen), "2\n".encodeToByteArray())
        putList(ChangesetCommandRequest("numstat", root, base = forkPoint, revision = chosen), "1\t1\t${chosenPath.text}\u0000".encodeToByteArray())
        put(ChangesetCommandRequest("diff", root, base = forkPoint, revision = chosen, context = 0), patch.decodeToString().replace(path.text, chosenPath.text).encodeToByteArray())
        put(ChangesetCommandRequest("content", root, path = chosenPath, revision = chosen), new)
        put(ChangesetCommandRequest("content", root, path = chosenPath, base = forkPoint, side = "old"), old)
        for ((compareBase, compareTip) in listOf(null to null, forkPoint to head, forkPoint to chosen)) {
            val comparison = compareBase != null
            val readPath = if (compareTip == chosen) chosenPath else path
            put(ChangesetCommandRequest("diffs", root, paths = listOf(readPath), originalPaths = listOf(original),
                base = compareBase, revision = compareTip, maximumBytes = SharedChangesetReview.MAXIMUM_BYTES),
                if (compareTip == chosen) patch.decodeToString().replace(path.text, chosenPath.text).encodeToByteArray() else patch)
            val untracked = !comparison && scene == ChangesetHarnessScene.Untracked
            for (checked in listOf(false, true)) {
                val request = ChangesetCommandRequest(if (untracked) "untrackedDiff" else "diff", root, path = readPath,
                    originalPath = original, base = compareBase, revision = compareTip,
                    maximumBytes = SharedChangesetReview.MAXIMUM_BYTES, checked = checked, offset = 0)
                pages[SharedChangesetReview.command(request).shell] = request
            }
        }
    }
    override suspend fun run(shell: String, maximumBytes: Int): ChangesetExecResult {
        if (shell.contains("tessera-review") && !shell.contains("TESSERA_CHANGESET_EXIT")) {
            writes++
            return if (failWrite) ChangesetExecResult(byteArrayOf(), "cannot write".encodeToByteArray(), 1)
                else ChangesetExecResult("/tmp/tessera-review/fixture\nreview.json\u0000".encodeToByteArray(), byteArrayOf(), 0)
        }
        reads++
        commands += shell
        // Checked pages carry a prefix checksum (V3); unchecked ones stay V2.
        val pageVersion = if ("TESSERA_DIFF_PAGE_V3" in shell) "TESSERA_DIFF_PAGE_V3" else "TESSERA_DIFF_PAGE_V2"
        val pageRequest = pages[shell] ?: if (scene in setOf(ChangesetHarnessScene.LargeDiff, ChangesetHarnessScene.ReplacementDiff) && pageVersion in shell) {
            val fields = shell.substringAfter("$pageVersion\\n").split("\\n")
            ChangesetCommandRequest("diff", root, path = path, maximumBytes = SharedChangesetReview.MAXIMUM_BYTES,
                checked = "review_before=\$review_capture_value" in shell, offset = fields[1].toLong())
        } else null
        pageRequest?.let { request ->
            val mode = if (request.base != null) "comparison" else if (request.operation == "untrackedDiff") "untracked" else "working"
            val evidence = if (request.checked == true && mode != "comparison") listOf(
                "$head\n".encodeToByteArray(), "$head\n".encodeToByteArray(), signature(), signature(),
                if (request.originalPath != null) signature() else byteArrayOf(),
                if (request.originalPath != null) signature() else byteArrayOf(), fixtureStatus, fixtureStatus)
                else List(8) { byteArrayOf() }
            val body = if (request.revision == chosen) patch.decodeToString().replace(path.text, chosenPath.text).encodeToByteArray() else patch
            val offset = request.offset ?: 0
            val window = body.drop(offset.toInt()).take(request.maximumBytes ?: SharedChangesetReview.MAXIMUM_BYTES).toByteArray()
            // The host's rolling Adler-32 of the patch bytes before this page.
            val prefix = if (pageVersion == "TESSERA_DIFF_PAGE_V3") listOf(java.util.zip.Adler32().apply {
                update(body, 0, minOf(offset.toInt(), body.size))
            }.value.toString()) else emptyList()
            val wire = (listOf(pageVersion, mode, offset.toString(), body.size.toString(), "-1") + prefix + evidence.map(::hex) + hex(window))
                .joinToString("\n", postfix = "\n").encodeToByteArray()
            return ChangesetExecResult(wire, byteArrayOf(), 0)
        }
        lists[shell]?.let { listed -> return ChangesetExecResult(changesetListFrame(shell, listed)!!, byteArrayOf(), 0) }
        val body = responses[shell] ?: error("uncanned command: $shell")
        val observed = if (changed && shell in fingerprintBatches) {
            (0 until fingerprintBatches.getValue(shell)).joinToString("") { hex(signature(true)) + "\n" }.encodeToByteArray()
        } else if (changed && shell == SharedChangesetReview.command(ChangesetCommandRequest("fingerprint", root, path = path)).shell) signature(true) else body
        return ChangesetExecResult(observed + "\nTESSERA_CHANGESET_EXIT:0\n".encodeToByteArray(), byteArrayOf(), 0)
    }
    suspend fun state(): ChangesetReviewState {
        prepare()
        val probe = ChangesetReader(this).probe(root, if (scene == ChangesetHarnessScene.Comparing) "refs/heads/main" else null)
            .let { if (scene == ChangesetHarnessScene.ListCapped) it.copy(omittedFiles = 1_234) else it }
        val paged = if (scene in setOf(ChangesetHarnessScene.LargeDiff, ChangesetHarnessScene.ReplacementDiff))
            ChangesetReader(this).validatedRead(probe, probe.list.files.single(), false).loaded else null
        val file = paged?.file ?: SharedChangesetReview.diff(patch).files.single()
        val full = if (scene == ChangesetHarnessScene.Oversized || file.binary) null else runCatching { SharedChangesetReview.fullFile(file, if (file.oldPath == null) byteArrayOf() else old, if (file.newPath == null) byteArrayOf() else new) }.getOrNull()
        val loaded = paged ?: ChangesetLoadedFile(file, SharedChangesetReview.changes(file), file.hunks.flatMap { SharedChangesetReview.pairedRows(it) }, full, old, new,
            full?.let { SharedChangesetReview.pairedRows(ChangesetHunk("full", ChangesetBytes(""), 0, 0, 0, 0, it.rows.mapNotNull { r -> r.line })) }.orEmpty())
        val draft = ChangesetDraft(ChangesetComment("draft", ChangesetAnchor(path = path, side = "new", startLine = 2, endLine = 2,
            quotedLines = listOf(ChangesetBytes("    return 2"))), "keep the first hit’s start time"), scene in setOf(ChangesetHarnessScene.Outdated, ChangesetHarnessScene.BranchChanged))
        return ChangesetReviewState(page = when (scene) { ChangesetHarnessScene.Removed -> ChangesetPage.Removed; ChangesetHarnessScene.Failed -> ChangesetPage.Failed; ChangesetHarnessScene.Loading -> ChangesetPage.Loading; else -> ChangesetPage.Ready },
            probe = probe, loaded = mapOf(path to loaded), file = if (scene in setOf(ChangesetHarnessScene.List, ChangesetHarnessScene.Detached, ChangesetHarnessScene.Clean, ChangesetHarnessScene.Removed, ChangesetHarnessScene.Failed, ChangesetHarnessScene.Loading, ChangesetHarnessScene.NoRepository)) null else path,
            targets = paged?.targets ?: changesetPageTargets(file), split = scene == ChangesetHarnessScene.Split, full = scene == ChangesetHarnessScene.Full,
            fullUnavailable = if (scene == ChangesetHarnessScene.Oversized) setOf(path) else emptySet(),
            drafts = if (scene in setOf(ChangesetHarnessScene.Outdated, ChangesetHarnessScene.Live, ChangesetHarnessScene.NoAgent, ChangesetHarnessScene.BranchChanged, ChangesetHarnessScene.ReadOnly)) listOf(draft) else emptyList(),
            compareRef = if (scene == ChangesetHarnessScene.Comparing) "refs/heads/main" else null,
            agentCenter = scene != ChangesetHarnessScene.ReadOnly,
            agents = if (scene == ChangesetHarnessScene.NoAgent) emptyList() else listOf(ChangesetAgentChoice("agent", "rate limiter", "fixture", root.text, false)), agentId = if (scene == ChangesetHarnessScene.NoAgent) null else "agent",
            branchNotice = scene == ChangesetHarnessScene.BranchChanged, changedFiles = if (scene == ChangesetHarnessScene.Live) 3 else 0)
    }
}

@Composable
fun ChangesetReviewHarness(scene: ChangesetHarnessScene, modifier: Modifier = Modifier) {
    val scope = rememberCoroutineScope()
    val controller by produceState<ChangesetReviewController?>(null, scene) {
        val fixture = ChangesetCannedExec(scene)
        val state = withContext(Dispatchers.Default) { fixture.state() }
        value = ChangesetReviewController("fixture", fixture.root, ChangesetReader(fixture), scope, state, send = { _, _ -> ChangesetReviewDelivery.Delivered })
    }
    controller?.let { review ->
        DisposableEffect(review, scene) {
            review.visible(scene !in setOf(ChangesetHarnessScene.Removed, ChangesetHarnessScene.Failed, ChangesetHarnessScene.Loading, ChangesetHarnessScene.NoRepository))
            onDispose { review.visible(false) }
        }
        if (scene == ChangesetHarnessScene.NoRepository) {
            androidx.compose.runtime.CompositionLocalProvider(com.bambouville.tessera.design.LocalChangesetAccess provides object : com.bambouville.tessera.design.ChangesetAccess {
                override suspend fun locate(hostId: String, directory: String): com.bambouville.tessera.design.ChangesetLocation? = null
                override fun open(hostId: String, directory: String, file: String?, agentId: String?) { error("no repository entry must open") }
            }) { Column(modifier) {
                androidx.compose.material3.Text("~/notes", Modifier.padding(16.dp))
                com.bambouville.tessera.files.ChangesetFolderEntry("fixture", "/fixture/notes")
            } }
        } else ChangesetReviewScreen(review, "fixture", {}, modifier.safeDrawingPadding().imePadding())
    } ?: CircularProgressIndicator()
}

class ChangesetReviewHarnessActivity : ComponentActivity() {
    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        enableEdgeToEdge()
        val scene = ChangesetHarnessScene.entries.firstOrNull { it.name.equals(intent.getStringExtra("scene"), true) } ?: ChangesetHarnessScene.File
        setContent { TesseraTheme(darkTheme = intent.getStringExtra("theme") != "light") {
            ChangesetReviewHarness(scene, Modifier.fillMaxSize().safeDrawingPadding().imePadding())
        } }
    }
}
