package com.bambouville.tessera.networking

import com.bambouville.tessera.core.bridge.SharedSSHAgent
import java.io.ByteArrayInputStream
import java.io.ByteArrayOutputStream
import kotlinx.coroutines.*
import net.schmizz.sshj.common.SSHPacket
import org.junit.Assert.*
import org.junit.Test

class SSHAgentForwardingTest {
    @Test fun fixedSocketRunsOnlyForForwardedSshTmux() {
        for (forwarding in listOf(false, true)) for (mosh in listOf(false, true)) {
            val command = tmuxControlCommand("tessera-test", false, mosh, forwarding)
            assertEquals(forwarding && !mosh, command.contains("tessera_agent_result="))
        }
    }

    @Test fun negotiatedSocketSurvivesStartupAndRefusalClearsHostAgent() {
        val home = java.nio.file.Files.createTempDirectory("tmux-launch").toFile()
        try {
            java.io.File(home, "tmux").apply {
                writeText("#!/bin/sh\ncase \$1 in -V) echo 'tmux 3.4';; -CC) echo SOCK=\"\$SSH_AUTH_SOCK\";; esac\n")
                setExecutable(true)
            }
            for ((accepted, expected) in listOf(true to "/original", false to "", null to "/startup")) {
                val startup = if (accepted == false) "export tessera_agent_source=/other\n" else ""
                val command = tmuxControlCommand("work", false, agentForwarding = accepted) {
                    "${startup}export SSH_AUTH_SOCK=/startup\n$it"
                }
                if (accepted != true) assertTrue(command.contains("#{?@tessera_agent_socket,1,0}"))
                val process = ProcessBuilder("/bin/sh", "-c", command).redirectErrorStream(true).apply {
                    environment().putAll(mapOf("HOME" to home.path, "PATH" to "${home.path}:/usr/bin:/bin",
                        "SSH_AUTH_SOCK" to "/original"))
                }.start()
                val text = process.inputStream.bufferedReader().readText()
                assertEquals(0, process.waitFor())
                assertTrue(text, text.endsWith("SOCK=$expected\n"))
                assertEquals(if (accepted == true) "source" else null, SharedSSHAgent.socketDiagnostic(text))
            }
        } finally { home.deleteRecursively() }
    }

    @Test fun agentOpenHasOnlyThreeIntegers() {
        val packet = SSHPacket().putUInt32(7).putUInt32(65536).putUInt32(32768)
        assertEquals(AgentOpenHeader(7,65536,32768), parseAgentOpen(packet))
        for (size in listOf(0L, 1L, 16384L, 32759L, 32768L)) {
            assertEquals(AgentOpenHeader(7, 65536, size), parseAgentOpen(SSHPacket().putUInt32(7).putUInt32(65536).putUInt32(size)))
        }
        assertNull(parseAgentOpen(SSHPacket().putUInt32(7)))
        assertNull(parseAgentOpen(SSHPacket().putUInt32(7).putUInt32(65536).putUInt32(32768).putByte(1)))
    }
    @Test fun multipleFramesAndSplitReadsUseCore() = runBlocking<Unit> {
        val source = byteArrayOf(0,0,0,1,11,0,0,0,1,27)
        val input = object : ByteArrayInputStream(source) {
            override fun read(bytes: ByteArray, offset: Int, length: Int): Int = super.read(bytes, offset, minOf(1,length))
        }
        val output = ByteArrayOutputStream()
        var calls = 0
        serveAgent(input, output) { _, _ -> calls++; SharedSSHAgent.failure() }
        assertEquals(2,calls)
        assertArrayEquals(SharedSSHAgent.failure() + SharedSSHAgent.failure(), output.toByteArray())
    }
    @Test fun oversizedFrameFailsWithoutCallingSigner() = runBlocking<Unit> {
        val output = ByteArrayOutputStream()
        serveAgent(ByteArrayInputStream(byteArrayOf(0,4,0,1)), output) { _, _ -> error("must not sign") }
        assertArrayEquals(SharedSSHAgent.failure(), output.toByteArray())
    }
}

