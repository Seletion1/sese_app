# ProGuard / R8 Full-Mode rules for sese_ride
#
# Strategy for high DEX Optimization / Obfuscation / Shrinking (>= 50%+):
# 1. R8 Full Mode + Resource Shrinking Optimized + Class Repackaging are enabled.
# 2. Never blanket-keep entire SDK packages (`com.google.firebase.**`,
#    `com.google.android.gms.**`, `com.google.maps.**`, `io.flutter.**`,
#    `androidx.work.**`, `j$.**`): every Firebase, Play Services, Maps, CameraX,
#    WorkManager, Gson, Coroutines, WebRTC, and FlutterPlugin AAR already ships
#    targeted `@Keep` / R8 Full-Mode consumer rules inside its library archive.
# 3. Explicitly keep only JNI callbacks, Android Manifest components, and the
#    few reflection-loaded entry points not already covered by AAR consumer rules.

-repackageclasses ''
-allowaccessmodification

# ── Android entry points & Manifest components ────────────────────────────────
-keep public class * extends android.app.Application
-keep public class * extends android.app.Activity
-keep public class * extends android.app.Service
-keep public class * extends android.content.BroadcastReceiver
-keep public class * extends android.content.ContentProvider

# ── Flutter Engine JNI callbacks & Generated Registrant ───────────────────────
# `flutter_proguard_rules.pro` already keeps all `FlutterPlugin` implementations
# with `allowshrinking,allowobfuscation`. Keep only native-to-Java JNI targets
# on FlutterJNI/FlutterCallbackInformation rather than locking all of io.flutter.
-keep class io.flutter.embedding.engine.FlutterJNI { *; }
-keep class io.flutter.embedding.engine.FlutterJNI$* { *; }
-keep class io.flutter.view.FlutterCallbackInformation { *; }
-keep,allowobfuscation class * extends io.flutter.app.FlutterApplication
-dontwarn io.flutter.**

# ── Firebase & Google Play Services / Maps ────────────────────────────────────
# Consumer rules inside Firebase/GMS/Maps AARs handle @Keep, ComponentRegistrar,
# DynamiteApi, SafeParcelable, and Parcelable CREATOR automatically.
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

# ── Third-party & Local Flutter Plugins ───────────────────────────────────────
-keep,allowobfuscation class com.sesetech.sese_ride.app_launcher.** { *; }
-dontwarn androidx.camera.**
-dontwarn org.jni_zero.JniZeroJni
-dontwarn com.shorebird.**
-dontwarn j$.**
