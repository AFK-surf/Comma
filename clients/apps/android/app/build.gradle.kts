import java.util.Properties
import java.security.KeyStore
import java.security.PrivateKey
import javax.inject.Inject
import org.gradle.api.DefaultTask
import org.gradle.api.file.DirectoryProperty
import org.gradle.api.file.RegularFileProperty
import org.gradle.api.tasks.CacheableTask
import org.gradle.api.provider.MapProperty
import org.gradle.api.tasks.Input
import org.gradle.api.tasks.InputFile
import org.gradle.api.tasks.OutputDirectory
import org.gradle.api.tasks.PathSensitive
import org.gradle.api.tasks.PathSensitivity
import org.gradle.api.tasks.TaskAction
import org.gradle.process.ExecOperations

@CacheableTask
abstract class GenerateFixtureImagesTask : DefaultTask() {
    @get:InputFile
    @get:PathSensitive(PathSensitivity.NONE)
    abstract val scriptFile: RegularFileProperty

    @get:OutputDirectory
    abstract val outputDir: DirectoryProperty

    @get:Inject
    abstract val execOperations: ExecOperations

    @TaskAction
    fun generate() {
        val drawableDir = outputDir.dir("drawable-nodpi").get().asFile
        drawableDir.mkdirs()
        execOperations.exec {
            commandLine(
                "python3",
                scriptFile.get().asFile.absolutePath,
                "--output",
                drawableDir.absolutePath,
            )
        }
    }
}

// AGP's BuildConfig also holds the version name and code, which change with each staging
// and Play build: every class compiled against it would then be rebuilt and re-shrunk.
// This BuildConfig holds only the fixed build facts; the app reads its version from PackageManager.
@CacheableTask
abstract class GenerateBuildConfigTask : DefaultTask() {
    @get:Input
    abstract val booleans: MapProperty<String, Boolean>

    @get:Input
    abstract val strings: MapProperty<String, String>

    @get:OutputDirectory
    abstract val outputDir: DirectoryProperty

    private fun String.javaLiteral(): String = buildString {
        append('"')
        for (char in this@javaLiteral) when {
            char == '\\' -> append("\\\\")
            char == '"' -> append("\\\"")
            // A \u escape of a line break would end the literal: control characters use octal.
            char < ' ' -> append("\\%03o".format(char.code))
            char > '~' -> append("\\u%04x".format(char.code))
            else -> append(char)
        }
        append('"')
    }

    @TaskAction
    fun generate() {
        val directory = outputDir.dir("surf/comma/android").get().asFile
        outputDir.get().asFile.deleteRecursively()
        directory.mkdirs()
        val fields = booleans.get().toSortedMap().map { (name, value) ->
            // As AGP: a debuggable build's DEBUG is not a compile-time constant.
            val literal = if (name == "DEBUG" && value) "Boolean.parseBoolean(\"true\")" else value.toString()
            "  public static final boolean $name = $literal;"
        } + strings.get().toSortedMap().map { (name, value) ->
            "  public static final String $name = ${value.javaLiteral()};"
        }
        File(directory, "BuildConfig.java").writeText(
            "package surf.comma.android;\n\npublic final class BuildConfig {\n" +
                fields.joinToString("\n", postfix = "\n") + "}\n",
        )
    }
}