class SSHAgentFramingLimitsTest {
    @Test fun truncatedFrameReturnsFailure() = runBlocking<Unit> {
        val output = ByteArrayOutputStream()
        serveAgent(ByteArrayInputStream(byteArrayOf(0,0,0)), output) { _, _ -> error("incomplete request") }
        assertArrayEquals(SharedSSHAgent.failure(), output.toByteArray())
    }
    @Test fun fullDeviceQueueClosesOnlyTheRequestingChild() = runBlocking<Unit> {
        val gate = com.bambouville.tessera.security.SSHAgentApprovalGate.shared
        val fixture = AgentChannelHarness(gate = gate)
        val owner = CoroutineScope(SupervisorJob() + Dispatchers.IO)
        val permit = requireNotNull(gate.reserveChannel())
        val held = (1..4).map { requireNotNull(gate.reserve("other-channel")) }
        val retired = CompletableDeferred<Unit>()
        try {
            startOwnedAgentChannel(owner, fixture.channel, gate, permit, abortSocket = fixture::abortSocket,
                retired = { retired.complete(Unit) }) {
                serveAgent(fixture.channel.inputStream, fixture.channel.outputStream, abortWrite = fixture::abortSocket) {
                    _, _ -> error("unadmitted request")
                }
            }
            withTimeout(2000) { while (!fixture.channel.confirmed.get()) delay(1) }
            fixture.channel.handle(net.schmizz.sshj.common.Message.CHANNEL_DATA,
                SSHPacket().putString(byteArrayOf(0,0,0,1,11)))
            withTimeout(2000) { while (!fixture.messages.contains(net.schmizz.sshj.common.Message.CHANNEL_CLOSE)) delay(1) }
            fixture.channel.handle(net.schmizz.sshj.common.Message.CHANNEL_CLOSE, SSHPacket())
            withTimeout(2000) { retired.await() }
            assertFalse(fixture.socketAborted.get())
            assertEquals(0, fixture.payload.size())
            assertTrue(held.all(gate::isAuthorised))
            assertFalse(fixture.channel.isRegistered())
        } finally { owner.cancel(); fixture.abortSocket(); held.forEach(gate::release) }
    }

    @Test fun fivePipelinedRequestsOverflowBeforeStartingWork() = runBlocking<Unit> {
        val bytes = ByteArrayOutputStream().apply { repeat(5) { write(byteArrayOf(0,0,0,1,27)) } }.toByteArray()
        val output = ByteArrayOutputStream()
        serveAgent(ByteArrayInputStream(bytes), output) { _, _ -> error("overflow must not start a request") }
        assertArrayEquals(SharedSSHAgent.failure(), output.toByteArray())
    }

    @Test fun overflowCancelsTheHeldApprovalAndQueuedRequests() = runBlocking<Unit> {
        val input = java.io.PipedInputStream()
        val sender = java.io.PipedOutputStream(input)
        val output = ByteArrayOutputStream()
        val first = CompletableDeferred<Unit>()
        val frame = byteArrayOf(0, 0, 0, 1, 11)
        val worker = async(Dispatchers.IO) {
            serveAgent(input, output, abortWrite = { error("no reply write was in flight") }) { _, _ ->
                check(first.complete(Unit)) { "queued work started after overflow" }
                awaitCancellation()
            }
        }
        try {
            sender.write(frame)
            sender.flush()
            withTimeout(2_000) { first.await() }
            repeat(4) { sender.write(frame) }
            sender.flush()
            withTimeout(2_000) { worker.await() }
            assertArrayEquals(SharedSSHAgent.failure(), output.toByteArray())
        } finally {
            sender.close()
            worker.cancelAndJoin()
            input.close()
        }
    }
}


// Real SSHJ connection/channel, with only the physical transport replaced.
private class AgentChannelHarness(window: Long = 65536, maximumPacket: Long = 32768,
                                  val gate: com.bambouville.tessera.security.SSHAgentApprovalGate =
                                      com.bambouville.tessera.security.SSHAgentApprovalGate({ 1 }, { 5000 })) {
    val entered = java.util.concurrent.CountDownLatch(1)
    val unblock = java.util.concurrent.CountDownLatch(1)
    val socketAborted = java.util.concurrent.atomic.AtomicBoolean()
    val messages = java.util.Collections.synchronizedList(mutableListOf<net.schmizz.sshj.common.Message>())
    val payload = ByteArrayOutputStream()
    val failures = java.util.Collections.synchronizedList(mutableListOf<SSHPacket>())
    @Volatile var block: net.schmizz.sshj.common.Message? = null
    val config = net.schmizz.sshj.ConfigImpl().apply { loggerFactory = net.schmizz.sshj.common.LoggerFactory.DEFAULT }
    val transport = java.lang.reflect.Proxy.newProxyInstance(net.schmizz.sshj.transport.Transport::class.java.classLoader,
        arrayOf(net.schmizz.sshj.transport.Transport::class.java)) { proxy, method, args ->
        when (method.name) {
            "getConfig" -> config
            "getTimeoutMs" -> 30000
            "getRemoteHost" -> "fixture.invalid"
            "getRemotePort" -> 22
            "isRunning", "isAuthenticated" -> true
            "write" -> {
                if (socketAborted.get()) throw IllegalStateException("physical socket aborted")
                val packet = SSHPacket(args!![0] as SSHPacket)
                val message = packet.readMessageID()
                messages += message
                if (message == net.schmizz.sshj.common.Message.CHANNEL_OPEN_FAILURE) failures += SSHPacket(args[0] as SSHPacket)
                if (message == net.schmizz.sshj.common.Message.CHANNEL_DATA) {
                    packet.readUInt32()
                    val bytes = packet.readStringAsBytes()
                    synchronized(payload) { payload.write(bytes) }
                }
                if (message == block) {
                    entered.countDown()
                    while (true) { try { unblock.await(); break } catch (_: InterruptedException) {} }
                    if (socketAborted.get()) throw IllegalStateException("physical socket aborted")
                }
                0L
            }
            "toString" -> "AgentChannelHarnessTransport"
            "hashCode" -> System.identityHashCode(proxy)
            "equals" -> proxy === args?.get(0)
            else -> null
        }
    } as net.schmizz.sshj.transport.Transport
    val connection = net.schmizz.sshj.connection.ConnectionImpl(transport, net.schmizz.keepalive.KeepAliveProvider.HEARTBEAT)
    val channel = SSHAgentForwarding.AgentChannel(connection, AgentOpenHeader(7, window, maximumPacket), gate) {}
    fun abortSocket() { socketAborted.set(true); unblock.countDown() }
}

