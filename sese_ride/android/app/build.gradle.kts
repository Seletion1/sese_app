import java.util.Properties

plugins {
    id("com.android.application")
    id("org.jetbrains.kotlin.android")
    // START: FlutterFire Configuration
    id("com.google.gms.google-services")
    // END: FlutterFire Configuration
    // The Flutter Gradle Plugin must be applied after the Android and Kotlin Gradle plugins.
    id("dev.flutter.flutter-gradle-plugin")
}

// ── Google Maps SDK key injection ─────────────────────────────────────────────
// The Maps SDK key for the ANDROID CLIENT (tile rendering) is read from
// local.properties (git-ignored) and injected into AndroidManifest.xml via
// manifestPlaceholders. The key must be restricted in Cloud Console to:
//   • Application: com.sesetech.sese_ride
//   • APIs: Maps SDK for Android only
//   • SHA-1 fingerprint: add BOTH debug (.android/debug.keystore) and release
//
// Add this line to local.properties (never commit it):
//   GOOGLE_MAPS_SDK_KEY=AIza<your-rotated-app-restricted-key>
//
// This key is DIFFERENT from GOOGLE_MAPS_API_KEY in functions/.env (the
// server-side web-services key used by the Cloud Function proxy). Do not
// confuse them: one is app-restricted SDK-render only; the other is
// API-scope restricted (Places, Directions, Geocoding) server-only.
val localProps = Properties().also { props ->
    val localPropertiesFile = rootProject.file("local.properties")
    if (localPropertiesFile.exists()) {
        localPropertiesFile.inputStream().use { props.load(it) }
    }
}
val googleMapsSdkKey: String = localProps.getProperty("GOOGLE_MAPS_SDK_KEY")?.takeIf { it.isNotBlank() }
    ?: System.getenv("GOOGLE_MAPS_SDK_KEY")?.takeIf { it.isNotBlank() }
    ?: ""
if (googleMapsSdkKey.isEmpty()) {
    logger.warn("⚠️  GOOGLE_MAPS_SDK_KEY is missing from local.properties and environment. Add GOOGLE_MAPS_SDK_KEY=AIza<your-key> to android/local.properties or export GOOGLE_MAPS_SDK_KEY for native map rendering.")
}

android {
    namespace = "com.sesetech.sese_ride"
    compileSdk = flutter.compileSdkVersion
    ndkVersion = flutter.ndkVersion

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
        isCoreLibraryDesugaringEnabled = true
    }

    defaultConfig {
        // TODO: Specify your own unique Application ID (https://developer.android.com/studio/build/application-id.html).
        applicationId = "com.sesetech.sese_ride"
        // You can update the following values to match your application needs.
        // For more information, see: https://flutter.dev/to/review-gradle-config.
        minSdk = flutter.minSdkVersion
        targetSdk = flutter.targetSdkVersion

        ndk {
            abiFilters.addAll(listOf("armeabi-v7a", "arm64-v8a", "x86_64"))
        }
        // Uses the version code from pubspec.yaml. When using split APKs, 1000 * ABI_VERSION
        // is added automatically by Flutter. (https://developer.android.com/studio/build/configure-apk-splits#configure-APK-versions)
        // You can force using the value of versionCode by specifying the `-P force-version-code-ignoring-abi=true`
        // flag during build.
        versionCode = flutter.versionCode
        versionName = flutter.versionName
        // Injects the Maps SDK key into AndroidManifest.xml at build time.
        // The key is read from local.properties — never committed to source.
        manifestPlaceholders["GOOGLE_MAPS_SDK_KEY"] = googleMapsSdkKey
    }

    signingConfigs {
        create("release") {
            val keyPropertiesFile = rootProject.file("key.properties")
            val releaseProps = Properties()
            if (keyPropertiesFile.exists()) {
                keyPropertiesFile.inputStream().use { releaseProps.load(it) }
            }
            val storeFilePath = releaseProps.getProperty("storeFile")
                ?: localProps.getProperty("RELEASE_STORE_FILE")
                ?: System.getenv("RELEASE_STORE_FILE")
            val storePass = releaseProps.getProperty("storePassword")
                ?: localProps.getProperty("RELEASE_STORE_PASSWORD")
                ?: System.getenv("RELEASE_STORE_PASSWORD")
            val aliasName = releaseProps.getProperty("keyAlias")
                ?: localProps.getProperty("RELEASE_KEY_ALIAS")
                ?: System.getenv("RELEASE_KEY_ALIAS")
            val keyPass = releaseProps.getProperty("keyPassword")
                ?: localProps.getProperty("RELEASE_KEY_PASSWORD")
                ?: System.getenv("RELEASE_KEY_PASSWORD")

            if (!storeFilePath.isNullOrBlank() && !storePass.isNullOrBlank() &&
                !aliasName.isNullOrBlank() && !keyPass.isNullOrBlank()) {
                storeFile = file(storeFilePath)
                storePassword = storePass
                keyAlias = aliasName
                keyPassword = keyPass
            } else {
                val isReleaseRequested = gradle.startParameter.taskNames.any {
                    it.contains("release", ignoreCase = true) || it.contains("bundle", ignoreCase = true)
                }
                if (isReleaseRequested) {
                    throw GradleException(
                        "MISSING RELEASE SIGNING CONFIGURATION:\n" +
                        "Release build requested for sese_ride, but release signing properties (key.properties) were not found.\n" +
                        "Provide a valid key.properties file in android/ or configure local.properties / environment variables:\n" +
                        "  - storeFile (or RELEASE_STORE_FILE)\n" +
                        "  - storePassword (or RELEASE_STORE_PASSWORD)\n" +
                        "  - keyAlias (or RELEASE_KEY_ALIAS)\n" +
                        "  - keyPassword (or RELEASE_KEY_PASSWORD)\n" +
                        "Production release builds must never fall back to debug signing keys."
                    )
                } else {
                    val debugConfig = signingConfigs.getByName("debug")
                    storeFile = debugConfig.storeFile
                    storePassword = debugConfig.storePassword
                    keyAlias = debugConfig.keyAlias
                    keyPassword = debugConfig.keyPassword
                }
            }
        }
    }

    buildTypes {
        release {
            // Uses production key configuration when provided in key.properties/local.properties,
            // or falls back to debug signing for local debug/release tests.
            signingConfig = signingConfigs.getByName("release")

            // R8 full-mode code shrinking + resource shrinking.
            // Reduces APK by ~30-40% by removing unused classes, methods, and
            // resources. proguard-rules.pro keeps Flutter engine + Firebase
            // reflection intact. Must be paired with flutter build appbundle
            // (not flutter build apk) for Play distribution.
            isMinifyEnabled = true
            isShrinkResources = true
            proguardFiles(
                getDefaultProguardFile("proguard-android-optimize.txt"),
                "proguard-rules.pro"
            )
        }
        debug {
            // Keep debug fast: no shrinking, no obfuscation.
            isMinifyEnabled = false
            isShrinkResources = false
        }
    }

    // Disabled ABI splits to ensure the Android App Bundle (.aab) packages
    // all native architectures (armeabi-v7a, arm64-v8a, x86_64) into the base module.
    // Google Play handles dynamic per-device delivery automatically in the cloud.
    splits {
        abi {
            isEnable = false
        }
    }

    // package:jni (via geolocator_android) loads libdartjni.so with dlopen()
    // by bare soname, which requires the .so to be extracted from the APK.
    // AGP 8+ disables extraction by default, causing
    // "Failed to load dynamic library ... libdartjni.so" at runtime.
    packaging {
        jniLibs {
            useLegacyPackaging = true
        }
    }
}

