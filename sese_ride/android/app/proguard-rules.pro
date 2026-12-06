# ProGuard / R8 Full-Mode rules for sese_ride
#
# R8 optimizations enabled:
# - Full Mode (AGP 8+/9+ default)
# - Resource Shrinking Optimized (android.r8.optimizedResourceShrinking=true)
# - Class Repackaging (-repackageclasses '' + -allowaccessmodification)
#   paired with getDefaultProguardFile("proguard-android-optimize.txt").

-repackageclasses ''
-allowaccessmodification

# ── Android entry points & Manifest components ────────────────────────────────
-keep public class * extends android.app.Application
-keep public class * extends android.app.Activity
-keep public class * extends android.app.Service
-keep public class * extends android.content.BroadcastReceiver
-keep public class * extends android.content.ContentProvider

# ── Flutter engine & plugin wrappers ──────────────────────────────────────────
# Flutter communicates via JNI and reflection by class/method name.
-keep class io.flutter.app.** { *; }
-keep class io.flutter.plugin.** { *; }
-keep class io.flutter.util.** { *; }
-keep class io.flutter.view.** { *; }
-keep class io.flutter.embedding.** { *; }
-keep class io.flutter.plugins.** { *; }
-keep class io.flutter.** { *; }
-dontwarn io.flutter.**

# ── Firebase (Auth, Firestore, Storage, Messaging, Functions, Crashlytics, AppCheck) ──
-keep class com.google.firebase.** { *; }
-keep class com.google.android.gms.** { *; }
-keep class com.google.maps.** { *; }
-dontwarn com.google.firebase.**
-dontwarn com.google.android.gms.**
-dontwarn com.google.maps.**

-keep @androidx.annotation.Keep class * { *; }
-keepclassmembers @androidx.annotation.Keep class * { *; }
-keep @com.google.firebase.firestore.annotation.Keep class * { *; }

# ── WebRTC & JNI Zero ─────────────────────────────────────────────────────────
-keep class com.cloudwebrtc.webrtc.** { *; }
-keep class org.webrtc.** { *; }
-keep class org.jni_zero.** { *; }
-dontwarn org.jni_zero.JniZeroJni
-keep class com.github.dart_lang.jni_flutter.** { *; }

# ── WorkManager & Local Notifications ─────────────────────────────────────────
-keep class androidx.work.** { *; }
-keep class * extends androidx.work.ListenableWorker {
    public <init>(android.content.Context, androidx.work.WorkerParameters);
}
-keep class com.dexterous.flutterlocalnotifications.** { *; }
-dontwarn com.dexterous.flutterlocalnotifications.**

# ── Kotlin Coroutines ─────────────────────────────────────────────────────────
-keepnames class kotlinx.coroutines.internal.MainDispatcherFactory {}
-keepnames class kotlinx.coroutines.CoroutineExceptionHandler {}
-keepclassmembernames class kotlinx.** {
    volatile <fields>;
}

# ── Serialisation / Reflection / Gson ─────────────────────────────────────────
-keepattributes Signature
-keepattributes *Annotation*
-keepattributes SourceFile,LineNumberTable
-keep public class * extends java.lang.Exception
-keep class * extends com.google.gson.TypeAdapter
-keep class * implements com.google.gson.TypeAdapterFactory
-keep class * implements com.google.gson.JsonSerializer
-keep class * implements com.google.gson.JsonDeserializer
-keepclassmembers,allowobfuscation class * {
    @com.google.gson.annotations.SerializedName <fields>;
}
-keep,allowobfuscation,allowshrinking class com.google.gson.reflect.TypeToken
-keep,allowobfuscation,allowshrinking class * extends com.google.gson.reflect.TypeToken
-dontwarn sun.misc.**

# ── Media, Contacts, Location, Permissions & File/Image Pickers ───────────────
-keep class androidx.camera.** { *; }
-dontwarn androidx.camera.**
-keep class com.baseflow.geolocator.** { *; }
-keep class com.baseflow.permissionhandler.** { *; }
-keep class xyz.luan.audioplayers.** { *; }
-keep class com.ryanheise.** { *; }
-keep class com.llfbandit.record.** { *; }
-keep class co.quis.flutter_contacts.** { *; }
-keep class com.sesetech.sese_ride.app_launcher.** { *; }
-keep class com.shorebird.** { *; }
-dontwarn com.shorebird.**

# ── Desugar library ───────────────────────────────────────────────────────────
-keep class j$.** { *; }
-dontwarn j$.**
