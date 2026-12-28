import groovy.json.JsonSlurper
import java.security.MessageDigest
import java.util.HexFormat
import javax.inject.Inject
import org.gradle.process.ExecOperations

plugins {
    id("com.android.application")
    id("dev.flutter.flutter-gradle-plugin")
}

abstract class CompileRoutingLibrary : DefaultTask() {
    @get:InputDirectory abstract val moduleDir: DirectoryProperty
    @get:InputFile abstract val clang: RegularFileProperty
    @get:OutputDirectory abstract val jniLibs: DirectoryProperty
    @get:Inject abstract val execOperations: ExecOperations

    @TaskAction
    fun compileLibrary() {
        // Go also emits a C header. Only stage the shared library for packaging.
        val library = temporaryDir.resolve("libyunxian_route.so")
        val compiler = clang.get().asFile.invariantSeparatorsPath
        execOperations.exec {
            workingDir(moduleDir.get().asFile)
            environment("GOOS", "android")
            environment("GOARCH", "arm64")
            environment("CGO_ENABLED", "1")
            environment("CC", "\"$compiler\" --target=aarch64-linux-android24")
            commandLine(
                "go", "build", "-trimpath", "-buildvcs=false", "-buildmode=c-shared",
                "-ldflags", "-s -w -extldflags=-Wl,-z,max-page-size=16384",
                "-o", library.absolutePath, "."
            )
        }
        library.copyTo(jniLibs.file("arm64-v8a/${library.name}").get().asFile, overwrite = true)
    }
}

abstract class StageRoutingAssets : DefaultTask() {
    @get:InputFile abstract val manifest: RegularFileProperty
    @get:InputFiles abstract val databases: ConfigurableFileCollection
    @get:InputFile abstract val license: RegularFileProperty
    @get:OutputDirectory abstract val assets: DirectoryProperty
    @get:Inject abstract val fileOperations: FileSystemOperations

    @TaskAction
    fun stageAssets() {
        val doc = JsonSlurper().parse(manifest.get().asFile) as Map<*, *>
        val entries = (doc["geodata"] as Map<*, *>)["files"] as Map<*, *>
        val sha256 = MessageDigest.getInstance("SHA-256")
        databases.files.forEach { file ->
            val expected = (entries[file.name] as? Map<*, *>)?.get("sha256")
            val actual = HexFormat.of().formatHex(sha256.digest(file.readBytes()))
            check(actual == expected) { "Routing asset SHA-256 mismatch for ${file.name}" }
        }
        fileOperations.sync {
            into(assets)
            into("routing") { from(databases, license) }
        }
    }
}

android {
    namespace = "com.yunxian.client"
    compileSdk = flutter.compileSdkVersion
    ndkVersion = flutter.ndkVersion

    // Use the library's Java configuration and key APIs. Our router owns the
    // sole TUN and embeds wireguard-go, so the standalone backends are unused.
    packaging.jniLibs.excludes += setOf("**/libwg-go.so", "**/libwg.so", "**/libwg-quick.so")

    compileOptions {
        isCoreLibraryDesugaringEnabled = true
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    defaultConfig {
        applicationId = "com.yunxian.client"
        manifestPlaceholders["appLabel"] = "云弦"
        minSdk = flutter.minSdkVersion
        targetSdk = flutter.targetSdkVersion
        versionCode = flutter.versionCode
        versionName = flutter.versionName
        testInstrumentationRunner = "androidx.test.runner.AndroidJUnitRunner"

        // The ARM64 build must not advertise plugin-only ABIs without a Flutter engine.
        if (project.findProperty("target-platform") == "android-arm64" &&
            project.findProperty("split-per-abi") != "true") {
            ndk.abiFilters.apply {
                clear()
                add("arm64-v8a")
            }
        }
    }

    buildTypes {
        debug {
            // An opt-in, separate Android UID for system permission tests.
            if (project.findProperty("isolatedVpnTest") == "true") {
                applicationIdSuffix = ".acceptance"
                manifestPlaceholders["appLabel"] = "云弦验收"
            }
        }
        release {
            // Keep the local self-test upgrade path from 7.1. Do not distribute this signing key.
            signingConfig = signingConfigs.getByName("debug")
        }
    }
}

val routingModule = layout.projectDirectory.dir("../routing")
val coreFiles = layout.projectDirectory.dir("../../assets/core")
val routingClang = androidComponents.sdkComponents.ndkDirectory.map { ndk ->
    val hostCompiler = when {
        File.separatorChar == '\\' -> "windows-x86_64/bin/clang.exe"
        System.getProperty("os.name").startsWith("Mac") -> "darwin-x86_64/bin/clang"
        else -> "linux-x86_64/bin/clang"
    }
    ndk.file("toolchains/llvm/prebuilt/$hostCompiler")
}

androidComponents.onVariants { variant ->
    val suffix = variant.name.replaceFirstChar { it.uppercase() }
    val library = tasks.register<CompileRoutingLibrary>("compile${suffix}RoutingLibrary") {
        moduleDir.set(routingModule)
        clang.set(routingClang)
    }
    val data = tasks.register<StageRoutingAssets>("stage${suffix}RoutingAssets") {
        manifest.set(coreFiles.file("manifest.json"))
        databases.from(coreFiles.file("geodata/geosite.dat"), coreFiles.file("country.mmdb"))
        license.set(coreFiles.file("LICENSE.meta-rules-dat.txt"))
    }
    variant.sources.jniLibs?.addGeneratedSourceDirectory(library, CompileRoutingLibrary::jniLibs)
    variant.sources.assets?.addGeneratedSourceDirectory(data, StageRoutingAssets::assets)
}

dependencies {
    implementation("com.wireguard.android:tunnel:1.0.20260102")
    coreLibraryDesugaring("com.android.tools:desugar_jdk_libs:2.1.5")
    testImplementation("junit:junit:4.13.2")
    androidTestImplementation("androidx.test:runner:1.7.0")
    androidTestImplementation("junit:junit:4.13.2")
}

kotlin {
    compilerOptions {
        jvmTarget = org.jetbrains.kotlin.gradle.dsl.JvmTarget.JVM_17
    }
}

flutter {
    source = "../.."
}