class SSHAgentCloseRetirementTest {
    @Test fun nonInterruptibleCloseStillHasAHardRetirementDeadline() = runBlocking<Unit> {
        val fixture = AgentChannelHarness()
        fixture.channel.confirm()
        fixture.block = net.schmizz.sshj.common.Message.CHANNEL_CLOSE
        val permit = requireNotNull(fixture.gate.reserveChannel())
        val retired = CompletableDeferred<Unit>()
        val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
        try {
            // The production owner starts confirmation first. This channel is
            // already confirmed so run retirement directly through the same seam.
            withTimeout(2000) {
                retireAgentChannel(close = fixture.channel::close, registered = fixture.channel::isRegistered,
                    forceRetire = {
                        assertTrue(fixture.socketAborted.get())
                        fixture.channel.retireLocally()
                        fixture.gate.releaseChannel(permit)
                        retired.complete(Unit)
                    }, dropConnection = fixture::abortSocket, timeoutMilliseconds = 100)
                retired.await()
            }
            assertEquals(0L, fixture.entered.count)
            assertFalse(fixture.channel.isRegistered())
            val next = requireNotNull(fixture.gate.reserveChannel())
            fixture.gate.releaseChannel(next)
        } finally { fixture.abortSocket(); scope.cancel() }
    }

    @Test fun permitReleaseDoesNotWaitForSSHJEventLockEvenIfCloseIgnoresAbort() = runBlocking<Unit> {
        val fixture = AgentChannelHarness()
        fixture.channel.confirm()
        fixture.block = net.schmizz.sshj.common.Message.CHANNEL_CLOSE
        val permit = requireNotNull(fixture.gate.reserveChannel())
        try {
            withTimeout(2000) {
                retireAgentChannel(close = fixture.channel::close, registered = fixture.channel::isRegistered,
                    forceRetire = { fixture.channel.retireLocally(); fixture.gate.releaseChannel(permit) },
                    dropConnection = { fixture.socketAborted.set(true) }, timeoutMilliseconds = 100)
            }
            assertTrue(fixture.socketAborted.get())
            assertFalse(fixture.channel.isRegistered())
            val next = requireNotNull(fixture.gate.reserveChannel())
            fixture.gate.releaseChannel(next)
        } finally { fixture.abortSocket() }
    }
}

class SSHAgentBlockedChannelWriteTest {
    @Test fun cancelledRealChannelCannotSendSignatureAfterWindowReopens() = runBlocking<Unit> {
        val fixture = AgentChannelHarness(window = 0)
        fixture.channel.confirm()
        val lease = requireNotNull(fixture.gate.reserve("owner"))
        fixture.channel.beginWrite(lease)
        assertTrue(fixture.channel.isOpen())
        fixture.gate.cancel("owner")
        // Reverting the production override fails here, before any mock fence.
        assertFalse(fixture.channel.isOpen())
        fixture.channel.handle(net.schmizz.sshj.common.Message.CHANNEL_WINDOW_ADJUST, SSHPacket().putUInt32(65536))
        runCatching { fixture.channel.outputStream.write(byteArrayOf(0,0,0,1,14)); fixture.channel.outputStream.flush() }
        assertFalse(fixture.messages.contains(net.schmizz.sshj.common.Message.CHANNEL_DATA))
        fixture.channel.retireLocally()
        fixture.gate.release(lease)
    }