/**
 * Runs the client core's bundle script: its Hermes bytecode (`core.hbc`) is an asset of every variant. The Mini App
 * and Dynamic UI WebView host pages' scripts (`mini-app-host.js`, `dynamic-ui-host.js`) are built from the same
 * sources beside it. `pnpm install` must have run at the repository root.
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

plugins {
    alias(libs.plugins.android.application)
    alias(libs.plugins.aboutlibraries)
}

val localProperties = providers.fileContents(rootProject.layout.projectDirectory.file("local.properties"))
    .asText.map { Properties().apply { load(it.reader()) } }.orElse(Properties())
// Emulator -> host loopback. For a phone, use adb reverse tcp:8787 tcp:8787 with
// -Pcomma.devBaseUrl=http://127.0.0.1:8787, or supply a reachable LAN URL.
val devBaseUrl = providers.gradleProperty("comma.devBaseUrl")
    .orElse(providers.environmentVariable("COMMA_DEV_BASE_URL"))
    .orElse(localProperties.map { it.getProperty("comma.devBaseUrl", "http://10.0.2.2:8787") })

val unsignedInternal = providers.gradleProperty("comma.unsignedInternal").orNull == "true"
fun internalSetting(name: String) = if (unsignedInternal) providers.provider { "" } else providers.environmentVariable(name)
    .orElse(localProperties.map { it.getProperty(name, "") })
val internalKeystore = internalSetting("COMMA_INTERNAL_KEYSTORE").map {
    val path = it.ifBlank { "${System.getProperty("user.home")}/.comma-android/internal.keystore" }
    rootProject.file(if (path.startsWith("~/")) System.getProperty("user.home") + path.drop(1) else path)
}
val internalKeyAlias = internalSetting("COMMA_INTERNAL_KEY_ALIAS")
val internalStorePassword = internalSetting("COMMA_INTERNAL_STORE_PASSWORD")
val internalKeyPassword = internalSetting("COMMA_INTERNAL_KEY_PASSWORD")

// Production versions come from version.properties. CI gives staging its own increasing code.
val appVersion = Properties().apply {
    rootProject.file("version.properties").reader().use { load(it) }
}
val appVersionCode = appVersion.getProperty("versionCode")?.toIntOrNull()
    ?.takeIf { it > 0 } ?: throw GradleException("version.properties needs a positive integer versionCode")
val appVersionName = appVersion.getProperty("versionName")?.trim()
    ?.takeIf { it.isNotEmpty() } ?: throw GradleException("version.properties needs a versionName")
// Google Play uses Client Checks' counter for both internal and production tracks.
val playBuildCode = providers.gradleProperty("comma.playVersionCode").map {
    it.toIntOrNull()?.takeIf { code -> code in 1..2100000000 }
        ?: throw GradleException("comma.playVersionCode must be in 1..2100000000")
}
val stagingBuildCode = providers.gradleProperty("comma.stagingVersionCode").map {
    it.toIntOrNull()?.takeIf { code -> code in 1..2100000000 }
        ?: throw GradleException("comma.stagingVersionCode must be in 1..2100000000")
}

fun gitOutput(vararg arguments: String) = providers.exec {
    workingDir(rootProject.projectDir)
    commandLine("git", *arguments)
}.standardOutput.asText.map { it.trim() }
// Only changes inside this Android project mark an internal build dirty.
// Lambdas stored by the configuration cache may use only their parameters, not script properties.
val internalVersionName = providers.provider { appVersionName }.zip(gitOutput("rev-parse", "--short", "HEAD")) { name, sha ->
    "$name-$sha"
}.zip(gitOutput("status", "--porcelain", "--untracked-files=normal", "--", ".")) { version, status ->
    version + if (status.isNotEmpty()) "-dirty" else ""
}

// Validate only packaging/signing tasks, so test/lint and other build types need no key.
val signingFile = internalKeystore.get()
// The keystore must stay outside the whole Git checkout, not only outside this Android project.
val repositoryRoot = generateSequence(rootProject.projectDir.canonicalFile) { it.parentFile }
    .firstOrNull { File(it, ".git").exists() } ?: rootProject.projectDir.canonicalFile
val signingOutsideRepository = !signingFile.canonicalFile.toPath()
    .startsWith(repositoryRoot.toPath())
val missingSigningSettings = listOf(
    "COMMA_INTERNAL_KEY_ALIAS" to internalKeyAlias.get(),
    "COMMA_INTERNAL_STORE_PASSWORD" to internalStorePassword.get(),
    "COMMA_INTERNAL_KEY_PASSWORD" to internalKeyPassword.get(),
).filter { it.second.isBlank() }.map { it.first }
val validateInternalSigning = tasks.register("validateInternalSigningConfig") {
    val file = signingFile
    val outsideRepository = signingOutsideRepository
    val configured = missingSigningSettings.isEmpty()
    val alias = internalKeyAlias.get()
    val storeSecret = internalStorePassword.get()
    val keySecret = internalKeyPassword.get()
    doLast {
        check(outsideRepository && file.isFile && configured) {
            "Internal signing is not configured. Run scripts/create-internal-keystore.sh, " +
                "save its password in a password manager, and configure COMMA_INTERNAL_KEYSTORE, " +
                "COMMA_INTERNAL_KEY_ALIAS, COMMA_INTERNAL_STORE_PASSWORD and " +
                "COMMA_INTERNAL_KEY_PASSWORD via environment variables or local.properties. " +
                "The keystore must exist outside the repository; there is no debug-key fallback."
        }
        val storeChars = storeSecret.toCharArray()
        val keyChars = keySecret.toCharArray()
        try {
            val store = KeyStore.getInstance(file, storeChars)
            check(store.getKey(alias, keyChars) is PrivateKey)
        } catch (_: Exception) {
            throw GradleException("Cannot open the internal signing key. Check the keystore, alias " +
                "and passwords in environment variables or local.properties. Signing settings are not logged.")
        } finally {
            storeChars.fill('\u0000')
            keyChars.fill('\u0000')
        }
    }
}
if (!unsignedInternal) {
    tasks.matching { it.name in setOf("assembleStagingInternal", "bundleStagingInternal",
        "validateSigningStagingInternal", "packageStagingInternal") }
        .configureEach { dependsOn(validateInternalSigning) }
    tasks.matching { it.name.contains("StagingInternal") }
        .configureEach { mustRunAfter(validateInternalSigning) }
}

android {
    namespace = "surf.comma.android"
    compileSdk { version = release(37) }
    // The SDK packages CI provides (.github/actions/setup-android); AGP would otherwise download its default.
    buildToolsVersion = "37.0.0"
    // The NDK the client core is built with; packaging strips native libraries with its tools.
    ndkVersion = "27.2.12479018"
    defaultConfig {
        applicationId = "surf.comma.android"
        minSdk = 35
        targetSdk = 37
        versionCode = appVersionCode
        versionName = appVersionName
        testInstrumentationRunner = "androidx.test.runner.AndroidJUnitRunner"
        // The client core is built for arm64 alone; another ABI's libraries could not run without it.
        ndk { abiFilters += "arm64-v8a" }
    }
    flavorDimensions += "environment"
    productFlavors {
        create("dev") {
            dimension = "environment"
            applicationIdSuffix = ".dev"
            resValue("string", "app_name", "Comma Dev")
            // A development backend has no web origin: its builds claim no shared app links.
            manifestPlaceholders["miniAppLinkHost"] = "app-dev.comma.invalid"
            manifestPlaceholders["appUrlScheme"] = "comma-dev"
        }
        create("staging") {
            dimension = "environment"
            applicationIdSuffix = ".staging"
            resValue("string", "app_name", "Comma Staging")
            manifestPlaceholders["miniAppLinkHost"] = "app-staging.comma.surf"
            manifestPlaceholders["appUrlScheme"] = "comma-staging"
        }
        create("prod") {
            dimension = "environment"
            resValue("string", "app_name", "Comma")
            manifestPlaceholders["miniAppLinkHost"] = "app.comma.surf"
            manifestPlaceholders["appUrlScheme"] = "comma"
        }
    }
    signingConfigs {
        create("internal") {
            storeFile = signingFile
            keyAlias = internalKeyAlias.get()
            storePassword = internalStorePassword.get()
            keyPassword = internalKeyPassword.get()
        }
    }
    buildTypes {
        // AGP 9.3 enables code shrinking, obfuscation and resource shrinking together.
        release { optimization { enable = true } }
        create("internal") {
            initWith(getByName("release"))
            isDebuggable = false
            signingConfig = if (unsignedInternal) null else signingConfigs.getByName("internal")
            matchingFallbacks += "release"
        }
        create("benchmark") {
            initWith(getByName("release"))
            isDebuggable = false
            signingConfig = signingConfigs.getByName("debug")
            matchingFallbacks += "release"
        }
    }
    sourceSets {
        // initWith copies build settings, not source sets. Reuse release's no-op factories.
        getByName("internal").setRoot("src/release")
        getByName("debug").kotlin.directories.add("src/fixtures/java")
        getByName("benchmark").kotlin.directories.add("src/fixtures/java")
    }
    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }
    buildFeatures { buildConfig = false; resValues = true }
    // The client core's module and the libraries it links (Hermes, fbjni) each bring the same shared libraries.
    packaging {
        jniLibs {
            pickFirsts += listOf("**/libc++_shared.so", "**/libhermes.so", "**/libfbjni.so", "**/libjsi.so")
            // React Native's own libraries come with the JSI the client core takes from it, and are not used.
            excludes += listOf("**/libreactnative.so", "**/libhermestooling.so")
        }
    }
    testOptions {
        unitTests.isIncludeAndroidResources = true
        unitTests.all {
            // The root project's robolectricJars task provides the Android jars.
            it.dependsOn(":robolectricJars")
            it.systemProperty("robolectric.offline", "true")
            it.systemProperty("robolectric.dependency.dir", rootProject.layout.buildDirectory.dir("robolectric").get().asFile.path)
            // Background work runs where it is started (surf.comma.android.ui.Background).
            it.systemProperty("comma.background", "inline")
            // 1,300+ Robolectric tests outgrew Gradle's default 512 MB test worker heap.
            it.maxHeapSize = "1536m"
        }
    }
}

