# ProGuard / R8 Full-Mode rules for sese_hub
#
# Strategy for high DEX Optimization / Obfuscation / Shrinking (>= 50%+):
# 1. R8 Full Mode + Resource Shrinking Optimized + Class Repackaging are enabled.
# 2. Avoid blanket package `-keep` rules for Firebase, GMS, Maps, AndroidX, and
#    `io.flutter.**` so R8 can optimize, obfuscate, shrink, and repackage
#    unused library code while relying on exact AAR consumer rules + @Keep.

-repackageclasses ''
-allowaccessmodification

# ── Android entry points & Manifest components ────────────────────────────────
-keep public class * extends android.app.Application
-keep public class * extends android.app.Activity
-keep public class * extends android.app.Service
-keep public class * extends android.content.BroadcastReceiver
-keep public class * extends android.content.ContentProvider

# ── Flutter Engine JNI callbacks & Generated Registrant ───────────────────────
-keep class io.flutter.embedding.engine.FlutterJNI { *; }
-keep class io.flutter.embedding.engine.FlutterJNI$* { *; }
-keep class io.flutter.view.FlutterCallbackInformation { *; }
-keep,allowobfuscation class * extends io.flutter.app.FlutterApplication
-dontwarn io.flutter.**

# ── Firebase & Google Play Services ───────────────────────────────────────────
-keep @androidx.annotation.Keep class * { *; }
-keepclassmembers @androidx.annotation.Keep class * { *; }
-keep @com.google.firebase.firestore.annotation.Keep class * { *; }
-dontwarn com.google.firebase.**
-dontwarn com.google.android.gms.**
-dontwarn com.google.maps.**

# ── WorkManager & Local Notifications (Gson models) ───────────────────────────
-keep,allowobfuscation class * extends androidx.work.ListenableWorker {
    public <init>(android.content.Context, androidx.work.WorkerParameters);
}
-keep,allowobfuscation class com.dexterous.flutterlocalnotifications.models.** { *; }
-dontwarn com.dexterous.flutterlocalnotifications.**

# ── Kotlin Coroutines ─────────────────────────────────────────────────────────
-keepnames class kotlinx.coroutines.internal.MainDispatcherFactory {}
-keepnames class kotlinx.coroutines.CoroutineExceptionHandler {}
-keepclassmembernames class kotlinx.** {
    volatile <fields>;
}

# ── Serialisation & Stack-trace attributes ────────────────────────────────────
-keepattributes Signature
-keepattributes *Annotation*
-keepattributes SourceFile,LineNumberTable
-keep public class * extends java.lang.Exception

# ── WebRTC (flutter_webrtc / libwebrtc JNI) ───────────────────────────────────
# Native libjingle_peerconnection_so.so looks up org.webrtc.* classes by exact
# JNI class name; -repackageclasses '' would otherwise break release VoIP calls.
-keep class org.webrtc.** { *; }
-keep class com.cloudwebrtc.webrtc.** { *; }
-dontwarn org.webrtc.**

# ── Third-party plugin suppressions ───────────────────────────────────────────
-dontwarn androidx.camera.**
-dontwarn org.jni_zero.JniZeroJni
-dontwarn com.shorebird.**
-dontwarn j$.**
