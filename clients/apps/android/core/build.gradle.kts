// The client core and its Kotlin API. The core is the TypeScript one (clients/packages/core), run by Hermes
// (clients/packages/core/native/engine.cpp, which the iOS app shares, through src/main/cpp/jni.cpp); what it needs of
// the platform (requests, the credential store, SQLite) is in Kotlin; its iroh, which reaches stations, is in Rust
// (clients/packages/mesh/native), linked into the engine.
// `bundleCore` compiles the core's script to Hermes bytecode with the repository's Node tools, so `pnpm install`
// must have run at the repository root.
import java.io.ByteArrayOutputStream

plugins {
    alias(libs.plugins.android.library)
}

/**
 * Runs the core's bundle script: its bytecode is an asset of every variant. The Mini App and Dynamic UI WebView host
 * pages' scripts (`mini-app-host.js`, `dynamic-ui-host.js`) are built from the same sources beside it.
 */
@CacheableTask
abstract class BundleCore @Inject constructor(private val exec: ExecOperations) : DefaultTask() {
    @get:InputFiles
    @get:PathSensitive(PathSensitivity.RELATIVE)
    abstract val sources: ConfigurableFileCollection

    @get:Internal
    abstract val packageDir: DirectoryProperty

    @get:OutputDirectory
    abstract val assets: DirectoryProperty

    @get:Internal
    abstract val scratch: DirectoryProperty

    @TaskAction
    fun bundle() {
        exec.exec {
            workingDir = packageDir.get().asFile
            commandLine(
                "node", "scripts/mobile-bundle.ts",
                scratch.get().file("core.js").asFile.path,
                assets.get().file("core.hbc").asFile.path,
            )
        }
        exec.exec {
            workingDir = packageDir.get().asFile
            commandLine("node", "scripts/mini-app-android-bundle.mjs", assets.get().file("mini-app-host.js").asFile.path)
        }
        exec.exec {
            workingDir = packageDir.get().asFile
            commandLine("node", "scripts/dynamic-ui-android-bundle.mjs", assets.get().file("dynamic-ui-host.js").asFile.path)
        }
    }
}

/**
 * The phones' iroh as a static library for the engine (systems/station/scripts/native.ts, part client-mesh): prebuilt,
 * or, outside CI, built here when it is not and this machine has Rust. Without it the engine is built without the
 * mesh, and the app reaches no station. `linked` says which ("linked" or "none"), and is written only when that
 * changes: CMake reads it, and configures the engine again when it does.
 */
abstract class MeshNative @Inject constructor(private val exec: ExecOperations) : DefaultTask() {
    @get:Internal
    abstract val repository: DirectoryProperty

    @get:OutputFile
    abstract val library: RegularFileProperty

    @get:OutputFile
    abstract val linked: RegularFileProperty

    @TaskAction
    fun get() {
        val said = ByteArrayOutputStream()
        // A machine without Node (a build without the client core) gets none either.
        val got = runCatching {
            exec.exec {
                workingDir = repository.get().asFile
                commandLine(
                    "node", "systems/station/scripts/native.ts",
                    if (System.getenv("CI").isNullOrEmpty()) "path" else "fetch", "client-mesh", "android-arm64",
                )
                standardOutput = said
                isIgnoreExitValue = true
            }.exitValue == 0
        }.getOrDefault(false)
        val out = library.get().asFile
        out.parentFile.mkdirs()
        val now = if (got) "linked" else "none"
        if (got) {
            File(said.toString().trim(), "libcomma_mesh.a").copyTo(out, overwrite = true)
        } else {
            out.delete()
            logger.warn("The phones' iroh (client-mesh) is not prebuilt for this source: this build reaches no station.")
        }
        val kept = linked.get().asFile
        if (!kept.exists() || kept.readText() != now) kept.writeText(now)
    }
}

val repositoryRoot = rootProject.layout.projectDirectory.dir("../../..")

