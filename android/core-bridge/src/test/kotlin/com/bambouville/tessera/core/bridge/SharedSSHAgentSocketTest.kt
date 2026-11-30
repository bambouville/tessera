package com.bambouville.tessera.core.bridge

import java.io.File
import java.nio.file.Files
import java.util.UUID
import java.util.concurrent.TimeUnit
import org.junit.Assert.*
import org.junit.Test

class SharedSSHAgentSocketTest {
    @Test fun routingMatrixAndSessionQualifiedSplit() {
        for (forwarding in listOf(false, true)) for (tmux in listOf(false, true)) for (mosh in listOf(false, true)) {
            val command = SharedSSHAgent.socketCommand("tessera-test", forwarding, tmux, mosh)
            assertEquals(forwarding && tmux && !mosh, command.contains("tessera_agent_result="))
            assertFalse(command.contains("set-environment -g"))
            if (forwarding && tmux && !mosh) {
                assertTrue(command.contains("/private/tmp/ssh-"))
                assertTrue(command.contains("TMPDIR"))
                assertTrue(command.contains(" -e \"SSH_AUTH_SOCK=${'$'}link\""))
                assertTrue(command.contains("-t '=tessera-test:'"))
            }
        }
        assertEquals("split-window -h -b -t '$4:@7.%12' -e COLORTERM=truecolor",
            SharedTmuxCommands.splitPane("%12", true, true, 4, 7))
        assertEquals("split-window -v -t %12 -e COLORTERM=truecolor", SharedTmuxCommands.splitPane("%12", false, false))
        for ((session, window) in listOf(4 to null, null to 7)) {
            assertThrows(IllegalArgumentException::class.java) { SharedTmuxCommands.splitPane("%12", true, false, session, window) }
        }
    }

    @Test fun maximumSessionNamesHaveBoundedLinesAndParseInLoginShells() {
        // HostListScreen caps typed names at 100 chars. Imported/persisted
        // targets use the shared validator's larger 256-byte allowance.
        for (size in listOf(100, 256)) {
            val name = "x".repeat(size)
            assertTrue(SharedTargetValidation.isValidTmuxSessionName(name))
            for (forwarding in listOf(false, true)) for (geometry in listOf(false, true)) {
                val command = SharedSSHAgent.socketCommand(name, forwarding, true, false, geometry)
                for (line in command.split('\n')) {
                    assertTrue("${line.encodeToByteArray().size + 1}: $line",
                        line.encodeToByteArray().size + 1 < MAXIMUM_PTY_LINE_BYTES)
                }
                for (shell in listOf("/bin/sh", "/bin/bash", "/bin/zsh").filter { File(it).canExecute() }) {
                    val process = ProcessBuilder(shell, "-n", "-c", command).redirectErrorStream(true).start()
                    val output = process.inputStream.bufferedReader().readText()
                    assertTrue(process.waitFor(10, TimeUnit.SECONDS))
                    assertEquals("$shell: $output", 0, process.exitValue())
                }
            }
        }
        assertFalse(SharedTargetValidation.isValidTmuxSessionName("x".repeat(257)))
    }

    @Test fun foreignOwnedSshDirectoryIsRefusedWithoutChangingEnvironment() {
        val home = Files.createTempDirectory("tessera-agent-owner-")
        try {
            // Follow the .ssh link for ownership, as a dotfile manager does.
            // No chown, sudo, or writes to the foreign directory are needed.
            org.junit.Assume.assumeFalse("requires an unprivileged test runner",
                Files.getOwner(home) == Files.getOwner(File("/").toPath()))
            val ssh = home.resolve(".ssh")
            Files.createSymbolicLink(ssh, File("/").toPath())
            val command = SharedSSHAgent.socketCommand("tessera-test", true, true, false)
            val process = ProcessBuilder("/bin/sh", "-c", command).redirectErrorStream(true).apply {
                environment()["HOME"] = home.toString()
                environment()["SSH_AUTH_SOCK"] = "/unchanged"
                // Force the PATH resolver's first branch without starting tmux.
                val bin = home.resolve("bin").toFile().apply { mkdir() }
                File(bin, "tmux").apply {
                    writeText("#!/bin/sh\nprintf 'SOCK=%s\\n' \"${'$'}SSH_AUTH_SOCK\"\n")
                    setExecutable(true)
                }
                environment()["PATH"] = "${bin.path}:/usr/bin:/bin"
            }.start()
            val output = process.inputStream.bufferedReader().readText()
            assertTrue(process.waitFor(10, TimeUnit.SECONDS))
            assertEquals(output, 0, process.exitValue())
            assertTrue(output, output.contains("__TESSERA_AGENT_SOCKET_destination__"))
            assertTrue(output, output.contains("SOCK=/unchanged"))
            assertEquals("/", Files.readSymbolicLink(ssh).toString())
        } finally {
            // File.deleteRecursively can traverse directory symlinks.
            Files.deleteIfExists(home.resolve(".ssh"))
            home.toFile().deleteRecursively()
        }
    }