// Only dev has a benchmark variant; every release remains fixture-free.
androidComponents.beforeVariants(androidComponents.selector().withBuildType("benchmark")) {
    if (it.productFlavors.none { flavor -> flavor.second == "dev" }) it.enable = false
}
androidComponents.beforeVariants(androidComponents.selector().withBuildType("internal")) {
    if (it.productFlavors.none { flavor -> flavor.second == "staging" }) it.enable = false
}
androidComponents.onVariants { variant ->
    if (variant.buildType == "debug" || variant.buildType == "benchmark") {
        val taskName = "generate${variant.name.replaceFirstChar { it.uppercase() }}FixtureImages"
        val taskProvider = tasks.register<GenerateFixtureImagesTask>(taskName) {
            scriptFile.set(rootProject.layout.projectDirectory.file("scripts/generate-fixture-images.py"))
        }
        variant.sources.res?.addGeneratedSourceDirectory(taskProvider, GenerateFixtureImagesTask::outputDir)
    }
}
// The client core's assets belong to the app, not to the :core library. Lint reads each library's AAR whole,
// assets included, so core assets in :core would invalidate the app's cached lint on every core-only change.
// `-Pcomma.clientCore=false` builds without them (and so without Node): the unit tests run a test core and never
// load it, and CI's unit tests and lint run so.
val withClientCore = providers.gradleProperty("comma.clientCore").orNull != "false"
val clientPackages = rootProject.layout.projectDirectory.dir("../../../clients/packages")
val bundleCore = tasks.register<BundleCore>("bundleCore") {
    description = "Compiles the client core to Hermes bytecode."
    sources.from(fileTree(clientPackages) {
        include("core/src/**", "core/scripts/**", "core/package.json")
        include("core-kernel/src/**", "chat-contract/src/**", "session-contract/src/**")
        include("recommendation-contract/src/**", "mesh/src/**", "i18n/src/**")
        include("miniapp-sdk/src/**")
        exclude("**/*.test.ts", "**/test/**", "**/testing/**")
    })
    sources.from(fileTree(rootProject.layout.projectDirectory.dir("../../../clients/shared/i18n/messages")))
    sources.from(rootProject.layout.projectDirectory.file("../../../pnpm-lock.yaml"))
    sources.from(rootProject.layout.projectDirectory.file("gradle/libs.versions.toml"))
    packageDir.set(clientPackages.dir("core"))
    scratch.set(layout.buildDirectory.dir("intermediates/core-script"))
}
androidComponents.onVariants { variant ->
    if (withClientCore) variant.sources.assets?.addGeneratedSourceDirectory(bundleCore, BundleCore::assets)
}
// Each environment's URL scheme (as its appUrlScheme placeholder) and backend.
val flavorEndpoints = mapOf(
    "dev" to ("comma-dev" to devBaseUrl),
    "staging" to ("comma-staging" to providers.provider { "https://salix-staging.cue.surf" }),
    "prod" to ("comma" to providers.provider { "https://salix.comma.surf" }),
)
// Sync traffic counters in logcat (no ids, text or credentials); on in debug and internal only.
val syncDiagnosticsBuildTypes = setOf("debug", "internal")
androidComponents.onVariants { variant ->
    val flavor = variant.flavorName.orEmpty()
    val buildType = variant.buildType.orEmpty()
    val debuggable = android.buildTypes.getByName(buildType).isDebuggable
    val (urlScheme, backendBaseUrl) = flavorEndpoints.getValue(flavor)
    val taskName = "generate${variant.name.replaceFirstChar { it.uppercase() }}FixedBuildConfig"
    val taskProvider = tasks.register<GenerateBuildConfigTask>(taskName) {
        booleans.put("DEBUG", debuggable)
        booleans.put("SYNC_DIAGNOSTICS", buildType in syncDiagnosticsBuildTypes)
        strings.put("APPLICATION_ID", variant.applicationId)
        strings.put("BUILD_TYPE", buildType)
        strings.put("FLAVOR", flavor)
        strings.put("APP_URL_SCHEME", urlScheme)
        strings.put("BACKEND_BASE_URL", backendBaseUrl)
    }
    variant.sources.java?.addGeneratedSourceDirectory(taskProvider, GenerateBuildConfigTask::outputDir)
}
androidComponents.onVariants(androidComponents.selector().withBuildType("release")) { variant ->
    if (variant.productFlavors.any { it.second == "prod" } && playBuildCode.isPresent) {
        variant.outputs.forEach { it.versionCode.set(playBuildCode) }
    }
}
// CI stamps the version after packaging so lint and R8 can reuse the repository version.
val fixedInternalVersion = providers.gradleProperty("comma.fixedInternalVersion").orNull == "true"
androidComponents.onVariants(androidComponents.selector().withBuildType("internal")) {
    if (fixedInternalVersion) return@onVariants
    it.outputs.forEach { output ->
        output.versionName.set(internalVersionName)
        if (stagingBuildCode.isPresent) output.versionCode.set(stagingBuildCode)
    }
}

