import java.util.Properties

plugins {
    id("com.android.application")
    // START: FlutterFire Configuration
    id("com.google.gms.google-services")
    // END: FlutterFire Configuration
    // The Flutter Gradle Plugin must be applied after the Android and Kotlin Gradle plugins.
    id("dev.flutter.flutter-gradle-plugin")
}

val localProps = Properties().also { props ->
    val localPropertiesFile = rootProject.file("local.properties")
    if (localPropertiesFile.exists()) {
        localPropertiesFile.inputStream().use { props.load(it) }
    }
}
val rideLocalProps = Properties().also { props ->
    val rideLocalPropertiesFile = rootProject.file("../../sese_ride/android/local.properties")
    if (rideLocalPropertiesFile.exists()) {
        rideLocalPropertiesFile.inputStream().use { props.load(it) }
    }
}
val googleMapsSdkKey: String = localProps.getProperty("GOOGLE_MAPS_SDK_KEY")?.takeIf { it.isNotBlank() }
    ?: rideLocalProps.getProperty("GOOGLE_MAPS_SDK_KEY")?.takeIf { it.isNotBlank() }
    ?: System.getenv("GOOGLE_MAPS_SDK_KEY")?.takeIf { it.isNotBlank() }
    ?: ""

apply(from = rootProject.file("../../scripts/release_versioning.gradle.kts"))
val seseVersionCodeProp: Int? =
    if (extra.has("seseVersionCode")) extra["seseVersionCode"] as? Int else null
val seseVersionNameProp: String? =
    if (extra.has("seseVersionName")) extra["seseVersionName"] as? String else null

android {
    namespace = "com.sesetech.sese_hub"
    compileSdk = flutter.compileSdkVersion
    ndkVersion = flutter.ndkVersion

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
        isCoreLibraryDesugaringEnabled = true
    }

    defaultConfig {
        applicationId = "com.sesetech.sese_hub"
        minSdk = flutter.minSdkVersion
        targetSdk = flutter.targetSdkVersion
        versionCode = seseVersionCodeProp ?: flutter.versionCode
        versionName = seseVersionNameProp ?: flutter.versionName
        manifestPlaceholders["GOOGLE_MAPS_SDK_KEY"] = googleMapsSdkKey

        ndk {
            abiFilters.addAll(listOf("armeabi-v7a", "arm64-v8a", "x86_64"))
        }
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
                        "Release build requested for sese_hub, but release signing properties (key.properties) were not found.\n" +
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
            signingConfig = signingConfigs.getByName("release")

            // R8 full-mode code shrinking + resource shrinking.
            isMinifyEnabled = true
            isShrinkResources = true
            proguardFiles(
                getDefaultProguardFile("proguard-android-optimize.txt"),
                "proguard-rules.pro"
            )
        }
        debug {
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

    // Keep native .so libraries uncompressed and 16 KB page-aligned inside APKs
    // so Google Play Console "Memory page size: Supports 16 KB" stays green and
    // Android API 23+ loads shared libraries directly without extraction.
    packaging {
        jniLibs {
            useLegacyPackaging = false
        }
    }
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
    coreLibraryDesugaring("com.android.tools:desugar_jdk_libs:2.1.4")
}