    @Test fun generatedPosixShellPreservesUserSetupAndRefreshesSocket() {
        val root = Files.createTempDirectory(File("/tmp").toPath(), "ts-").toFile()
        val socketDir = File("/tmp/ssh-tessera-${UUID.randomUUID()}").apply { mkdir() }
        try {
            val home = File(root, "home with ' quote").apply { mkdir() }
            val bin = File(root, "bin").apply { mkdir() }
            File(bin, "tmux").apply {
                writeText("#!/bin/sh\nif [ \"${'$'}1\" = -V ]; then printf 'tmux %s\\n' \"${'$'}{TEST_TMUX_VERSION:-3.4}\"; exit; fi\nif [ \"${'$'}1\" = display-message ]; then [ \"${'$'}TEST_NO_SESSION\" != 1 ] || exit 1; echo '$7:tessera-test'; exit; fi\nif [ \"${'$'}1\" = set-option ]; then echo 0123456789abcdef0123456789abcdef; exit; fi\nif [ \"${'$'}1\" = set-environment ]; then exit; fi\nif [ \"${'$'}1\" = show-options ]; then printf %s \"${'$'}TEST_UPDATE_ENV\"; exit; fi\nprintf 'SOCK=%s\\n' \"${'$'}SSH_AUTH_SOCK\"\n")
                setExecutable(true)
            }
            val first = File(socketDir, "agent.first").path
            val second = File(socketDir, "agent.second").path
            // Binding leaves the socket file behind after close; the script only checks `-S`.
            for (path in listOf(first, second)) {
                bindUnixSocketFile(path)
            }
            val env = mutableMapOf("HOME" to home.path, "SSH_AUTH_SOCK" to first,
                "PATH" to "${bin.path}:/usr/bin:/bin:/usr/sbin:/sbin", "TMPDIR" to root.path)
            val ssh = File(home, ".ssh")
            val link = File(ssh, "ta-0123456789abcdef0123456789abcdef").toPath()
            val command = SharedSSHAgent.socketCommand("tessera-test", true, true, false)
            fun run(): String {
                val process = ProcessBuilder("/bin/sh", "-c", command).redirectErrorStream(true)
                    .apply { environment().putAll(env) }.start()
                val result = process.inputStream.bufferedReader().readText()
                assertTrue(process.waitFor(10, TimeUnit.SECONDS))
                assertEquals(result, 0, process.exitValue())
                return result
            }
            assertTrue(run().contains("__TESSERA_AGENT_SOCKET_ready__"))
            assertEquals(first, Files.readSymbolicLink(link).toString())
            val managed = File(home, "managed-ssh")
            Files.move(ssh.toPath(), managed.toPath())
            Files.setPosixFilePermissions(managed.toPath(), java.nio.file.attribute.PosixFilePermissions.fromString("rwxrwxrwx"))
            Files.createSymbolicLink(ssh.toPath(), managed.toPath())
            env["SSH_AUTH_SOCK"] = second
            assertTrue(run().contains("SOCK=$link"))
            assertEquals(second, Files.readSymbolicLink(link).toString())
            Files.createSymbolicLink(File(ssh, "rc").toPath(), File("missing").toPath())
            env["SSH_AUTH_SOCK"] = first
            assertTrue(run().contains("__TESSERA_AGENT_SOCKET_rc__"))
            assertEquals(second, Files.readSymbolicLink(link).toString())
            Files.delete(File(ssh, "rc").toPath())
            Files.delete(link)
            File(link.toString()).writeText("owned")
            assertTrue(run().contains("__TESSERA_AGENT_SOCKET_destination__"))
            assertEquals("owned", File(link.toString()).readText())
            Files.delete(link)
            Files.createSymbolicLink(link, File("/custom/agent.sock").toPath())
            assertTrue(run().contains("__TESSERA_AGENT_SOCKET_target__"))
            assertEquals("/custom/agent.sock", Files.readSymbolicLink(link).toString())
            Files.delete(link)
            env["SSH_AUTH_SOCK"] = "/custom/agent.sock"
            assertTrue(run().contains("__TESSERA_AGENT_SOCKET_source__"))
            assertFalse(Files.exists(link))
            env["SSH_AUTH_SOCK"] = first
            File(bin, "ln").apply { writeText("#!/bin/sh\nexit 1\n"); setExecutable(true) }
            val failed = run()
            assertTrue(failed.contains("__TESSERA_AGENT_SOCKET_failed__"))
            assertTrue(failed.contains("SOCK=$first"))
            assertFalse(Files.exists(link))
            env["TEST_TMUX_VERSION"] = "3.1"
            env["TEST_NO_SESSION"] = "1"
            env["TEST_UPDATE_ENV"] = "DISPLAY"
            assertTrue(run().contains("__TESSERA_AGENT_SOCKET_environment__"))
            assertFalse(Files.exists(link))
        } finally {
            val ssh = File(root, "home with ' quote/.ssh").toPath()
            if (Files.isSymbolicLink(ssh)) Files.delete(ssh)
            root.deleteRecursively()
            socketDir.deleteRecursively()
        }
    }
    private companion object {
        // Contract shared with AutoTmuxCommands.maximumPTYLineBytes.
        const val MAXIMUM_PTY_LINE_BYTES = 1024

        /// Unit tests compile against android.jar, which lacks the JDK 16
        /// Unix-domain channel API, but run on the host JDK, which has it.
        fun bindUnixSocketFile(path: String) {
            val family = Class.forName("java.net.StandardProtocolFamily").getField("UNIX").get(null)
            val address = Class.forName("java.net.UnixDomainSocketAddress")
                .getMethod("of", String::class.java).invoke(null, path) as java.net.SocketAddress
            val channel = java.nio.channels.ServerSocketChannel::class.java
                .getMethod("open", java.net.ProtocolFamily::class.java)
                .invoke(null, family) as java.nio.channels.ServerSocketChannel
            channel.use { it.bind(address) }
        }
    }
}
