package com.igng.opencode.lagoon.core

/** A committed DSH session whose workspace attachment needs inspection. */
data class DshWorkspaceRecovery(
  val profile: ServerProfile,
  val sessionId: String,
  val sourceSessionId: String?,
  val directory: String,
  val session: Session? = null,
  val lookupError: String? = null
) {
  fun matches(state: LagoonState): Boolean = state.server?.sameRoute(profile) == true &&
    state.sessionId == sourceSessionId &&
    (sourceSessionId != null || normalizedDirectory(state.project?.directory.orEmpty()) == normalizedDirectory(directory))

  fun sameOperation(other: DshWorkspaceRecovery): Boolean = profile.sameRoute(other.profile) &&
    sourceSessionId == other.sourceSessionId && normalizedDirectory(directory) == normalizedDirectory(other.directory)
}

internal fun LagoonState.dshWorkspaceRecovery(): DshWorkspaceRecovery? = dshWorkspaceRecoveries.lastOrNull { it.matches(this) }
