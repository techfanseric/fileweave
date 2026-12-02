package me.zhanghai.android.files.bridge

/** Monotonic clock only: wall-clock/time-zone changes must not extend a session. */
internal class ConnectionIdlePolicy {
    var active = false
        private set
    var connected = false
        private set
    private var idleSince = 0L

    fun resume(now: Long) { active = true; idleSince = now }
    fun stop() { active = false; connected = false }
    fun connectionChanged(value: Boolean, now: Long) {
        if (connected && !value) idleSince = now
        connected = value
    }
    fun remaining(now: Long, timeout: Long?, lastActivity: Long = 0): Long? {
        if (!active || connected || timeout == null) return null
        return (timeout - (now - maxOf(idleSince, lastActivity))).coerceAtLeast(0)
    }
    companion object {
        const val PREFERENCE = "background_connection_idle_minutes"
        val choices = setOf(30L, 60L, 120L, 240L, 480L, 1440L, 0L)
        fun timeout(value: String?): Long? {
            val minutes = value?.toLongOrNull()?.takeIf { it in choices } ?: 30L
            return if (minutes == 0L) null else minutes * 60_000L
        }
    }
}