    @Test fun alreadyBlockedRealSSHJWriteChecksAuthorityAfterExpansion() = runBlocking<Unit> {
        val fixture = AgentChannelHarness(window = 0)
        fixture.channel.confirm()
        val lease = requireNotNull(fixture.gate.reserve("owner"))
        val result = CompletableDeferred<Unit>()
        val writer = Thread {
            try {
                fixture.channel.beginWrite(lease)
                fixture.channel.outputStream.write(byteArrayOf(0,0,0,1,14))
                fixture.channel.outputStream.flush()
            } catch (_: Exception) { /* Revocation fails the queued write. */ }
            finally { result.complete(Unit) }
        }
        try {
            writer.start()
            withTimeout(1000) {
                while (writer.state != Thread.State.WAITING && writer.state != Thread.State.TIMED_WAITING) delay(1)
            }
            fixture.gate.cancel("owner")
            fixture.channel.handle(net.schmizz.sshj.common.Message.CHANNEL_WINDOW_ADJUST, SSHPacket().putUInt32(65536))
            withTimeout(1000) { result.await() }
            assertFalse(fixture.messages.contains(net.schmizz.sshj.common.Message.CHANNEL_DATA))
        } finally {
            fixture.channel.abortOutput()
            writer.interrupt()
            fixture.channel.retireLocally()
            fixture.gate.release(lease)
        }
    }

    @Test fun emptyPacketsDoNotAccumulateInRealSSHJInput() {
        val fixture = AgentChannelHarness(window = 0)
        fixture.channel.confirm()
        repeat(10000) {
            fixture.channel.handle(net.schmizz.sshj.common.Message.CHANNEL_DATA, SSHPacket().putString(byteArrayOf()))
        }
        assertEquals(0, fixture.channel.inputStream.available())
        val request = byteArrayOf(0,0,0,1,11)
        fixture.channel.handle(net.schmizz.sshj.common.Message.CHANNEL_DATA, SSHPacket().putString(request))
        assertArrayEquals(request, ByteArray(request.size).also { assertEquals(it.size, fixture.channel.inputStream.read(it)) })
        fixture.channel.retireLocally()
    }
}

class SSHAgentConfirmationOwnershipTest {
    @Test fun stalledConfirmationDeadlineAbortsSocketAndReleasesPermit() = runBlocking<Unit> {
        checkConfirmation(cancel = false)
    }
    @Test fun teardownDuringConfirmationAbortsSocketAndReleasesPermit() = runBlocking<Unit> {
        checkConfirmation(cancel = true)
    }
    private suspend fun checkConfirmation(cancel: Boolean) {
        val fixture = AgentChannelHarness()
        fixture.block = net.schmizz.sshj.common.Message.CHANNEL_OPEN_CONFIRMATION
        val permit = requireNotNull(fixture.gate.reserveChannel())
        val retired = CompletableDeferred<Unit>()
        val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
        try {
            startOwnedAgentChannel(scope, fixture.channel, fixture.gate, permit,
                abortSocket = fixture::abortSocket, retired = { retired.complete(Unit) },
                confirmationTimeoutMilliseconds = 200) { error("confirmation must not finish") }
            withTimeout(1000) { while (fixture.entered.count != 0L) delay(1) }
            if (cancel) scope.cancel()
            withTimeout(2000) { retired.await() }
            assertTrue(fixture.socketAborted.get())
            assertFalse(fixture.channel.isRegistered())
            val next = requireNotNull(fixture.gate.reserveChannel())
            fixture.gate.releaseChannel(next)
        } finally { fixture.abortSocket(); scope.cancel() }
    }
}


class SSHAgentPositivePacketSizeTest {
    @Test fun realOpenSSHDropbearAndSizeOneReplyIsCompleteOrRevokedAtDeadline() = runBlocking<Unit> {
        for (maximumPacket in listOf(16384L, 32759L, 1L)) {
            val fixture = AgentChannelHarness(window = 1048576L, maximumPacket = maximumPacket)
            fixture.channel.confirm()
            val lease = requireNotNull(fixture.gate.reserve("owner"))
            val frame = ByteArray(262148) { it.toByte() }
            try {
                val delivered = withTimeout(8000) {
                    fixture.gate.transmit(lease, { fixture.channel.abortOutput(); fixture.abortSocket() }) {
                        fixture.channel.beginWrite(lease)
                        fixture.channel.outputStream.write(frame)
                        fixture.channel.outputStream.flush()
                        fixture.channel.endWrite()
                    }
                }
                val actual = synchronized(fixture.payload) { fixture.payload.toByteArray() }
                if (maximumPacket != 1L) assertTrue(delivered)
                if (delivered) assertArrayEquals(frame, actual)
                else {
                    assertTrue(fixture.socketAborted.get())
                    assertArrayEquals(frame.copyOf(actual.size), actual)
                }
            } finally { fixture.channel.retireLocally(); fixture.gate.release(lease) }
            withTimeout(2000) {
                while (fixture.gate.reserve("probe")?.also { fixture.gate.release(it) } == null) delay(1)
            }
            assertFalse(fixture.channel.isRegistered())
        }
    }