dependencies {
    // Maps render 100% with OpenStreetMap raster tiles (flutter_map) — no
    // play-services-maps dependency needed.
    coreLibraryDesugaring("com.android.tools:desugar_jdk_libs:2.1.4")
    implementation(platform("com.google.firebase:firebase-bom:33.7.0"))
    implementation("com.google.firebase:firebase-messaging")
}

kotlin {
    compilerOptions {
        jvmTarget = org.jetbrains.kotlin.gradle.dsl.JvmTarget.JVM_17
    }
}

flutter {
    source = "../.."
}

// ── Automatic version bump after every successful local release build ─────────
// Keeps pubspec.yaml automatically ready for the next Play Store / App Store
// release (e.g. 1.0.38+39 -> 1.0.39+40). Skipped in CI or when
// `-PskipVersionBump=true` is passed.
val bumpPubspecVersionAfterRelease by tasks.registering {
    group = "versioning"
    description = "Auto-increments pubspec.yaml patch and build number after a successful release build."
    onlyIf {
        System.getenv("CI") != "true" &&
            !project.hasProperty("skipVersionBump") &&
            gradle.taskGraph.allTasks.none { it.state.failure != null }
    }
    doLast {
        val pubspecFile = rootProject.file("../pubspec.yaml")
        if (!pubspecFile.exists()) return@doLast
        val content = pubspecFile.readText()
        val regex = Regex("""(?m)^version:\s*(\d+)\.(\d+)\.(\d+)\+(\d+)\s*$""")
        val match = regex.find(content) ?: return@doLast
        val major = match.groupValues[1].toInt()
        val minor = match.groupValues[2].toInt()
        val patch = match.groupValues[3].toInt()
        val build = match.groupValues[4].toInt()
        val current = "$major.$minor.$patch+$build"
        val next = "$major.$minor.${patch + 1}+${build + 1}"
        pubspecFile.writeText(content.replaceFirst(match.value, "version: $next"))
        logger.lifecycle("🔼 [sese_ride] Auto-bumped pubspec.yaml for next release: $current -> $next")
    }
}

tasks.configureEach {
    if (name == "bundleRelease" || name == "assembleRelease") {
        finalizedBy(bumpPubspecVersionAfterRelease)
    }
}