val meshNative = tasks.register<MeshNative>("meshNative") {
    description = "Gets the phones' iroh for the core's engine."
    repository.set(repositoryRoot)
    library.set(layout.buildDirectory.file("intermediates/comma-mesh/arm64-v8a/libcomma_mesh.a"))
    linked.set(layout.buildDirectory.file("intermediates/comma-mesh/arm64-v8a/state"))
    // Whether it is current is native.ts's to say (the key of its sources): asked every build, answered from its cache.
    outputs.upToDateWhen { false }
}
tasks.configureEach {
    if (name.startsWith("configureCMake") || name.startsWith("buildCMake")) dependsOn(meshNative)
}

val bundleCore = tasks.register<BundleCore>("bundleCore") {
    description = "Compiles the client core to Hermes bytecode."
    val packages = repositoryRoot.dir("clients/packages")
    sources.from(fileTree(packages) {
        include("core/src/**", "core/scripts/**", "core/package.json")
        include("core-kernel/src/**", "chat-contract/src/**", "session-contract/src/**")
        include("recommendation-contract/src/**", "mesh/src/**", "i18n/src/**")
        include("miniapp-sdk/src/**")
        exclude("**/*.test.ts", "**/test/**", "**/testing/**")
    })
    sources.from(fileTree(repositoryRoot.dir("clients/shared/i18n/messages")))
    sources.from(repositoryRoot.file("pnpm-lock.yaml"))
    sources.from(rootProject.layout.projectDirectory.file("gradle/libs.versions.toml"))
    packageDir.set(repositoryRoot.dir("clients/packages/core"))
    scratch.set(layout.buildDirectory.dir("intermediates/core-script"))
}

android {
    namespace = "surf.comma.android.core"
    compileSdk {
        version = release(37)
    }
    buildToolsVersion = "37.0.0"
    ndkVersion = "27.2.12479018"

    defaultConfig {
        minSdk = 35
        ndk { abiFilters += "arm64-v8a" }
        externalNativeBuild {
            cmake {
                arguments += listOf(
                    "-DANDROID_STL=c++_shared",
                    "-DCOMMA_MESH_DIR=" + layout.buildDirectory.dir("intermediates/comma-mesh/arm64-v8a").get().asFile.path,
                )
            }
        }
        consumerProguardFiles("proguard-rules.pro")
        testInstrumentationRunner = "androidx.test.runner.AndroidJUnitRunner"
    }
    buildFeatures { prefab = true }
    externalNativeBuild { cmake { path = file("src/main/cpp/CMakeLists.txt") } }

    // Hermes and fbjni each bring the C++ runtime the NDK puts in too. The device tests' APK also gets the libraries
    // the core links from both this module and their packages.
    packaging {
        jniLibs { pickFirsts += listOf("**/libc++_shared.so", "**/libhermes.so", "**/libfbjni.so", "**/libjsi.so") }
    }

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }
}

// `-Pcomma.clientCore=false` builds without the core's bytecode (and so without Node): the unit tests run a test core
// and never load it, and CI runs them so.
val withClientCore = providers.gradleProperty("comma.clientCore").orNull != "false"

androidComponents.onVariants { variant ->
    if (withClientCore) variant.sources.assets?.addGeneratedSourceDirectory(bundleCore, BundleCore::assets)
}

dependencies {
    api(libs.kotlinx.coroutines.android)
    api(libs.okhttp)
    implementation(libs.hermes.android)
    implementation(libs.nativeloader)
    // Only for its JSI: none of React Native's own libraries or classes.
    implementation(libs.react.android) { isTransitive = false }
    implementation(libs.androidx.sqlite.bundled)
    testImplementation(libs.junit)
    testImplementation(libs.kotlinx.coroutines.test)
    testImplementation(libs.okhttp.mockwebserver)
    testImplementation(libs.org.json)
    // Device tests run the Hermes the app carries. React Native's resources refer to AppCompat, which the app gets
    // with Material.
    androidTestImplementation(libs.junit)
    androidTestImplementation(libs.androidx.test.runner)
    androidTestImplementation(libs.material)
}
