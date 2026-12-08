pluginManagement {
    val flutterSdkPath =
        run {
            val properties = java.util.Properties()
            file("local.properties").inputStream().use { properties.load(it) }
            val flutterSdkPath = properties.getProperty("flutter.sdk")
            require(flutterSdkPath != null) { "flutter.sdk not set in local.properties" }
            flutterSdkPath
        }

    includeBuild("$flutterSdkPath/packages/flutter_tools/gradle")

    repositories {
        google()
        mavenCentral()
        gradlePluginPortal()
    }
}

plugins {
    id("dev.flutter.flutter-plugin-loader") version "1.0.0"
    id("com.android.application") version "9.3.1" apply false
    id("org.jetbrains.kotlin.android") version "2.4.20" apply false
}

include(":app")

// The Insta360 Camera SDK (the Wi-Fi import from an Insta360 camera): the module :insta360sdk is part of the build
// only when the SDK folder is on this computer. The folder is outside every repository; its path is the key
// insta360.sdk.dir in local.properties (not in git) or the environment variable PF_INSTA360_SDK_DIR. It holds
// maven.properties (url, username, password of Insta360's Maven repository) and, when Insta360 gave them,
// activation.properties (appId, secretKey). A build without the folder has no SDK and no "insta360" source.
val insta360SdkDir: String? =
    run {
        val properties = java.util.Properties()
        val local = file("local.properties")
        if (local.exists()) local.inputStream().use { properties.load(it) }
        (properties.getProperty("insta360.sdk.dir") ?: System.getenv("PF_INSTA360_SDK_DIR"))
            ?.takeIf { File(it, "maven.properties").isFile }
    }
if (insta360SdkDir != null) {
    gradle.extra["insta360SdkDir"] = insta360SdkDir
    include(":insta360sdk")
}