dependencies {
    implementation("com.google.android.play:integrity:1.6.0")
    implementation("androidx.webkit:webkit:1.15.0")
    implementation("io.coil-kt.coil3:coil-core:3.3.0")
    implementation("io.coil-kt.coil3:coil-gif:3.3.0")
    implementation(libs.androidx.media3.exoplayer)
    implementation(libs.androidx.dynamicanimation)
    implementation(libs.material)
    implementation(libs.androidx.work.runtime)
    implementation(libs.androidx.customview)
    implementation(libs.androidx.activity.ktx)
    implementation(libs.androidx.core.ktx)
    implementation(libs.androidx.lifecycle.runtime.ktx)
    implementation(libs.androidx.lifecycle.process)
    implementation(libs.androidx.lifecycle.viewmodel.ktx)
    implementation(project(":scroll"))
    implementation(project(":core"))
    implementation(libs.ratex.android)
    implementation(libs.kotlinx.coroutines.android)
    implementation(libs.okhttp)
    implementation(libs.androidx.credentials)
    implementation(libs.androidx.credentials.play.services.auth)
    implementation(libs.googleid)
    debugImplementation(libs.androidx.metrics.performance)
    "benchmarkImplementation"(libs.androidx.metrics.performance)
    implementation(libs.androidx.profileinstaller)
    testImplementation(libs.junit)
    testImplementation(libs.robolectric)
    testImplementation(libs.kotlinx.coroutines.test)
    testImplementation(libs.org.json)
    testImplementation(libs.sqlite.jdbc)
    androidTestImplementation(libs.androidx.espresso.core)
    androidTestImplementation(libs.androidx.junit)
}

apply(from = rootProject.file("gradle/check-scroll-usage.gradle.kts"))
