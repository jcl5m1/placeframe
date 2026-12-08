// True when the Insta360 SDK folder is on this computer (settings.gradle.kts): the build then has the module
// :insta360sdk and the source folder src/insta360/kotlin (RealInsta360Sdk).
val withInsta360 = rootProject.findProject(":insta360sdk") != null

plugins {
    id("com.android.application")
    // The Flutter Gradle Plugin must be applied after the Android and Kotlin Gradle plugins.
    id("dev.flutter.flutter-gradle-plugin")
}

android {
    namespace = "org.outernet.placeframe.placeframe_mobile"
    compileSdk = 37 // permission_handler_android requires compiling against API 37+
    ndkVersion = flutter.ndkVersion

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    defaultConfig {
        // TODO: Specify your own unique Application ID (https://developer.android.com/studio/build/application-id.html).
        applicationId = "org.outernet.placeframe.placeframe_mobile"
        // You can update the following values to match your application needs.
        // For more information, see: https://flutter.dev/to/review-gradle-config.
        // ARCore needs API 24; the Insta360 SDK needs API 28.
        minSdk = maxOf(if (withInsta360) 28 else 24, flutter.minSdkVersion)
        targetSdk = flutter.targetSdkVersion
        // Uses the version code from pubspec.yaml. When using split APKs, 1000 * ABI_VERSION
        // is added automatically by Flutter. (https://developer.android.com/studio/build/configure-apk-splits#configure-APK-versions)
        // You can force using the value of versionCode by specifying the `-P force-version-code-ignoring-abi=true`
        // flag during build.
        versionCode = flutter.versionCode
        versionName = flutter.versionName
        // Google/Apple sign-in through Keycloak (flutter_appauth) returns to org.outernet.placeframe:/oauth2redirect.
        manifestPlaceholders += mapOf("appAuthRedirectScheme" to "org.outernet.placeframe")
    }

    if (withInsta360) {
        sourceSets.getByName("main").java.srcDir("src/insta360/kotlin")
        // The SDK and ARCore can both bring the C++ runtime library.
        packaging.jniLibs.pickFirsts += "**/libc++_shared.so"
    }

    testOptions {
        unitTests.isIncludeAndroidResources = true
    }

    buildTypes {
        release {
            // TODO: Add your own signing config for the release build.
            // Signing with the debug keys for now, so `flutter run --release` works.
            signingConfig = signingConfigs.getByName("debug")
        }
    }
}

// The release smoke test (tool/sim_test, test release_smoke) talks plain HTTP to its test server on the host
// (http://10.0.2.2:8170). A release build made with -Ppf_sim_cleartext=true
// (flutter build apk --android-project-arg=pf_sim_cleartext=true) uses the debug manifest overlay, which allows plain
// HTTP. All other release builds keep Android's default (HTTPS only). The R8 input is the same in the two builds.
if (project.findProperty("pf_sim_cleartext") == "true") {
    android.sourceSets.getByName("release").manifest.srcFile("src/debug/AndroidManifest.xml")
}

kotlin {
    compilerOptions {
        jvmTarget = org.jetbrains.kotlin.gradle.dsl.JvmTarget.JVM_17
    }
}

flutter {
    source = "../.."
}

dependencies {
    implementation("com.google.ar:core:1.57.0")
    // The recording upload queue (kotlin/.../transfer): HTTP client, encrypted token storage, the job state poll.
    implementation("com.squareup.okhttp3:okhttp:4.12.0")
    implementation("androidx.security:security-crypto:1.1.0")
    implementation("androidx.work:work-runtime:2.10.0")
    // Google Play Age Signals (AgeSignals.kt): the age category for the adults-only rule (#610).
    implementation("com.google.android.play:age-signals:0.0.6")
    // The on-device language model of voice understanding (llm/LocalLlm.kt): LiteRT-LM, about 20 MB of arm64 libraries.
    implementation("com.google.ai.edge.litertlm:litertlm-android:0.20.1")
    if (withInsta360) implementation(project(":insta360sdk"))
    testImplementation("junit:junit:4.13.2")
    testImplementation("com.squareup.okhttp3:mockwebserver:4.12.0")
    testImplementation("org.robolectric:robolectric:4.14.1")
    testImplementation("androidx.test:core:1.6.1")
}
