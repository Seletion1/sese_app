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
        versionCode = flutter.versionCode
        versionName = flutter.versionName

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

// ── Automatic version bump after every successful local release build ─────────
// Keeps pubspec.yaml automatically ready for the next Play Store / App Store
// release (e.g. 1.0.28+29 -> 1.0.29+30). Skipped in CI or when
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
        logger.lifecycle("🔼 [sese_hub] Auto-bumped pubspec.yaml for next release: $current -> $next")
    }
}

tasks.configureEach {
    if (name == "bundleRelease" || name == "assembleRelease") {
        finalizedBy(bumpPubspecVersionAfterRelease)
    }
}