    @Test fun wellFormedRefusalsAndReadableMalformedHeadersDoNotThrowOrAbortRoute() = runBlocking<Unit> {
        val fixture = AgentChannelHarness()
        val forwarding = SSHAgentForwarding("owner") { _, _, _, _ -> error("refused open reached signer") }
        forwarding.attachToConnection(fixture.connection, fixture::abortSocket)
        val open = { size: Long -> SSHPacket().putUInt32(7).putUInt32(65536).putUInt32(size) }
        forwarding.handleOpen(open(16384)) // Server has not accepted the shell request.
        forwarding.forwardingAccepted()
        forwarding.handleOpen(open(0))
        forwarding.handleOpen(SSHPacket().putUInt32(7)) // Sender can receive a failure.
        val gate = com.bambouville.tessera.security.SSHAgentApprovalGate.shared
        val permits = (0..<4).map { requireNotNull(gate.reserveChannel()) }
        try { forwarding.handleOpen(open(32759)) } finally { permits.forEach(gate::releaseChannel) }
        forwarding.close()
        fixture.connection.handle(net.schmizz.sshj.common.Message.CHANNEL_OPEN,
            SSHPacket().putString("auth-agent@openssh.com").putUInt32(7).putUInt32(65536).putUInt32(16384))
        assertEquals(5, fixture.messages.count { it == net.schmizz.sshj.common.Message.CHANNEL_OPEN_FAILURE })
        val reasons = listOf(1L, 1L, 1L, 4L, 1L)
        val descriptions = listOf("SSH agent forwarding unavailable", "Invalid SSH agent channel open",
            "Invalid SSH agent channel open", "SSH agent device limit", "SSH agent forwarding unavailable")
        assertEquals(5, fixture.failures.size)
        fixture.failures.forEachIndexed { index, written ->
            val packet = SSHPacket(written)
            assertEquals(net.schmizz.sshj.common.Message.CHANNEL_OPEN_FAILURE, packet.readMessageID())
            assertEquals(7L, packet.readUInt32())
            assertEquals(reasons[index], packet.readUInt32())
            assertEquals(descriptions[index], packet.readString())
            assertEquals("", packet.readString()) // SSHJ's encoder throws here: no language field.
            assertEquals(0, packet.available())
        }
        assertFalse(fixture.socketAborted.get())
        assertThrows(net.schmizz.sshj.connection.ConnectionException::class.java) { forwarding.handleOpen(SSHPacket()) }
    }
}


class SSHAgentIncompleteFrameDeadlineTest {
    @Test fun cooperativeAssemblyExpiryClosesOnlyTheAgentChild() = runBlocking<Unit> {
        val fixture = AgentChannelHarness()
        val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
        val permit = requireNotNull(fixture.gate.reserveChannel())
        val retired = CompletableDeferred<Unit>()
        try {
            startOwnedAgentChannel(scope, fixture.channel, fixture.gate, permit,
                abortSocket = fixture::abortSocket, retired = { retired.complete(Unit) }) {
                serveAgent(fixture.channel.inputStream, fixture.channel.outputStream,
                    abortWrite = { fixture.channel.abortOutput(); fixture.abortSocket() },
                    incompleteFrameTimeoutMilliseconds = 100,
                    expireIncompleteFrame = {}) { _, _ -> error("partial request served") }
            }
            withTimeout(2000) { while (!fixture.channel.confirmed.get()) delay(1) }
            fixture.channel.handle(net.schmizz.sshj.common.Message.CHANNEL_DATA, SSHPacket().putString(byteArrayOf(0,0)))
            withTimeout(2000) { while (!fixture.messages.contains(net.schmizz.sshj.common.Message.CHANNEL_CLOSE)) delay(1) }
            assertFalse(fixture.socketAborted.get())
            assertNull(fixture.gate.reserveChannel())
            fixture.channel.handle(net.schmizz.sshj.common.Message.CHANNEL_CLOSE, SSHPacket())
            withTimeout(2000) { retired.await() }
            assertFalse(fixture.socketAborted.get())
            assertFalse(fixture.channel.isRegistered())
            val next = requireNotNull(fixture.gate.reserveChannel())
            fixture.gate.releaseChannel(next)
        } finally { fixture.abortSocket(); scope.cancel() }
    }

