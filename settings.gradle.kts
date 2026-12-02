pluginManagement {
    repositories {
        google()
        mavenCentral()
        gradlePluginPortal()
    }
}

rootProject.name = "sese_app"

// NOTE: `sese_ride/android` and `sese_hub/android` are standalone Flutter
// Android builds with their own `settings.gradle.kts`, `flutter_tools/gradle`,
// and `gradlew`. Do NOT composite both via `includeBuild(...)` or apply
// `dev.flutter.flutter-plugin-loader` here — both apps resolve the same
// `.pub-cache` Android plugin directories (e.g. `url_launcher_android`), which
// causes Gradle to fail with:
// "Multiple projects in the build are located in the same directory" and hold
// `.gradle/noVersion/buildLogic.lock`.
