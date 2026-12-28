package com.yunxian.client

import org.junit.Assert.assertEquals
import org.junit.Test

class NotificationAccessTest {
    @Test fun permissionBeforeAppAndChannel() {
        assertEquals(NotificationAccess.PERMISSION, NotificationAccess.resolve(false, false, false))
        assertEquals(NotificationAccess.PERMISSION, NotificationAccess.resolve(false, true, true))
    }

    @Test fun appBlockTakesPriorityOverIndividualChannel() {
        assertEquals(NotificationAccess.APP, NotificationAccess.resolve(true, false, false))
        assertEquals(NotificationAccess.APP, NotificationAccess.resolve(true, false, true))
    }

    @Test fun disabledVpnChannelIsNotReportedEnabled() {
        assertEquals(NotificationAccess.CHANNEL, NotificationAccess.resolve(true, true, false))
        assertEquals(NotificationAccess.ENABLED, NotificationAccess.resolve(true, true, true))
    }
}