    @Test fun partialHeaderAndBodyExpireOnceAndReleasePermit() = runBlocking<Unit> {
        for (partial in listOf(byteArrayOf(0,0), byteArrayOf(0,0,0,3,13))) {
            val fixture = AgentChannelHarness()
            val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
            val permit = requireNotNull(fixture.gate.reserveChannel())
            val retired = CompletableDeferred<Unit>()
            val expired = java.util.concurrent.atomic.AtomicInteger()
            try {
                startOwnedAgentChannel(scope, fixture.channel, fixture.gate, permit,
                    abortSocket = fixture::abortSocket, retired = { retired.complete(Unit) }) {
                    serveAgent(fixture.channel.inputStream, fixture.channel.outputStream,
                        abortWrite = { expired.incrementAndGet(); fixture.channel.abortOutput(); fixture.abortSocket() },
                        incompleteFrameTimeoutMilliseconds = 200) { _, _ -> error("partial request was served") }
                }
                withTimeout(2000) { while (!fixture.channel.confirmed.get()) delay(1) }
                fixture.channel.handle(net.schmizz.sshj.common.Message.CHANNEL_DATA, SSHPacket().putString(partial))
                withTimeout(3000) { retired.await() }
                assertTrue(fixture.socketAborted.get())
                assertFalse(fixture.channel.isRegistered())
                assertEquals(1, expired.get())
                val next = requireNotNull(fixture.gate.reserveChannel())
                fixture.gate.releaseChannel(next)
            } finally { fixture.channel.abortOutput(); fixture.abortSocket(); scope.cancel() }
        }
    }

    @Test fun pipelinedFrameCompletesWhileFirstApprovalIsHeld() = runBlocking<Unit> {
        val first = byteArrayOf(0,0,0,1,13, 0,0)
        val tail = byteArrayOf(0,1,11)
        val input = object : ByteArrayInputStream(first + tail) {
            override fun read(bytes: ByteArray, offset: Int, length: Int): Int =
                super.read(bytes, offset, if (pos == 0) first.size else length)
        }
        val order = mutableListOf<Byte>()
        val output = ByteArrayOutputStream()
        serveAgent(input, output, incompleteFrameTimeoutMilliseconds = 100,
            expireIncompleteFrame = { error("complete pipelined request expired") }) { frame, _ ->
            order += frame.single()
            if (order.size == 1) delay(250)
            SharedSSHAgent.failure()
        }
        assertEquals(listOf<Byte>(13, 11), order)
        assertArrayEquals(SharedSSHAgent.failure() + SharedSSHAgent.failure(), output.toByteArray())
    }

    @Test fun honestSplitCompletesAndCancelsTheIncompleteTimer() = runBlocking<Unit> {
        val fixture = AgentChannelHarness()
        val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
        val permit = requireNotNull(fixture.gate.reserveChannel())
        val retired = CompletableDeferred<Unit>()
        val served = CompletableDeferred<Unit>()
        try {
            startOwnedAgentChannel(scope, fixture.channel, fixture.gate, permit,
                abortSocket = fixture::abortSocket, retired = { retired.complete(Unit) }) {
                serveAgent(fixture.channel.inputStream, fixture.channel.outputStream,
                    abortWrite = { fixture.channel.abortOutput(); fixture.abortSocket() },
                    incompleteFrameTimeoutMilliseconds = 500) { _, _ -> served.complete(Unit); SharedSSHAgent.failure() }
            }
            withTimeout(2000) { while (!fixture.channel.confirmed.get()) delay(1) }
            fixture.channel.handle(net.schmizz.sshj.common.Message.CHANNEL_DATA, SSHPacket().putString(byteArrayOf(0,0)))
            delay(50)
            fixture.channel.handle(net.schmizz.sshj.common.Message.CHANNEL_DATA, SSHPacket().putString(byteArrayOf(0,1,27)))
            withTimeout(2000) { served.await() }
            delay(600)
            assertFalse(fixture.socketAborted.get())
            assertTrue(fixture.channel.isRegistered())
        } finally {
            fixture.channel.abortOutput(); fixture.abortSocket(); scope.cancel()
            withTimeout(2000) { retired.await() }
        }
    }

