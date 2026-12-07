package org.outernet.placeframe.placeframe_mobile

import android.app.Activity
import android.content.ActivityNotFoundException
import android.content.Intent
import android.net.Uri
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel

// Opens the Terms of Service and the Privacy Policy in the phone's browser (lib/consent.dart, openLink). Only https
// addresses. The answer is false when no app can open the address.
object Links {
    fun register(activity: Activity, messenger: BinaryMessenger) {
        MethodChannel(messenger, "placeframe/links").setMethodCallHandler { call, result ->
            val url = call.argument<String>("url") ?: ""
            if (call.method != "open" || !url.startsWith("https://")) {
                result.success(false)
                return@setMethodCallHandler
            }
            try {
                activity.startActivity(Intent(Intent.ACTION_VIEW, Uri.parse(url)))
                result.success(true)
            } catch (e: ActivityNotFoundException) {
                result.success(false)
            }
        }
    }
}
