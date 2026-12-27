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

if (isReleaseBuild && !skipBump) {
    if (!pubspecFile.exists()) {
        throw GradleException("pubspec.yaml not found at: ${pubspecFile.absolutePath}")
    }
    val content = pubspecFile.readText()
    val versionRegex = Regex("""(?m)^([ \t]*version:[ \t]*)(['"]?)(\d+)\.(\d+)\.(\d+)\+(\d+)\2([ \t]*(?:#[^\r\n]*)?)(\r?)$""")
    val match = versionRegex.find(content)
        ?: throw GradleException(
            "Could not find valid 'version: X.Y.Z+BUILD' line in ${pubspecFile.absolutePath}"
        )

    val prefix = match.groupValues[1]
    val quote = match.groupValues[2]
    val major = match.groupValues[3].toInt()
    val minor = match.groupValues[4].toInt()
    val patch = match.groupValues[5].toInt()
    val pubspecBuild = match.groupValues[6].toInt()
    val suffix = match.groupValues[7]
    val cr = match.groupValues[8]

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
    val bumpPart = if (project.hasProperty("bumpPart")) project.property("bumpPart").toString().lowercase() else "patch"
    val nextVersionName = when (bumpPart) {
        "major" -> "${major + 1}.0.0"
        "minor" -> "$major.${minor + 1}.0"
        "build", "build-only" -> "$major.$minor.$patch"
        else -> "$major.$minor.${patch + buildDelta}"
    }
    val nextVersionLine = "$prefix$quote$nextVersionName+$nextBuild$quote$suffix$cr"

    // 1. Update pubspec.yaml BEFORE building so repo stays aligned with the artifact.
    val updatedPubspec = content.substring(0, match.range.first) +
        nextVersionLine +
        content.substring(match.range.last + 1)
    pubspecFile.writeText(updatedPubspec)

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
        "Bumped $appKey: $major.$minor.$patch+$pubspecBuild -> $nextVersionName+$nextBuild"
    )
}