    @Test fun nonInterruptibleReadDoesNotHoldRetirementPastAssemblyDeadline() = runBlocking<Unit> {
        val release = java.util.concurrent.CountDownLatch(1)
        val entered = CompletableDeferred<Unit>()
        val finished = CompletableDeferred<Unit>()
        var calls = 0
        val input = object : java.io.InputStream() {
            override fun read(): Int = error("array read expected")
            override fun read(bytes: ByteArray, offset: Int, length: Int): Int {
                if (calls++ == 0) { bytes[offset] = 0; return 1 }
                entered.complete(Unit)
                while (true) { try { release.await(); break } catch (_: InterruptedException) {} }
                finished.complete(Unit)
                return -1
            }
        }
        val aborted = java.util.concurrent.atomic.AtomicBoolean()
        val worker = async {
            serveAgent(input, ByteArrayOutputStream(), abortWrite = { aborted.set(true) },
                incompleteFrameTimeoutMilliseconds = 100) { _, _ -> error("no complete request") }
        }
        try {
            withTimeout(1000) { entered.await() }
            try { withTimeout(2000) { worker.await() }; fail("deadline did not cancel reader") }
            catch (failure: CancellationException) {
                assertFalse("caller waited for the blocked reader", failure is TimeoutCancellationException)
                assertTrue(aborted.get())
                assertFalse(finished.isCompleted)
            }
        } finally { release.countDown(); worker.cancel() }
        withTimeout(1000) { finished.await() }
    }
}

class SSHAgentRevokedFailureTest {
    @Test fun heldApprovalAllowsOtherChannelTrafficAndRevocationRepliesWithoutAborting() = runBlocking<Unit> {
        val gate = com.bambouville.tessera.security.SSHAgentApprovalGate.shared
        val fixture = AgentChannelHarness(gate = gate)
        fixture.channel.confirm()
        val owner = "held-test/${java.util.UUID.randomUUID()}"
        val shown = CompletableDeferred<Unit>()
        val dismissed = CompletableDeferred<Unit>()
        val serving = async(Dispatchers.IO) {
            serveAgent(fixture.channel.inputStream, fixture.channel.outputStream, owner,
                beginWrite = fixture.channel::beginWrite, beginFailureWrite = fixture.channel::beginFailureWrite,
                endWrite = fixture.channel::endWrite, abortWrite = fixture::abortSocket) { _, lease ->
                gate.perform(owner, { true }, {
                    try { shown.complete(Unit); awaitCancellation() }
                    finally { dismissed.complete(Unit) }
                }, { error("revoked approval must not sign") }, admission = lease)
                SharedSSHAgent.failure()
            }
        }
        val other = SSHAgentForwarding.AgentChannel(fixture.connection, AgentOpenHeader(8, 65536, 32768), gate) {}
        try {
            fixture.channel.handle(net.schmizz.sshj.common.Message.CHANNEL_DATA,
                SSHPacket().putString(byteArrayOf(0,0,0,1,13)))
            withTimeout(2000) { shown.await() }
            other.confirm()
            val traffic = byteArrayOf(42, 43)
            other.outputStream.write(traffic)
            other.outputStream.flush()
            assertArrayEquals(traffic, synchronized(fixture.payload) { fixture.payload.toByteArray() })
            assertFalse(dismissed.isCompleted)
            gate.cancel(owner)
            withTimeout(2000) {
                dismissed.await()
                while (synchronized(fixture.payload) { fixture.payload.size() } < 7) delay(1)
            }
            assertArrayEquals(traffic + SharedSSHAgent.failure(), synchronized(fixture.payload) { fixture.payload.toByteArray() })
            assertFalse(fixture.socketAborted.get())
            other.outputStream.write(traffic)
            other.outputStream.flush()
            assertEquals(9, synchronized(fixture.payload) { fixture.payload.size() })
        } finally {
            gate.cancel(owner); serving.cancelAndJoin()
            fixture.channel.retireLocally(); other.retireLocally()
        }
    }

    @Test fun revocationAfterResponsePreparationCanDenyBeforeAnyWriteAttaches() = runBlocking<Unit> {
        val fixture = AgentChannelHarness()
        fixture.channel.confirm()
        val lease = requireNotNull(fixture.gate.reserve("owner"))
        fixture.gate.cancel("owner")
        try {
            assertFalse(fixture.gate.transmit(lease, fixture::abortSocket, abortUnstarted = false) {
                error("revoked response must not enter the writer")
            })
            assertFalse(fixture.socketAborted.get())
            assertTrue(fixture.gate.transmitFailure(lease, fixture::abortSocket) { frame ->
                fixture.channel.beginFailureWrite(lease)
                fixture.channel.outputStream.write(frame)
                fixture.channel.outputStream.flush()
                fixture.channel.endWrite()
            })
            assertArrayEquals(SharedSSHAgent.failure(), synchronized(fixture.payload) { fixture.payload.toByteArray() })
            assertFalse(fixture.socketAborted.get())
        } finally { fixture.gate.release(lease); fixture.channel.retireLocally() }
    }

