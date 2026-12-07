# R8 rules for the Insta360 Camera SDK in the app's release build.
# The SDK calls its Java classes from native code and reads its parameter files by class name: keep all of it.
-keep class com.arashivision.** { *; }
-keep class insta360.** { *; }
-dontwarn com.arashivision.**
-dontwarn insta360.**
# The app makes RealInsta360Sdk by its class name (transfer/Insta360Sdk.kt, Insta360Sdks) and reads the keys by
# the method names appId and secretKey.
-keep class org.outernet.placeframe.placeframe_mobile.transfer.sdk.RealInsta360Sdk {
    public <init>(android.content.Context);
    public static java.lang.String appId();
    public static java.lang.String secretKey();
}
# ktor (the SDK's HTTP client) logs through slf4j and finds its logger binding by name; the app has none.
-dontwarn org.slf4j.impl.StaticLoggerBinder
