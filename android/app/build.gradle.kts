@file:Suppress("DEPRECATION")

import java.util.Properties

plugins {
    id("com.android.application")
    id("kotlin-android")
    // The Flutter Gradle Plugin must be applied after the Android and Kotlin Gradle plugins.
    id("dev.flutter.flutter-gradle-plugin")
}

class ReleaseKey(val storeFile: File, val storePassword: String, val keyAlias: String, val keyPassword: String)

val releaseKeyEnv = listOf(
    "HALCYON_ANDROID_KEYSTORE_FILE",
    "HALCYON_ANDROID_KEYSTORE_PASSWORD",
    "HALCYON_ANDROID_KEY_ALIAS",
    "HALCYON_ANDROID_KEY_PASSWORD",
)

val releaseKey: ReleaseKey? = run {
    val propsFile = rootProject.file("key.properties")
    if (propsFile.isFile) {
        val props = Properties().apply { propsFile.inputStream().use { load(it) } }
        fun prop(name: String): String = props.getProperty(name)?.takeIf { it.isNotEmpty() }
            ?: throw GradleException("$propsFile: expected a non-empty '$name', found none")
        ReleaseKey(rootProject.file(prop("storeFile")), prop("storePassword"), prop("keyAlias"), prop("keyPassword"))
    } else {
        val values = releaseKeyEnv.map { System.getenv(it)?.takeIf { v -> v.isNotEmpty() } }
        if (values.all { it != null }) {
            ReleaseKey(File(values[0]!!), values[1]!!, values[2]!!, values[3]!!)
        } else {
            null
        }
    }
}

android {
    namespace = "com.example.halcyon"
    compileSdk = 37
    ndkVersion = "28.2.13676358"

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_11
        targetCompatibility = JavaVersion.VERSION_11
    }

    defaultConfig {
        // TODO: Specify your own unique Application ID (https://developer.android.com/studio/build/application-id.html).
        applicationId = "com.example.halcyon"
        // You can update the following values to match your application needs.
        // For more information, see: https://flutter.dev/to/review-gradle-config.
        // 29: the ceyx display surface needs ImageReader with a usage argument
        // (ruling D6, 2026-10-23).
        minSdk = 29
        targetSdk = flutter.targetSdkVersion
        versionCode = flutter.versionCode
        versionName = flutter.versionName
    }

    // Ship the ceyx libraries byte-identical to the pinned release, so the CI
    // check H-DECODER-HASH (scripts/ci/assertions.py) can compare them with
    // scripts/ceyx_release_pin.json. Without this, packaging strips libheif.so
    // and libde265.so, and their sha256 no longer matches the pin.
    packaging {
        jniLibs {
            // Store .so files deflated in the APK (extracted at install time):
            // user ruling 2026-12-06, ~63 MB -> ~25 MB download.
            useLegacyPackaging = true
            keepDebugSymbols += setOf(
                "**/libdng_decoder_native.so",
                "**/libheif.so",
                "**/libde265.so",
            )
        }
    }

    // One fixed release key on every machine, so a new APK installs over the
    // old one (user ruling 2026-12-06). Local builds read android/key.properties
    // (gitignored, storeFile relative to android/); CI reads the environment
    // variables that scripts/ci/android_keystore.py and the workflow set.
    signingConfigs {
        create("release") {
            if (releaseKey != null) {
                storeFile = releaseKey.storeFile
                storePassword = releaseKey.storePassword
                keyAlias = releaseKey.keyAlias
                keyPassword = releaseKey.keyPassword
            }
        }
    }

    buildTypes {
        release {
            signingConfig = signingConfigs.getByName("release")
        }
    }
}

// No silent fallback to the debug key: a release task without a release key
// fails before it builds anything. Debug builds do not need the key.
gradle.taskGraph.whenReady {
    val releaseTasks = allTasks.filter { it.project == project && it.name.contains("Release") }
    if (releaseKey == null && releaseTasks.isNotEmpty()) {
        throw GradleException(
            "Release signing key missing: expected android/key.properties or the " +
                "environment variables ${releaseKeyEnv.joinToString()} " +
                "(all non-empty); found neither, for task ${releaseTasks.first().path}",
        )
    }
}

flutter {
    source = "../.."
}

kotlin {
    compilerOptions {
        jvmTarget.set(org.jetbrains.kotlin.gradle.dsl.JvmTarget.JVM_11)
    }
}
