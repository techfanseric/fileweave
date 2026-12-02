package me.zhanghai.android.files.bridge

import org.junit.Assert.*
import org.junit.Test

class ConnectionIdlePolicyTest {
    private val halfHour = 30 * 60_000L
    @Test fun foregroundStartsDefaultThirtyMinuteWindow() {
        val policy = ConnectionIdlePolicy()
        assertNull(policy.remaining(0, halfHour))
        policy.resume(100)
        assertEquals(1L, policy.remaining(100 + halfHour - 1, halfHour))
        assertEquals(0L, policy.remaining(100 + halfHour, halfHour))
    }
    @Test fun connectedSessionNeverExpiresAndDisconnectStartsFreshWindow() {
        val policy = ConnectionIdlePolicy()
        policy.resume(0)
        policy.connectionChanged(true, 100)
        assertNull(policy.remaining(100 * halfHour, halfHour))
        policy.connectionChanged(false, 100 * halfHour)
        assertEquals(halfHour, policy.remaining(100 * halfHour, halfHour))
        // Repeated failed retries do not keep resetting the deadline.
        policy.connectionChanged(false, 101 * halfHour)
        assertEquals(0L, policy.remaining(101 * halfHour, halfHour))
    }
    @Test fun stopStaysStoppedUntilForegroundResume() {
        val policy = ConnectionIdlePolicy()
        policy.resume(0)
        policy.stop()
        assertFalse(policy.active)
        assertNull(policy.remaining(halfHour, halfHour))
        policy.resume(halfHour)
        assertEquals(halfHour, policy.remaining(halfHour, halfHour))
    }
    @Test fun returningToForegroundRenewsDisconnectedGracePeriod() {
        val policy = ConnectionIdlePolicy()
        policy.resume(0)
        policy.resume(halfHour - 1)
        assertEquals(halfHour, policy.remaining(halfHour - 1, halfHour))
    }
    @Test fun timeoutChangesUseExistingIdleTime() {
        val policy = ConnectionIdlePolicy()
        policy.resume(0)
        assertEquals(halfHour, policy.remaining(halfHour, halfHour * 2))
        assertEquals(0L, policy.remaining(halfHour, halfHour))
        assertNull(policy.remaining(halfHour, null))
    }
    @Test fun validGuestTrafficExtendsIdleWindow() {
        val policy = ConnectionIdlePolicy()
        policy.resume(0)
        assertEquals(halfHour - 1, policy.remaining(halfHour, halfHour, halfHour - 1))
        assertEquals(0L, policy.remaining(2 * halfHour, halfHour, halfHour - 1))
    }
    @Test fun settingsSupportAllRequestedIntervalsAndSafeDefault() {
        for (minutes in listOf(30L, 60L, 120L, 240L, 480L, 1440L)) {
            assertEquals(minutes * 60_000, ConnectionIdlePolicy.timeout(minutes.toString()))
        }
        assertNull(ConnectionIdlePolicy.timeout("0"))
        for (value in listOf(null, "", "-1", "never", "1", "9999999999999999999")) {
            assertEquals(halfHour, ConnectionIdlePolicy.timeout(value))
        }
    }
}