    @Test fun revokedFailureKeepsAdmissionUntilItDrainsAndSurvivesRepeatedRevocation() = runBlocking<Unit> {
        val fixture = AgentChannelHarness()
        fixture.channel.confirm()
        val lease = requireNotNull(fixture.gate.reserve("owner/channel"))
        fixture.gate.cancel("owner")
        val entered = CompletableDeferred<Unit>()
        val release = java.util.concurrent.CountDownLatch(1)
        val writing = async {
            fixture.gate.transmitFailure(lease, fixture::abortSocket) { frame ->
                fixture.channel.beginFailureWrite(lease)
                assertTrue(fixture.channel.isOpen())
                assertFalse(fixture.gate.isAuthorised(lease))
                entered.complete(Unit)
                release.await()
                fixture.channel.outputStream.write(frame)
                fixture.channel.outputStream.flush()
                fixture.channel.endWrite()
            }
        }
        try {
            withTimeout(2000) { entered.await() }
            assertNull(fixture.gate.reserve("overflow"))
            fixture.gate.cancel("owner")
            assertFalse(fixture.socketAborted.get())
            release.countDown()
            assertTrue(withTimeout(2000) { writing.await() })
            assertArrayEquals(SharedSSHAgent.failure(), synchronized(fixture.payload) { fixture.payload.toByteArray() })
            assertFalse(fixture.socketAborted.get())
            fixture.gate.release(lease)
            val next = requireNotNull(fixture.gate.reserve("next"))
            fixture.gate.release(next)
        } finally { release.countDown(); fixture.gate.release(lease); fixture.channel.retireLocally() }
    }

    @Test fun failureCannotReplaceSignatureTransmissionAfterItStarted() = runBlocking<Unit> {
        val fixture = AgentChannelHarness(window = 0)
        fixture.channel.confirm()
        val lease = requireNotNull(fixture.gate.reserve("owner"))
        val entered = CompletableDeferred<Unit>()
        val writing = async {
            try { fixture.gate.transmit(lease, { fixture.channel.abortOutput(); fixture.abortSocket() }) {
                fixture.channel.beginWrite(lease)
                entered.complete(Unit)
                fixture.channel.outputStream.write(byteArrayOf(0,0,0,1,14))
                fixture.channel.outputStream.flush()
            } } catch (_: Exception) { false }
        }
        try {
            withTimeout(2000) { entered.await() }
            fixture.gate.cancel("owner")
            assertFalse(fixture.gate.transmitFailure(lease, fixture::abortSocket) { error("must not relax an old signature fence") })
            fixture.channel.handle(net.schmizz.sshj.common.Message.CHANNEL_WINDOW_ADJUST, SSHPacket().putUInt32(65536))
            assertFalse(withTimeout(2000) { writing.await() })
            assertEquals(0, synchronized(fixture.payload) { fixture.payload.size() })
            assertTrue(fixture.socketAborted.get())
        } finally { fixture.abortSocket(); fixture.gate.release(lease); fixture.channel.retireLocally() }
    }

    @Test fun undrainedFailureStillHasAFiveSecondAbortDeadline() = runBlocking<Unit> {
        val fixture = AgentChannelHarness(window = 0)
        fixture.channel.confirm()
        val lease = requireNotNull(fixture.gate.reserve("owner"))
        fixture.gate.cancel("owner")
        try {
            val started = System.nanoTime()
            val delivered = withTimeout(7000) {
                fixture.gate.transmitFailure(lease, { fixture.channel.abortOutput(); fixture.abortSocket() }) { frame ->
                    fixture.channel.beginFailureWrite(lease)
                    fixture.channel.outputStream.write(frame)
                    fixture.channel.outputStream.flush()
                }
            }
            assertFalse(delivered)
            assertTrue("denial was rejected before its drain deadline", System.nanoTime() - started >= 4_500_000_000L)
            assertTrue(fixture.socketAborted.get())
            assertEquals(0, synchronized(fixture.payload) { fixture.payload.size() })
        } finally {
            fixture.gate.release(lease)
            fixture.channel.handle(net.schmizz.sshj.common.Message.CHANNEL_WINDOW_ADJUST, SSHPacket().putUInt32(65536))
            fixture.channel.retireLocally()
        }
    }
}
