package org.outernet.placeframe.placeframe_mobile

import android.app.Activity
import com.google.android.play.agesignals.AgeSignalsAccessRequest
import com.google.android.play.agesignals.AgeSignalsManagerFactory
import com.google.android.play.agesignals.AgeSignalsRequest
import com.google.android.play.agesignals.model.AgeSignalsStatus
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel

/**
 * Google Play Age Signals (channel "placeframe/age", method "read"). The Terms of service allow only adults: the app
 * reports the age category to the server, which refuses uploads and localization for minors (work item #610).
 *
 * The answer is a map: "status" is "shared", "not_shared", "verification_required" or "error"; with "shared" also
 * "lower" and "upper" (the age band: default bands 0-12, 13-15, 16-17 and 18+, where 18+ has no upper bound). The app
 * keeps nothing of it but the category that it sends to the server. Google's terms allow this use only for
 * age-appropriate experiences and legal duties.
 *
 * Play shows its own sharing question to an adult that set "Ask before sharing"; a supervised child's parent decides
 * in Family Link. An app that Google Play did not install, or a phone without Play, gives "error".
 */
class AgeSignals(private val activity: Activity) {
    fun handle(call: MethodCall, result: MethodChannel.Result) {
        if (call.method != "read") {
            result.notImplemented()
            return
        }
        val manager = AgeSignalsManagerFactory.create(activity.applicationContext)
        manager.requestAgeSignalsAccess(AgeSignalsAccessRequest.builder().setActivity(activity).build())
            .addOnSuccessListener { access ->
                when (access.ageSignalsStatus()) {
                    AgeSignalsStatus.SHARED -> manager.checkAgeSignals(AgeSignalsRequest.builder().build())
                        .addOnSuccessListener { r ->
                            result.success(mapOf("status" to "shared", "lower" to r.ageLower(), "upper" to r.ageUpper()))
                        }
                        .addOnFailureListener { e -> result.success(error(e)) }
                    AgeSignalsStatus.VERIFICATION_REQUIRED -> result.success(mapOf("status" to "verification_required"))
                    else -> result.success(mapOf("status" to "not_shared"))
                }
            }
            .addOnFailureListener { e -> result.success(error(e)) }
    }

    private fun error(e: Exception): Map<String, Any?> =
        mapOf("status" to "error", "error" to (e.javaClass.simpleName + ": " + (e.message ?: "")).take(200))
}
