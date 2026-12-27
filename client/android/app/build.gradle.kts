plugins {
    id("com.android.application")
    id("dev.flutter.flutter-gradle-plugin")
}

android {
    namespace = "com.yunxian.client"
    compileSdk = flutter.compileSdkVersion
    ndkVersion = flutter.ndkVersion

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    defaultConfig {
        applicationId = "com.yunxian.client"
        minSdk = flutter.minSdkVersion
        targetSdk = flutter.targetSdkVersion
        versionCode = flutter.versionCode
        versionName = flutter.versionName

        // The ARM64 demo must not advertise plugin-only ABIs without a Flutter engine.
        if (project.findProperty("target-platform") == "android-arm64" &&
            project.findProperty("split-per-abi") != "true") {
            ndk.abiFilters.apply {
                clear()
                add("arm64-v8a")
            }
        }
    }

    buildTypes {
        release {
            // Stage 7.1 is a local UI demo only. Use a private signing key before distribution.
            signingConfig = signingConfigs.getByName("debug")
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
