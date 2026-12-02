package com.igng.opencode.lagoon.core.ssh

import com.igng.opencode.lagoon.core.OPENCODE_MIN_MAJOR_VERSION
import com.igng.opencode.lagoon.core.SshFailure
import com.igng.opencode.lagoon.core.SshFailureKind
import com.igng.opencode.lagoon.core.openCodeMajorVersion
import java.net.URI
import java.util.concurrent.CancellationException

internal enum class OpenCodeServiceIntent(val command: String, val label: String) {
  START("start", "启动服务"),
  RESTART("restart", "重启服务")
}
internal data class OpenCodeServiceResult(
  val installed: Boolean,
  val intent: OpenCodeServiceIntent,
  val version: String? = null,
  val exitCode: Int? = null,
  val url: URI? = null
) {
  val ok: Boolean get() = installed && versionSupported && exitCode == 0 && url != null
  private val versionSupported: Boolean
    get() = openCodeMajorVersion(version)?.let { it >= OPENCODE_MIN_MAJOR_VERSION } == true

  fun summary(): String = when {
    !installed -> "设备上没有找到 opencode 命令，请先安装 OpenCode 2.x"
    !versionSupported -> "设备上的 OpenCode 是 ${version ?: "未知版本"}，需要 2.x 才能使用原生连接"
    exitCode != 0 -> "OpenCode ${intent.label}失败（退出码 $exitCode）"
    !ok -> "OpenCode ${intent.label}结果未确认，请刷新检测"
    intent == OpenCodeServiceIntent.RESTART -> "OpenCode 已重启并就绪 · $version"
    else -> "OpenCode 服务已就绪 · $version"
  }
}

/** Only an explicit user action can run a service command, and only for the default slot. */
internal class SshOpenCodeService(private val transport: SshTransport) {
  fun run(intent: OpenCodeServiceIntent, registrationPath: String?): OpenCodeServiceResult {
    if (registrationPath != null) throw SshFailure(
      SshFailureKind.OTHER, "请在设备上管理此 OpenCode 实例，然后刷新连接", retryable = false
    )
    val result = try {
      transport.exec(script(intent), 45_000)
    } catch (cancel: CancellationException) {
      throw cancel
    } catch (_: Exception) {
      throw SshFailure(SshFailureKind.OTHER, "OpenCode ${intent.label}结果未确认，请刷新检测", retryable = true)
    }
    fun unconfirmed(): Nothing = throw SshFailure(
      SshFailureKind.OTHER, "OpenCode ${intent.label}结果未确认，请刷新检测", retryable = true
    )
    if (result.exitCode != 0 || result.stdout.length > 64 * 1024) unconfirmed()
    val lines = result.stdout.lineSequence().toList()
    fun tagged(key: String): String? {
      val prefix = "LAGOON_OC_$key "
      return lines.filter { it.startsWith(prefix) }.singleOrNull()?.removePrefix(prefix)?.trim()?.takeIf(String::isNotEmpty)
    }
    val installed = when (tagged("INSTALLED")) {
      "0" -> false
      "1" -> true
      else -> unconfirmed()
    }
    if (!installed) return OpenCodeServiceResult(false, intent)
    if (tagged("ACTION") != intent.command) unconfirmed()
    val version = tagged("VERSION")?.take(200) ?: unconfirmed()
    val exitCode = tagged("EXIT")?.toIntOrNull() ?: unconfirmed()
    val url = if (exitCode == 0) tagged("URL")?.let(::parseLoopbackUrl) ?: unconfirmed() else null
    return OpenCodeServiceResult(true, intent, version, exitCode, url)
  }

  companion object {
    internal fun parseLoopbackUrl(value: String): URI? = runCatching { URI(value) }.getOrNull()?.takeIf {
      it.scheme == "http" && it.rawUserInfo == null && it.rawQuery == null && it.rawFragment == null &&
        it.rawPath in listOf("", "/") && it.host in setOf("127.0.0.1", "localhost", "[::1]", "::1") &&
        it.port in 1..65535
    }

    /** The official start command ensures a service even when it is already running. */
    internal fun script(intent: OpenCodeServiceIntent): String = SshExecutableSearch.prologue + "\n" + """
      if ! command -v opencode >/dev/null 2>&1; then
        printf '%s\n' 'LAGOON_OC_INSTALLED 0'
        exit 0
      fi
      printf '%s\n' 'LAGOON_OC_INSTALLED 1'
      lagoon_version=§(opencode --version 2>/dev/null | head -n 1 | tr -d '\r')
      lagoon_version="§{lagoon_version#opencode }"
      lagoon_version="§{lagoon_version#v}"
      printf 'LAGOON_OC_VERSION %s\n' "§lagoon_version"
      printf 'LAGOON_OC_ACTION %s\n' '${intent.command}'
      case "§lagoon_version" in
        [2-9].*|[1-9][0-9].*) ;;
        *) printf '%s\n' 'LAGOON_OC_EXIT 64'; exit 0 ;;
      esac
      lagoon_url=§(opencode service '${intent.command}' 2>/dev/null)
      lagoon_code=§?
      printf 'LAGOON_OC_EXIT %s\n' "§lagoon_code"
      case "§lagoon_url" in
        *'
'*) ;;
        http://*) printf 'LAGOON_OC_URL %s\n' "§lagoon_url" ;;
      esac
    """.trimIndent().replace('§', '$')
  }
}
