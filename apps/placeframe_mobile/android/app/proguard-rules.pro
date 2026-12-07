# R8 rules for the release build. The Flutter Gradle plugin adds this file to the release build type
# (minify and resource shrink are on in release; debug builds do not use R8).
#
# Why this file is necessary: Android Gradle plugin 9 runs R8 in strict full mode. A rule "-keep class X" with no
# members keeps the class but NOT its constructor without parameters. Older libraries have rules that were written
# for the old behaviour. Their classes are made by name (reflection), so the fault shows only when the app runs.
# Each rule below names the constructor or the members that the library gets by reflection.
# The test tool/sim_test (scenario release_smoke) starts the release APK: run it before each install.

# Room 2.6.1 (comes with WorkManager 2.10.0). Its rule is "-keep class * extends androidx.room.RoomDatabase".
# Room makes "<database>_Impl" by name with the constructor without parameters (WorkDatabase_Impl).
-keep class * extends androidx.room.RoomDatabase { void <init>(); }

# androidx.startup makes each Initializer from the manifest by name (WorkManagerInitializer and others).
-keep class * implements androidx.startup.Initializer { void <init>(); }

# WorkManager makes workers and input mergers by the class name that is stored in its database.
# The name must not change between two versions of the app.
-keep class * extends androidx.work.ListenableWorker {
    public <init>(android.content.Context, androidx.work.WorkerParameters);
}
-keep class * extends androidx.work.InputMerger { void <init>(); }

# The app's parts that Android makes by name from the manifest or from a stored job (the upload job is persisted
# with its class name, and a renamed class stops the job after an app update).
-keep class org.outernet.placeframe.placeframe_mobile.** extends android.app.Service { void <init>(); }
-keep class org.outernet.placeframe.placeframe_mobile.** extends android.content.BroadcastReceiver { void <init>(); }
-keep class org.outernet.placeframe.placeframe_mobile.** extends android.content.ContentProvider { void <init>(); }
-keep class org.outernet.placeframe.placeframe_mobile.** extends android.app.Activity { void <init>(); }

# Flutter makes the plugin list by name (GeneratedPluginRegistrant.registerWith).
-keep class io.flutter.plugins.GeneratedPluginRegistrant { *; }

# LiteRT-LM (the on-device voice model, llm/LocalLlm.kt): the native library calls back into these classes by name
# (JNI), and it reads the tool and message classes with Gson. The library has no R8 rules of its own.
-keep class com.google.ai.edge.litertlm.** { *; }
-keep class com.google.ai.edge.litert.** { *; }
-dontwarn com.google.ai.edge.litertlm.**
