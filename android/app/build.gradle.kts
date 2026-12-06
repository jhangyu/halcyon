@file:Suppress("DEPRECATION")

plugins {
    id("com.android.application")
    id("kotlin-android")
    // The Flutter Gradle Plugin must be applied after the Android and Kotlin Gradle plugins.
    id("dev.flutter.flutter-gradle-plugin")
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

    buildTypes {
        release {
            // TODO: Add your own signing config for the release build.
            // Signing with the debug keys for now, so `flutter run --release` works.
            signingConfig = signingConfigs.getByName("debug")
        }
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
