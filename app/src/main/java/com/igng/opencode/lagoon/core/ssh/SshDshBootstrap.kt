package com.igng.opencode.lagoon.core.ssh

import com.igng.opencode.lagoon.core.DEFAULT_DSH_LAUNCH_COMMAND
import com.igng.opencode.lagoon.core.SshDshEndpoint
import com.igng.opencode.lagoon.core.RemoteExecResult
import com.igng.opencode.lagoon.core.SshFailure
import com.igng.opencode.lagoon.core.SshFailureKind
import com.igng.opencode.lagoon.core.SshShell
import java.net.URI

internal data class SshDshRecordProbe(
  val home: String? = null,
  val pid: Int? = null,
  val sameCommand: Boolean = false,
  /** The launch URL recorded for this instance (redact before showing it). */
  val launchLine: String? = null
)

/**
 * Manages Lagoon's own `dsh web` under `~/.lagoon-ssh-dsh` with a private inter-client lock.
 *
 * DSH is a multi-instance server: every `dsh web` process gets its own launch token and its own
 * port, so a `dsh web` that the user started (Desktop, the CLI, an older Lagoon) is never a reason
 * to refuse to connect. This bootstrap only ever manages the instance it recorded itself; unverifiable
 * or stale records are treated as absent and replaced, and a process that cannot be proven to be
 * ours is never signalled. Legacy dsh-Go records under `~/.dsh-app-remote` stay read-only and are
 * reused only when process generation and launch configuration still agree.
 *
 * The server binds `127.0.0.1` on an OS-assigned port and is reached through the SSH tunnel.
 */
