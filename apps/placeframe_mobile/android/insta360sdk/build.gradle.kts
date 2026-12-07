// Licence: the Insta360 Camera SDK is proprietary software of Arashi Vision Inc. (Insta360) under the "End User
// License Agreement for Insta360 SDK". It is not part of this repository, and the Apache-2.0 licence of this
// repository does not cover it. Do not copy SDK files, SDK documents or demo code into this repository.
// The Insta360 Camera SDK as one Gradle module: the SDK dependency from Insta360's Maven repository, the
// activation keys as BuildConfig fields, the R8 rules and the manifest entries of the Wi-Fi import. The module has
// no SDK files and no keys in git: settings.gradle.kts includes it only when the SDK folder is on this computer.
// The app's code that calls the SDK is in app/src/insta360/kotlin.
import java.util.Properties

plugins {
    id("com.android.library")
}

val sdkDir = File(gradle.extra["insta360SdkDir"] as String)
val activation =
    Properties().apply {
        val f = File(sdkDir, "activation.properties")
        if (f.isFile) f.inputStream().use { load(it) }
    }

fun quoted(s: String?) = "\"" + (s ?: "").replace("\\", "\\\\").replace("\"", "\\\"") + "\""

android {
    namespace = "org.outernet.placeframe.insta360sdk"
    compileSdk = 37

    defaultConfig {
        minSdk = 28
        consumerProguardFiles("consumer-rules.pro")
        // Empty when Insta360 gave no keys: the app then does not activate cameras (a camera that the Insta360
        // app activated needs no activation).
        buildConfigField("String", "INSTA360_APP_ID", quoted(activation.getProperty("appId")))
        buildConfigField("String", "INSTA360_SECRET_KEY", quoted(activation.getProperty("secretKey")))
    }

    buildFeatures {
        buildConfig = true
    }

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }
}

dependencies {
    // V2.3.2 or later: it has the 16 KB page size support that Android 15 phones (Pixel 10a) need.
    api("com.arashivision.sdk:sdk-camera:2.3.2")
}
