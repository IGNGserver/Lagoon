package com.igng.opencode.lagoon.core.ssh

import com.igng.opencode.lagoon.core.RemoteExecResult
import com.igng.opencode.lagoon.core.SshFailure
import java.io.File
import java.io.InputStream
import java.io.OutputStream
import java.nio.file.Files
import java.util.concurrent.TimeUnit
import org.junit.Assert.*
import org.junit.Assume.assumeTrue
import org.junit.Test

class SshOpenCodeServiceTest {
  @Test fun startUsesEnsureForBothRunningAndStoppedAndRestartIsExplicit() {
    withCli { fixture ->
      for (running in listOf(true, false)) {
        fixture.running = running
        val started = SshOpenCodeService(fixture).run(OpenCodeServiceIntent.START, null)
        assertTrue(started.ok)
        assertEquals("2.2.6", started.version)
        assertEquals("http://127.0.0.1:49374", started.url.toString())
        assertEquals(listOf("--version", "service start"), fixture.takeCommands())
      }
      val restarted = SshOpenCodeService(fixture).run(OpenCodeServiceIntent.RESTART, null)
      assertTrue(restarted.ok)
      assertEquals(listOf("--version", "service restart"), fixture.takeCommands())
    }
  }

  @Test fun shellFailureAndIncompleteResultAreNotSuccessful() {
    withCli { fixture ->
      fixture.cliExit = 17
      val failed = SshOpenCodeService(fixture).run(OpenCodeServiceIntent.START, null)
      assertFalse(failed.ok)
      assertEquals(17, failed.exitCode)
      fixture.cliExit = 0

      for (marker in listOf("ACTION", "VERSION", "EXIT", "URL")) {
        fixture.dropMarker = marker
        val failure = runCatching { SshOpenCodeService(fixture).run(OpenCodeServiceIntent.START, null) }.exceptionOrNull()
        assertTrue(failure is SshFailure)
        assertTrue(failure?.message.orEmpty().contains("未确认"))
      }
    }
  }

  @Test fun oldBinaryAndSecondRegistrationNeverReceiveServiceCommands() {
    withCli { fixture ->
      fixture.version = "opencode v1.18.18"
      val result = SshOpenCodeService(fixture).run(OpenCodeServiceIntent.START, null)
      assertFalse(result.ok)
      assertTrue(result.summary().contains("需要 2.x"))
      assertEquals(listOf("--version"), fixture.takeCommands())

      val failure = runCatching {
        SshOpenCodeService(fixture).run(OpenCodeServiceIntent.RESTART, "/home/fixture/.local/state/opencode/service-local.json")
      }.exceptionOrNull()
      assertTrue(failure is SshFailure)
      assertEquals(emptyList<String>(), fixture.takeCommands())
    }
  }

  private fun withCli(block: (ShellFixture) -> Unit) {
    assumeTrue(File("/bin/sh").canExecute())
    val directory = Files.createTempDirectory("opencode-service-cli").toFile()
    try { block(ShellFixture(directory)) } finally { directory.deleteRecursively() }
  }

  private class ShellFixture(private val root: File) : SshTransport {
    private val bin = File(root, "bin").apply { mkdir() }
    private val ready = File(root, "ready")
    private val commands = File(root, "commands")
    var version = "opencode v2.2.6"
    var running = false
    var cliExit = 0
    var dropMarker: String? = null

    init {
      File(bin, "opencode").apply {
        writeText("""
          #!/bin/sh
          printf '%s\n' "§*" >> "§COMMANDS"
          case "§*" in
            --version) printf '%s\n' "§VERSION" ;;
            'service status') if [ -f "§READY" ]; then printf '%s\n' 'http://127.0.0.1:49374'; else printf '%s\n' stopped; fi ;;
            'service start'|'service restart')
              [ "§CLI_EXIT" -eq 0 ] || exit "§CLI_EXIT"
              if [ "§*" = 'service restart' ]; then rm -f "§READY"; fi
              touch "§READY"
              printf '%s\n' 'http://127.0.0.1:49374' ;;
            *) exit 99 ;;
          esac
        """.trimIndent().replace('§', '$') + "\n")
        setExecutable(true)
      }
    }

    fun takeCommands(): List<String> = commands.takeIf(File::exists)?.readLines().orEmpty().also { commands.delete() }

    override val isClosed = false
    override fun exec(script: String, timeoutMillis: Long): RemoteExecResult {
      if (running) ready.createNewFile() else ready.delete()
      val process = ProcessBuilder("/bin/sh", "-c", script)
        .redirectErrorStream(true).apply {
          environment()["HOME"] = root.absolutePath
          environment()["PATH"] = "${bin.absolutePath}:/usr/bin:/bin"
          environment()["READY"] = ready.absolutePath
          environment()["COMMANDS"] = commands.absolutePath
          environment()["VERSION"] = version
          environment()["CLI_EXIT"] = cliExit.toString()
        }.start()
      check(process.waitFor(5, TimeUnit.SECONDS))
      val output = process.inputStream.bufferedReader().readLines()
        .filterNot { marker -> dropMarker?.let { marker.startsWith("LAGOON_OC_$it ") } == true }
        .joinToString("\n")
      return RemoteExecResult(process.exitValue(), output, "")
    }
    override fun openTunnel(host: String, port: Int, input: InputStream, output: OutputStream): TunnelConnection =
      throw UnsupportedOperationException()
    override fun openExecChannel(script: String): SshExecChannel = throw UnsupportedOperationException()
    override fun probeTunnel(host: String, port: Int, timeoutMillis: Long) = false
    override fun ping(timeoutMillis: Long) = false
    override fun close() = Unit
  }
}
