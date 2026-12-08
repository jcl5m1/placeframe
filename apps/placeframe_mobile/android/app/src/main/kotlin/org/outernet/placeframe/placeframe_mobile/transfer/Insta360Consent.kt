package org.outernet.placeframe.placeframe_mobile.transfer

import android.content.Context

// The user's consent to the Insta360 SDK (licence clause 16, decision L2 of work item #516, design: placeframe-insta360
// docs/insta360_app_import.md, section 2.8). The app asks one time, in a dialog before the first Wi-Fi import
// (lib/consent.dart, Insta360SdkConsent). The SDK starts only after "Agree": Insta360Source refuses to connect
// without the consent, so no path starts the SDK before it. Settings can withdraw the consent.
//
// The consent is for the phone (the SDK runs on the phone, for each account), and for one text version of the dialog:
// a new text version asks again.
object Insta360Consent {
    // Change together with Insta360SdkConsent.textVersion in lib/consent.dart.
    const val TEXT_VERSION = "2026-12-07"
    private const val PREFS = "insta360_sdk"

    private fun prefs(context: Context) = context.applicationContext.getSharedPreferences(PREFS, Context.MODE_PRIVATE)

    fun given(context: Context): Boolean = prefs(context).getString("consent", null) == TEXT_VERSION

    // [given] true: "Agree" in the dialog. False: withdrawn in Settings.
    fun set(context: Context, given: Boolean, now: Long = System.currentTimeMillis()) {
        val e = prefs(context).edit()
        if (given) e.putString("consent", TEXT_VERSION).putLong("given_ms", now) else e.remove("consent").putLong("withdrawn_ms", now)
        e.apply()
    }

    // For the channel: the state and the times (milliseconds, 0 when never).
    fun state(context: Context): Map<String, Any?> {
        val p = prefs(context)
        return mapOf(
            "given" to given(context),
            "text_version" to TEXT_VERSION,
            "given_ms" to p.getLong("given_ms", 0L),
            "withdrawn_ms" to p.getLong("withdrawn_ms", 0L),
        )
    }
}