internal class SshDshBootstrap(
  private val transport: SshTransport,
  private val launchCommand: String = DEFAULT_DSH_LAUNCH_COMMAND,
  private val workingDirectory: String? = null,
  private val startTimeoutSeconds: Int = DEFAULT_START_TIMEOUT_SECONDS
) {
  private val command = launchCommand.trim().ifBlank { DEFAULT_DSH_LAUNCH_COMMAND }

  fun ensureRunning(forceRestart: Boolean = false, onDetail: (String) -> Unit = {}): SshDshEndpoint {
    if (forceRestart) throw SshFailure(
      SshFailureKind.DSH_START,
      "不能自动重启已有的 DSH 服务",
      "为避免中断其他客户端，请先在电脑上确认并处理已有服务。",
      retryable = false
    )
    onDetail("正在检查远端的 dsh web")
    return start()
  }

  /** Read-only observation of the instance this client recorded (pid/url only, never a start). */
  fun probe(): SshDshRecordProbe {
    val result = transport.exec(probeScript(), 20_000)
    if (looksLikeMissingShell(result)) {
      throw SshFailure(SshFailureKind.NO_SHELL, "远端没有 POSIX shell，无法启动 dsh web", tail(result), retryable = false)
    }
    if (result.stdout.contains("LAGOON unusable")) throw unusableStateFailure()
    if (result.exitCode != 0) throw SshFailure(SshFailureKind.DSH_START, "无法检查远端 DSH 服务", retryable = true)
    return parseProbe(result.stdout)
  }

  /** The complete check-and-start transaction runs in one remote shell while holding our lock. */
  fun start(): SshDshEndpoint {
    val result = transport.exec(startScript(), (startTimeoutSeconds.coerceIn(5, 600) + 45) * 1_000L)
    if (looksLikeMissingShell(result)) {
      throw SshFailure(SshFailureKind.NO_SHELL, "远端没有 POSIX shell，无法启动 dsh web", tail(result), retryable = false)
    }
    return parseStart(result)
  }

  /** The recorded state directory belongs to another user or is not a directory: never touch it. */
  private fun unusableStateFailure() = SshFailure(
    SshFailureKind.DSH_START,
    "无法使用远端 DSH 状态目录",
    "电脑上的 ~/.lagoon-ssh-dsh 不是普通目录或不属于当前用户。请处理该路径后重试；已有的 DSH 服务不会被停止。",
    retryable = false
  )

  // ---------------------------------------------------------------- scripts
  // § stands for a shell dollar so scripts remain readable in Kotlin raw strings.
  private fun shell(script: String): String = script.trimIndent().replace('§', '$') + "\n"

  private fun prelude(): String = buildString {
    appendLine("umask 077")
    appendLine("LC_ALL=C; export LC_ALL")
    appendLine("D=\"\$HOME/.lagoon-ssh-dsh\"")
    appendLine("LEGACY=\"\$HOME/.dsh-app-remote\"")
    appendLine("REQUEST_COMMAND=${SshShell.quote(command)}")
    appendLine("REQUEST_CWD=${SshShell.quote(workingDirectory?.trim().orEmpty())}")
    // Only the default launch command is bound to the global dsh install version: a custom command
    // may be a wrapper with its own lifecycle and must keep the old "reuse while verifiable" rule.
    appendLine("TRACK_INSTALL=${if (command == DEFAULT_DSH_LAUNCH_COMMAND) 1 else 0}")
    appendLine("export D")
    append(shell("""
      _st() {
        if [ -r "/proc/§1/stat" ]; then
          S=§(cat "/proc/§1/stat" 2>/dev/null) || return 1
          S=§{S##*) }
          set -f; set -- §S; set +f
          [ "§#" -ge 20 ] || return 1
          shift 19
          printf '%s\n' "§1"
        else
          ps -p "§1" -o lstart= 2>/dev/null
        fi
      }
      # Classify one managed path into §KIND: absent, ours, or other (symlink / foreign owner).
      # Observation is read-only, including when inspecting a dsh-Go record.
      _kind() {
        KIND=absent
        [ -e "§1" ] || [ -L "§1" ] || return 0
        KIND=other
        [ ! -L "§1" ] || return 0
        case "§2" in dir) [ -d "§1" ] || return 0;; file) [ -f "§1" ] || return 0;; *) return 0;; esac
        OWN=§(stat -c '%u' "§1" 2>/dev/null) || OWN=§(stat -f '%u' "§1" 2>/dev/null) || return 0
        [ "§OWN" = "§(id -u)" ] || return 0
        KIND=ours
        return 0
      }
      # 0 = verified live candidate, 1 = absent/stale (safe to replace), 2 = untouchable.
      # A record that no longer matches the live process generation is stale, not a conflict:
      # reboots and PID reuse are the normal way a managed instance disappears.
      # The second argument enables the install-fingerprint check (managed directory only); the
      # legacy dsh-Go directory is read-only and never version-bound.
      _inspect() {
        SD=§1
        _kind "§SD" dir
        [ "§KIND" = other ] && return 2
        [ "§KIND" = ours ] || return 1
        _kind "§SD/web.pid" file
        [ "§KIND" = other ] && return 2
        [ "§KIND" = ours ] || return 1
        P=§(head -c 64 "§SD/web.pid" 2>/dev/null) || return 1
        case "§P" in ''|*[!0-9]*) return 1;; esac
        [ "§{#P}" -le 10 ] && [ "§P" -gt 1 ] 2>/dev/null || return 1
        kill -0 "§P" 2>/dev/null || return 1
        _kind "§SD/web.st" file
        [ "§KIND" = other ] && return 2
        [ "§KIND" = ours ] || return 1
        B=§(head -c 512 "§SD/web.st" 2>/dev/null) || return 1
        A=§(_st "§P") || return 1
        # BSD ps pads lstart with spaces; older clients may store a trimmed value. Compare the
        # canonical fields so the same process generation remains reusable on macOS.
        A=§(printf '%s\n' "§A" | awk '{§1=§1; print}')
        B=§(printf '%s\n' "§B" | awk '{§1=§1; print}')
        [ -n "§A" ] && [ "§A" = "§B" ] || return 1
        _kind "§SD/web.boot" file
        [ "§KIND" = other ] && return 2
        if [ "§KIND" = ours ]; then
          B=§(head -c 128 "§SD/web.boot" 2>/dev/null) || return 1
          A=§(head -c 128 /proc/sys/kernel/random/boot_id 2>/dev/null)
          [ -n "§A" ] && [ "§A" = "§B" ] || return 1
        fi
        # The recorded generation was launched from a specific dsh install. A changed install
        # (upgrade, reinstall) means the live process can no longer speak the harness protocol the
        # installed version writes, so it is stale even though the pid/command are ours.
        if [ "§2" = 1 ] && [ -n "§CURRENT_FP" ]; then
          _kind "§SD/web.ver" file
          [ "§KIND" = other ] && return 2
          [ "§KIND" = ours ] || return 1
          V=§(head -c 4096 "§SD/web.ver" 2>/dev/null) || return 1
          [ "§V" = "§CURRENT_FP" ] || return 1
        fi
        _kind "§SD/web.cmd" file
        [ "§KIND" = other ] && return 2
        [ "§KIND" = ours ] || return 1
        C=§(head -c 4096 "§SD/web.cmd" 2>/dev/null) || return 1
        [ "§C" = "§REQUEST_COMMAND" ] || return 1
        _kind "§SD/web.cwd" file
        [ "§KIND" = other ] && return 2
        if [ "§KIND" = ours ]; then
          C=§(head -c 4096 "§SD/web.cwd" 2>/dev/null) || return 1
          [ "§C" = "§REQUEST_CWD" ] || return 1
        else
          # Older shared records did not save cwd; do not assert a configured cwd was used.
          [ -z "§REQUEST_CWD" ] || return 1
        fi
        _kind "§SD/web.log" file
        [ "§KIND" = other ] && return 2
        [ "§KIND" = ours ] || return 1
        L=§(tail -c 65536 "§SD/web.log" 2>/dev/null | grep -E 'https?://[^ ]*[?&]token=' | tail -n 1)
        [ -n "§L" ] || return 1
        RESULT_PID=§P; RESULT_URL=§L
        return 0
      }
      # 0 = reusable now, 1 = start our own, 2 = our state path is untouchable.
      # A verified managed instance wins; otherwise a verified legacy (dsh-Go) record is reused
      # read-only; otherwise we start a private instance. An unverifiable legacy record is ignored,
      # never signalled and never a reason to fail.
      _existing() {
        OWN_STATUS=1; LEGACY_STATUS=1
        _inspect "§D" 1; OWN_STATUS=§?
        if [ "§OWN_STATUS" -eq 2 ]; then return 2; fi
        if [ "§OWN_STATUS" -eq 0 ]; then
          OWN_PID=§RESULT_PID; OWN_URL=§RESULT_URL
          printf 'LAGOON alive %s\nLAGOON samecmd\nLAGOON reused %s\nLAGOON source managed\nLAGOON url %s\n' "§OWN_PID" "§OWN_PID" "§OWN_URL"
          return 0
        fi
        _inspect "§LEGACY" 0; LEGACY_STATUS=§?
        if [ "§LEGACY_STATUS" -eq 0 ]; then
          LEGACY_PID=§RESULT_PID; LEGACY_URL=§RESULT_URL
          printf 'LAGOON alive %s\nLAGOON samecmd\nLAGOON reused %s\nLAGOON source legacy\nLAGOON url %s\n' "§LEGACY_PID" "§LEGACY_PID" "§LEGACY_URL"
          return 0
        fi
        return 1
      }
      # Direct children of a pid. The launcher records the `sh -c` wrapper, whose child is the
      # actual dsh process; signalling only the wrapper would orphan that child on its port.
      _children() {
        ps -eo pid=,ppid= 2>/dev/null | awk -v p="§1" '§2==p {print §1}'
      }
      # Stop a previous generation that is provably ours (pid + recorded start stamp) but no longer
      # usable, so a lost token or an edited launch command cannot leave an orphan `dsh web` behind.
      # Anything that is not proven ours is left alone.
      _stop_ours() {
        _kind "§D/web.pid" file
        [ "§KIND" = ours ] || return 0
        _kind "§D/web.st" file
        [ "§KIND" = ours ] || return 0
        P=§(head -c 64 "§D/web.pid" 2>/dev/null) || return 0
        case "§P" in ''|*[!0-9]*) return 0;; esac
        [ "§{#P}" -le 10 ] && [ "§P" -gt 1 ] 2>/dev/null || return 0
        kill -0 "§P" 2>/dev/null || return 0
        B=§(head -c 512 "§D/web.st" 2>/dev/null) || return 0
        A=§(_st "§P") || return 0
        A=§(printf '%s\n' "§A" | awk '{§1=§1; print}')
        B=§(printf '%s\n' "§B" | awk '{§1=§1; print}')
        [ -n "§A" ] && [ "§A" = "§B" ] || return 0
        _kind "§D/web.boot" file
        [ "§KIND" != other ] || return 0
        if [ "§KIND" = ours ]; then
          BOOT=§(head -c 128 /proc/sys/kernel/random/boot_id 2>/dev/null) || return 0
          [ -n "§BOOT" ] && [ "§BOOT" = "§(head -c 128 "§D/web.boot" 2>/dev/null)" ] || return 0
        fi
        KIDS=§(_children "§P")
        kill "§P" §KIDS 2>/dev/null || return 0
        i=0
        while kill -0 "§P" 2>/dev/null && [ "§i" -lt 50 ]; do sleep 0.1; i=§((i+1)); done
        A=§(_st "§P" | awk '{§1=§1; print}')
        [ "§A" = "§B" ] && kill -9 "§P" 2>/dev/null
        return 0
      }
      _lock_id() {
        stat -c '%d:%i' "§1" 2>/dev/null || stat -f '%d:%i' "§1" 2>/dev/null
      }
      _same_lock() {
        [ -n "§1" ] && [ "§(_lock_id "§LOCK")" = "§1" ] &&
          [ "§(head -c 64 "§LOCK" 2>/dev/null)" = "§2" ]
      }
      _unlock() {
        if _same_lock "§MY_LOCK" "§§"; then rm -f "§LOCK" 2>/dev/null; fi
      }
      # The stable guard inode serializes acquisition, reaping, and release. The OS releases its
      # file-description lock even when the bootstrap is killed. Keep the PID marker readable by
      # earlier clients and record its inode and process generation separately in the guard.
      _lock() {
        LOCK="§D/.bootstrap.lock"
        GUARD="§D/.bootstrap.guard"
        _kind "§GUARD" file
        [ "§KIND" != other ] || { printf 'LAGOON unusable\n'; return 1; }
        if command -v flock >/dev/null 2>&1; then
          _try_guard() { flock -n 9; }
        elif command -v perl >/dev/null 2>&1; then
          _try_guard() {
            perl -MFcntl=:flock -e 'open(my §fh, ">&", 9) or exit 1; exit(flock(§fh, LOCK_EX | LOCK_NB) ? 0 : 1)'
          }
        else
          _existing
          case "§?" in 0) exit 0;; 2) printf 'LAGOON unusable\n'; return 1;; esac
          printf 'LAGOON nolock\n'; return 1
        fi
        exec 9>>"§GUARD"
        TICKS=${startTimeoutSeconds.coerceIn(5, 600) * 10}
        WAIT_TICKS=0
        until _try_guard; do
          WAIT_TICKS=§((WAIT_TICKS+1))
          [ "§WAIT_TICKS" -le "§TICKS" ] || { printf 'LAGOON lockbusy\n'; return 1; }
          sleep 0.1
        done
        chmod 600 "§GUARD" || { printf 'LAGOON unusable\n'; return 1; }
        MY_STAMP=§(_st "§§")
        [ -n "§MY_STAMP" ] || { printf 'LAGOON lockbusy\n'; return 1; }
        while :; do
          _kind "§LOCK" file
          if [ "§KIND" = absent ] && ( set -C; printf '%s' "§§" > "§LOCK" ) 2>/dev/null; then
            MY_LOCK=§(_lock_id "§LOCK")
            trap '_unlock' 0
            [ -n "§MY_LOCK" ] && printf '%s\n%s\n' "§MY_LOCK" "§MY_STAMP" > "§GUARD" ||
              { printf 'LAGOON metadata\n'; return 1; }
            return 0
          fi
          WAIT_TICKS=§((WAIT_TICKS+1))
          [ "§WAIT_TICKS" -le "§TICKS" ] || { printf 'LAGOON lockbusy\n'; return 1; }
          [ "§KIND" = ours ] || { sleep 0.1; continue; }
          OWNER_LOCK=§(_lock_id "§LOCK")
          OWNER=§(head -c 64 "§LOCK" 2>/dev/null)
          case "§OWNER" in
            ''|*[!0-9]*) ;;
            *)
              if [ "§{#OWNER}" -le 10 ] && [ "§OWNER" -gt 1 ] 2>/dev/null; then
                LIVE_STAMP=§(_st "§OWNER")
                DEAD=0
                if [ -z "§LIVE_STAMP" ] && ! kill -0 "§OWNER" 2>/dev/null; then
                  DEAD=1
                elif [ -n "§LIVE_STAMP" ]; then
                  {
                    IFS= read -r LAST_LOCK
                    IFS= read -r LAST_STAMP
                  } < "§GUARD"
                  if [ "§LAST_LOCK" = "§OWNER_LOCK" ] && [ -n "§LAST_STAMP" ] &&
                    [ "§LAST_STAMP" != "§LIVE_STAMP" ]; then DEAD=1; fi
                fi
                if [ "§DEAD" = 1 ] && _same_lock "§OWNER_LOCK" "§OWNER"; then
                  rm -f "§LOCK" 2>/dev/null && continue
                fi
              fi
              ;;
          esac
          sleep 0.1
        done
      }
      # Fingerprint of the dsh install this machine resolves right now. It must never run
      # `dsh --version`: invoking the binary is slow, may start side effects, and a broken or
      # unusual install would hang the whole bootstrap. Resolve with `command -v`, follow symlinks
      # by hand (readlink is the only portable primitive), then stat the real target.
      _fp() {
        FP=§(command -v dsh 2>/dev/null) || return 1
        [ -n "§FP" ] || return 1
        i=0
        while [ -L "§FP" ] && [ "§i" -lt 20 ]; do
          T=§(readlink "§FP" 2>/dev/null) || break
          [ -n "§T" ] || break
          case "§T" in
            /*) FP=§T ;;
            *) case "§FP" in */*) FP="§{FP%/*}/§T" ;; *) FP="§T" ;; esac ;;
          esac
          i=§((i+1))
        done
        [ -e "§FP" ] || return 1
        S=§(stat -c '%Y:%s' "§FP" 2>/dev/null) || S=§(stat -f '%m:%z' "§FP" 2>/dev/null) || return 1
        [ -n "§S" ] || return 1
        printf '%s|%s' "§FP" "§S"
      }
      # Empty when dsh is missing or unreadable (PATH anomalies): an unverifiable install must not
      # make an otherwise valid record look stale.
      CURRENT_FP=''
      if [ "§TRACK_INSTALL" = 1 ]; then CURRENT_FP=§(_fp); fi
    """))
  }

  private fun dshSearch(required: Boolean): String = buildString {
    appendLine(SshExecutableSearch.prologue)
    if (required) appendLine("if ! command -v dsh >/dev/null 2>&1; then printf 'LAGOON nodsh\\n'; exit 127; fi")
    appendLine("if command -v dsh >/dev/null 2>&1; then printf 'LAGOON dsh %s\\n' \"\$(command -v dsh)\"; fi")
  }

  fun probeScript(): String = buildString {
    append(prelude())
    appendLine("printf 'LAGOON home %s\\n' \"\$HOME\"")
    appendLine("_existing; S=\$?")
    appendLine("if [ \"\$S\" -eq 2 ]; then printf 'LAGOON unusable\\n'; fi")
    appendLine("true")
  }

  fun startScript(): String = buildString {
    append(prelude())
    appendLine("printf 'LAGOON home %s\\n' \"\$HOME\"")
    append(shell("""
      # Our own state directory is ours to create and tighten; a symlink or a foreign owner is not.
      _kind "§D" dir
      [ "§KIND" = other ] && { printf 'LAGOON unusable\n'; exit 70; }
      [ "§KIND" = ours ] || mkdir -m 700 "§D" 2>/dev/null || true
      _kind "§D" dir
      [ "§KIND" = ours ] || { printf 'LAGOON nodir\n'; exit 70; }
      chmod 700 "§D" || { printf 'LAGOON unusable\n'; exit 70; }
      _lock || exit 73
      _existing; STATE=§?
      if [ "§STATE" -eq 0 ]; then exit 0; fi
      if [ "§STATE" -eq 2 ]; then printf 'LAGOON unusable\n'; exit 70; fi
      for NAME in pid st boot ver cmd cwd log; do
        _kind "§D/web.§NAME" file
        [ "§KIND" != other ] || { printf 'LAGOON unusable\n'; exit 70; }
      done
      # The previous generation is stale; stop it only if the existing record proves ownership.
      _stop_ours
    """))
    append(dshSearch(required = command == DEFAULT_DSH_LAUNCH_COMMAND))
    val cwd = workingDirectory?.trim()
    if (!cwd.isNullOrEmpty()) {
      appendLine("cd ${SshShell.remotePathExpr(cwd)} || { printf 'LAGOON nocwd\\n'; exit 71; }")
    }
    append(shell("""
      # Only our own stale metadata can be replaced; legacy files are never written or removed.
      rm -f "§D/web.pid" "§D/web.st" "§D/web.boot" "§D/web.ver" "§D/web.cmd" "§D/web.cwd" "§D/web.log" ||
        { printf 'LAGOON metadata\n'; exit 1; }
      printf '%s' "§REQUEST_COMMAND" > "§D/web.cmd" &&
        printf '%s' "§REQUEST_CWD" > "§D/web.cwd" &&
        : > "§D/web.log" || { printf 'LAGOON metadata\n'; exit 1; }
      NO_COLOR=1; export NO_COLOR
      N=''; if command -v nohup >/dev/null 2>&1; then N=nohup; fi
    """))
    val launch = "$command --host 127.0.0.1 --port 0 --no-open"
    appendLine("LAUNCH=${SshShell.quote(launch)}")
    appendLine("\$N sh -c 'eval \"\$1\" >>\"\$D/web.log\" 2>&1 & echo \$! >\"\$D/web.pid\"; wait' sh \"\$LAUNCH\" 9>&- >/dev/null 2>&1 &")
    append(shell("""
      i=0
      while [ ! -s "§D/web.pid" ] && [ "§i" -lt 20 ]; do sleep 0.1; i=§((i+1)); done
      P=§(head -c 64 "§D/web.pid" 2>/dev/null)
      case "§P" in ''|*[!0-9]*) printf 'LAGOON metadata\n'; exit 1;; esac
      [ "§{#P}" -le 10 ] && [ "§P" -gt 1 ] 2>/dev/null || { printf 'LAGOON metadata\n'; exit 1; }
      ST=§(_st "§P" 2>/dev/null)
      [ -n "§ST" ] || { printf 'LAGOON metadata\n'; exit 1; }
      # Pin the install this generation was launched from before the record becomes visible: an
      # interrupted bootstrap then still leaves a reusable, correctly versioned record.
      if [ -n "§CURRENT_FP" ]; then
        printf '%s' "§CURRENT_FP" > "§D/web.ver" || { printf 'LAGOON metadata\n'; exit 1; }
      else
        rm -f "§D/web.ver" 2>/dev/null
      fi
      printf '%s\n' "§ST" > "§D/web.st"
      if [ -r /proc/sys/kernel/random/boot_id ]; then
        head -c 128 /proc/sys/kernel/random/boot_id > "§D/web.boot" || { printf 'LAGOON metadata\n'; exit 1; }
      fi
      printf 'LAGOON started %s\nLAGOON source managed\n' "§P"
      i=0
    """))
    appendLine("while [ \"\$i\" -lt ${startTimeoutSeconds.coerceIn(5, 600)} ]; do")
    append(shell("""
        L=§(tail -c 65536 "§D/web.log" 2>/dev/null | grep -E 'https?://[^ ]*[?&]token=' | tail -n 1)
        if [ -n "§L" ]; then
          printf 'LAGOON url %s\n' "§L"; exit 0
        fi
        if ! kill -0 "§P" 2>/dev/null; then
          printf 'LAGOON exited\n'
          tail -n 20 "§D/web.log" 2>/dev/null | sed 's/^/LAGOON log /'
          exit 1
        fi
        if [ "§((i % 30))" -eq 0 ] && _same_lock "§MY_LOCK" "§§"; then touch "§LOCK" 2>/dev/null; fi
        sleep 1; i=§((i+1))
      done
      printf 'LAGOON timeout\n'
      tail -n 20 "§D/web.log" 2>/dev/null | sed 's/^/LAGOON log /'
      exit 1
    """))
  }

  // ---------------------------------------------------------------- parsing

  private fun parseProbe(stdout: String): SshDshRecordProbe {
    var home: String? = null
    var pid: Int? = null
    var same = false
    var url: String? = null
    for ((key, value) in tagged(stdout)) {
      when (key) {
        "home" -> home = value.ifBlank { null }
        "alive" -> pid = value.trim().toIntOrNull()
        "samecmd" -> same = true
        "url" -> url = value.trim().ifBlank { null }
      }
    }
    return SshDshRecordProbe(home, pid, same, url)
  }

  private fun parseStart(result: RemoteExecResult): SshDshEndpoint {
    var home: String? = null
    var dshPath: String? = null
    var pid: Int? = null
    var url: String? = null
    var noDsh = false
    var noCwd = false
    var exited = false
    var timedOut = false
    var unusable = false
    var lockBusy = false
    var noLockTool = false
    var metadataError = false
    var noDirectory = false
    var reused = false
    var ownershipDirectory: String? = null
    val log = ArrayList<String>()
    for ((key, value) in tagged(result.stdout)) {
      when (key) {
        "home" -> home = value.ifBlank { null }
        "dsh" -> dshPath = value.trim().ifBlank { null }
        "started" -> pid = value.trim().toIntOrNull()
        "reused" -> { pid = value.trim().toIntOrNull(); reused = true }
        "source" -> ownershipDirectory = when (value.trim()) {
          "managed" -> ".lagoon-ssh-dsh"
          "legacy" -> ".dsh-app-remote"
          else -> null
        }
        "url" -> url = value.trim()
        "nodsh" -> noDsh = true
        "nocwd" -> noCwd = true
        "exited" -> exited = true
        "timeout" -> timedOut = true
        "unusable" -> unusable = true
        "lockbusy" -> lockBusy = true
        "nolock" -> noLockTool = true
        "metadata" -> metadataError = true
        "nodir" -> noDirectory = true
        "log" -> log += value
      }
    }
    if (unusable) throw unusableStateFailure()
    if (noLockTool) throw SshFailure(
      SshFailureKind.DSH_START, "远端缺少 DSH 启动所需的锁工具",
      "请让 SSH 登录环境可以使用 flock 或 Perl。", retryable = false
    )
    if (lockBusy) throw SshFailure(
      SshFailureKind.DSH_START, "另一台设备正在启动这台电脑上的 DSH",
      "请稍后重试；若一直出现，请检查电脑上的 ~/.lagoon-ssh-dsh/.bootstrap.lock。", retryable = true
    )
    if (metadataError || noDirectory) throw SshFailure(
      SshFailureKind.DSH_START, "无法确认 DSH 启动状态",
      "请检查电脑上的 Lagoon 状态目录；已有进程不会被自动停止。", retryable = false
    )
    val parsed = url?.let(::parseLaunchLine)
    if (parsed != null && result.exitCode == 0 && pid != null && ownershipDirectory != null)
      return SshDshEndpoint(parsed.port, parsed.token, pid, reused = reused, home = home,
        dshPath = dshPath, ownershipStateDirectory = ownershipDirectory)
    if (parsed != null) throw SshFailure(
      SshFailureKind.DSH_START, "无法确认 DSH 服务身份", "现有服务不会被自动停止。", retryable = false
    )
    // 有启动链接但解析不出 loopback 端口：远端 profile/启动命令带了 `--public-url` 之类的配置，
    // 打印的不是 127.0.0.1:<port>。给出可执行的诊断，而不是笼统的「没能启动 dsh web」。
    if (url != null) {
      throw SshFailure(
        SshFailureKind.DSH_START,
        "远端 dsh web 没有监听 loopback 地址，SSH 隧道无法接入",
        listOf(
          "启动行：${SshShell.redactTokens(url)}",
          "SSH 模式需要一个 http://127.0.0.1:<端口> 形态的启动链接。请检查那台机器的 dsh web profile 是否配置了 publicUrl，或在「启动命令」里去掉 --public-url / --public-host。"
        ).joinToString("\n"),
        retryable = false
      )
    }
    val tail = SshShell.redactTokens(log.filter(String::isNotBlank).joinToString("\n")).trim()
    if (noCwd) {
      throw SshFailure(
        SshFailureKind.DSH_START,
        "远端工作目录不存在：${workingDirectory?.trim().orEmpty()}",
        tail,
        retryable = false
      )
    }
    if (noDsh || (exited && looksNotFound(tail))) {
      throw SshFailure(
        SshFailureKind.DSH_NOT_FOUND,
        if (command == DEFAULT_DSH_LAUNCH_COMMAND) "远端没有安装 dsh" else "远端找不到启动命令：$command",
        listOf(
          if (command == DEFAULT_DSH_LAUNCH_COMMAND) "在主机上运行：npm i -g @deepseek-ai/dsh" else "",
          tail
        ).filter(String::isNotBlank).joinToString("\n"),
        retryable = false
      )
    }
    if (timedOut) throw SshFailure(SshFailureKind.DSH_TIMEOUT, "dsh web 启动超时", tail)
    if (exited) throw SshFailure(SshFailureKind.DSH_START, "dsh web 启动后退出了", tail, retryable = false)
    throw SshFailure(SshFailureKind.DSH_START, "没能启动 dsh web", tail)
  }

  private fun tagged(stdout: String): Sequence<Pair<String, String>> = sequence {
    for (raw in stdout.lineSequence()) {
      val line = raw.trimEnd()
      if (!line.startsWith("LAGOON ")) continue
      val rest = line.removePrefix("LAGOON ")
      val space = rest.indexOf(' ')
      if (space < 0) yield(rest to "") else yield(rest.substring(0, space) to rest.substring(space + 1))
    }
  }

  private fun looksLikeMissingShell(result: RemoteExecResult): Boolean =
    !result.stdout.contains("LAGOON") &&
      Regex("'sh' is not recognized|sh: (command )?not found|command not found: sh|No such file or directory.*\\bsh\\b")
        .containsMatchIn(result.stderr)

  private fun tail(result: RemoteExecResult): String =
    listOf(result.stderr.trim(), result.stdout.trim()).filter(String::isNotBlank).joinToString("\n").take(4_000)

  private fun looksNotFound(log: String): Boolean =
    Regex("command not found|not found|No such file or directory|can't open|ENOENT", RegexOption.IGNORE_CASE)
      .containsMatchIn(log)

  internal companion object {
    /** First `dsh web` on a machine initializes `~/.dsh/profiles/web` (dependency install). */
    internal const val DEFAULT_START_TIMEOUT_SECONDS = 180

    internal fun parseLaunchLine(line: String): SshDshEndpoint? {
      val rawUrl = Regex("https?://[^\\s]+").find(line)?.value ?: return null
      return try {
        val uri = URI(rawUrl)
        if (!uri.scheme.equals("http", ignoreCase = true)) return null
        if (uri.userInfo != null || (uri.host != "127.0.0.1" && !uri.host.equals("localhost", ignoreCase = true))) return null
        if (uri.path != "/" || uri.fragment != null) return null
        val query = uri.rawQuery ?: return null
        if (!query.matches(Regex("token=[A-Za-z0-9._~-]+"))) return null
        val token = query.removePrefix("token=")
        val port = uri.port
        if (port !in 1..65535) return null
        SshDshEndpoint(port, token)
      } catch (_: Exception) {
        null
      }
    }
  }
}
