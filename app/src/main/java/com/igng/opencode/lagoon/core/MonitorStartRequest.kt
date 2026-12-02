package com.igng.opencode.lagoon.core

/** Tracks the in-flight Android service start and bounds retry to a new foreground opportunity. */
internal class MonitorStartRequest {
  private var requested = false
  private var failedInForeground = false

  fun request(): Boolean {
    if (requested || failedInForeground) return false
    requested = true
    return true
  }

  fun serviceRunning(active: Boolean) { requested = active }

  fun failed() {
    requested = false
    failedInForeground = true
  }

  fun foregroundOpportunity() { failedInForeground = false }
}
