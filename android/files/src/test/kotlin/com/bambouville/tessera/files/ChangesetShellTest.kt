package com.bambouville.tessera.files

import com.bambouville.tessera.core.bridge.SharedChangesetReview
import java.io.OutputStream
import kotlinx.coroutines.test.runTest
import org.junit.Assert.*
import org.junit.Test

class ChangesetShellTest {
    @Test fun bothRegistryRoutesUsePosixShellWithExactStdinAndPreserveBounds() = runTest {
        val script = "printf '%s' 'branch/界'\nexit 0"
        val inputs = mutableListOf<Triple<String, Int, ByteArray?>>()
        val raw: suspend (String, Int, ByteArray?) -> ChangesetExecResult? = { command, cap, stdin ->
            inputs += Triple(command, cap, stdin)
            ChangesetExecResult(byteArrayOf(1), byteArrayOf(2), 0)
        }
        val files = object : ArtifactLiveFiles {
            override val hasLiveArtifactChannel = true
            override val artifactHome = "/tmp"
            override val artifactDirectory = "/tmp"
            override suspend fun readArtifactOnLiveChannel(path: String, output: OutputStream, maxBytes: Long): ArtifactRemoteStat? = null
            override suspend fun statArtifactOnLiveChannel(path: String): ArtifactRemoteStat? = null
            override suspend fun probeOnLiveChannel(command: String): String? = null
            override suspend fun rawCommandOnLiveChannel(command: String, maximumBytes: Int) = ChangesetShell.run(command, maximumBytes, raw)
        }
        val fallback = ArtifactLiveFilesRegistry.register("shell-wire", "files", files, sessionLive = { true })
        try {
            assertEquals("files-channel", ChangesetExecRegistry.route("shell-wire"))
            assertEquals(0, ChangesetExecRegistry.run("shell-wire", script, 8192)!!.exitStatus)
            val session = ChangesetExecRegistry.register("shell-wire", { true }, ChangesetExec { text, cap -> ChangesetShell.run(text, cap, raw) })
            try {
                assertEquals("session", ChangesetExecRegistry.route("shell-wire"))
                assertEquals(0, ChangesetExecRegistry.run("shell-wire", script, 8192)!!.exitStatus)
            } finally { session.close() }
            assertEquals(2, inputs.size)
            inputs.forEach { (command, cap, stdin) ->
                assertEquals("/bin/sh -s", command); assertEquals(8192, cap)
                assertArrayEquals((script + "\n").encodeToByteArray(), stdin)
            }
        } finally { fallback.close() }
        assertEquals("none", ChangesetExecRegistry.route("shell-wire"))
    }

    @Test fun maximumSharedScriptFitsRawStdinAndOversizedScriptIsRejectedBeforeExec() = runTest {
        var bytes = 0
        val raw: suspend (String, Int, ByteArray?) -> ChangesetExecResult? = { _, _, input -> bytes = input!!.size; null }
        ChangesetShell.run("x".repeat(SharedChangesetReview.MAXIMUM_COMMAND_BYTES), 64, raw)
        assertEquals(SharedChangesetReview.MAXIMUM_COMMAND_BYTES + 1, bytes)
        assertTrue(bytes <= 1_048_576)
        try {
            ChangesetShell.run("界".repeat(SharedChangesetReview.MAXIMUM_COMMAND_BYTES / 3 + 1), 64, raw)
            fail("byte bound must reject before raw exec")
        } catch (_: IllegalArgumentException) { }
        assertEquals(SharedChangesetReview.MAXIMUM_COMMAND_BYTES + 1, bytes)
    }
}
