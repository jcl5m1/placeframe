package org.outernet.placeframe.placeframe_mobile.transfer

import android.content.Context
import androidx.test.core.app.ApplicationProvider
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class OldSettingsTest {
    private val prefs = ApplicationProvider.getApplicationContext<Context>().getSharedPreferences("pf_transfer", Context.MODE_PRIVATE)

    @Test
    fun `a stored allow_metered=true from an older build is deleted, and mobile data stays refused`() {
        prefs.edit().putBoolean(OLD_ALLOW_METERED, true).putString("mapper_url", "https://m").commit()
        assertTrue(dropOldSettings(prefs)) // the job is scheduled again with the Wi-Fi rule
        assertFalse(prefs.contains(OLD_ALLOW_METERED))
        assertTrue(prefs.contains("mapper_url"))
        assertFalse(dropOldSettings(prefs)) // one time only
        assertFalse(NetworkRule.allows(NetworkHas(internet = true, validated = true, unmetered = false)))
    }

    @Test
    fun `a stored allow_metered=false is deleted with no new schedule`() {
        prefs.edit().putBoolean(OLD_ALLOW_METERED, false).commit()
        assertFalse(dropOldSettings(prefs))
        assertFalse(prefs.contains(OLD_ALLOW_METERED))
        assertFalse(dropOldSettings(prefs))
    }
}
