import java.io.File
import java.util.Properties

// ── Pre-build monotonic version auto-bumper for release builds ──────────────
// Runs BEFORE AGP compiles AndroidManifest.xml so every release `.aab` / `.apk`
// ALWAYS contains a strictly incremented versionCode matching pubspec.yaml,
// never reusing an already-built versionCode even after git resets/merges.
// Skipped when CI=true or `-PskipVersionBump=true` is passed.

val isReleaseBuild = gradle.startParameter.taskNames.any { name ->
    name.endsWith("bundleRelease", ignoreCase = true) ||
        name.endsWith("assembleRelease", ignoreCase = true)
}

val skipBump = System.getenv("CI") == "true" || project.hasProperty("skipVersionBump")

val pubspecFile = rootProject.file("../pubspec.yaml")
val localPropsFile = rootProject.file("local.properties")

if (isReleaseBuild && !skipBump && pubspecFile.exists()) {
    val content = pubspecFile.readText()
    val versionRegex = Regex("""(?m)^version:\s*(\d+)\.(\d+)\.(\d+)\+(\d+)[ \t]*$""")
    val match = versionRegex.find(content)
    if (match != null) {
        val major = match.groupValues[1].toInt()
        val minor = match.groupValues[2].toInt()
        val patch = match.groupValues[3].toInt()
        val pubspecBuild = match.groupValues[4].toInt()

        val localProps = Properties()
        if (localPropsFile.exists()) {
            localPropsFile.inputStream().use { localProps.load(it) }
        }
        val localFlutterBuild =
            localProps.getProperty("flutter.versionCode")?.trim()?.toIntOrNull() ?: 0

        val appKey = rootProject.projectDir.parentFile.name
        val floorDir = File(System.getProperty("user.home"), ".config/sese")
        if (!floorDir.exists()) floorDir.mkdirs()
        val floorFile = File(floorDir, "version_floors.properties")
        val floorProps = Properties()
        if (floorFile.exists()) {
            floorFile.inputStream().use { floorProps.load(it) }
        }
        val floorBuild = floorProps.getProperty(appKey)?.trim()?.toIntOrNull() ?: 0

        val highWater = maxOf(pubspecBuild, floorBuild)
        val nextBuild =
            if (localFlutterBuild > highWater) localFlutterBuild else highWater + 1
        val buildDelta = (nextBuild - pubspecBuild).coerceAtLeast(1)
        val nextPatch = patch + buildDelta
        val nextVersionName = "$major.$minor.$nextPatch"
        val nextVersionLine = "version: $nextVersionName+$nextBuild"

        // 1. Update pubspec.yaml BEFORE building so repo stays aligned with the artifact.
        pubspecFile.writeText(content.replaceFirst(match.value, nextVersionLine))

        // 2. Update local.properties so Flutter Gradle tooling sees the bumped version too.
        if (localPropsFile.exists()) {
            val rawLocal = localPropsFile.readText()
            var updatedLocal = rawLocal.replace(
                Regex("""(?m)^flutter\.versionCode=.*$"""),
                "flutter.versionCode=$nextBuild"
            )
            updatedLocal = updatedLocal.replace(
                Regex("""(?m)^flutter\.versionName=.*$"""),
                "flutter.versionName=$nextVersionName"
            )
            localPropsFile.writeText(updatedLocal)
        }

        // 3. Persist high-water mark outside git so branch switches/resets never regress.
        floorProps.setProperty(appKey, nextBuild.toString())
        floorProps.setProperty("$appKey.name", nextVersionName)
        floorFile.outputStream().use {
            floorProps.store(it, "Persistent monotonic Play Store versionCode floor per app")
        }

        // 4. Expose directly to android.defaultConfig before manifest generation.
        project.extensions.extraProperties.set("seseVersionCode", nextBuild)
        project.extensions.extraProperties.set("seseVersionName", nextVersionName)

        logger.lifecycle(
            "🔼 [$appKey] Pre-build version bump: $major.$minor.$patch+$pubspecBuild -> $nextVersionName+$nextBuild (building with versionCode=$nextBuild)"
        )
    }
}
