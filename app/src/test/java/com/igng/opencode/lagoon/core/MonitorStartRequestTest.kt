package com.igng.opencode.lagoon.core

import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class MonitorStartRequestTest {
  @Test fun failedFirstForegroundPromotionRetriesOnlyAtTheNextOpportunity() {
    val start = MonitorStartRequest()
    assertTrue(start.request())
    assertFalse(start.request())
    start.failed()
    start.serviceRunning(false)
    repeat(3) { assertFalse(start.request()) }
    start.foregroundOpportunity()
    assertTrue(start.request())
    start.serviceRunning(true)
    assertFalse(start.request())
  }
}
