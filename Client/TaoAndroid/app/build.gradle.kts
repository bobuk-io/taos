plugins {
    id("com.android.application")
    id("org.jetbrains.kotlin.android")
    id("org.jetbrains.kotlin.plugin.compose")
}

// The release key lives outside the repository: its keystore and passwords are Gradle properties,
// best kept in ~/.gradle/gradle.properties (README "Release APK"). Without them the release APK is
// left unsigned.
val releaseStoreFile = providers.gradleProperty("taoReleaseStoreFile").orNull
// So does the Firebase app that push goes through: the Gradle property taoGoogleServicesFile names
// its google-services.json (README "Push"). Without it the Firebase fields are empty and push is off.
val googleServicesFile = providers.gradleProperty("taoGoogleServicesFile").orNull?.takeIf(String::isNotBlank)
// A release's build, -PtaoBuild: the UTC moment as yyyyMMddHHmmss, which the
// download page publishes and the updater compares; the version code is that moment in minutes (README
// "Updates"). Where releases are published and the token that fetches them are Gradle properties as well;
// without them the app never looks for an update.
val taoBuild = providers.gradleProperty("taoBuild").orNull?.takeIf(String::isNotBlank)
val updateUrl = providers.gradleProperty("taoUpdateUrl").orNull.orEmpty()
val updateToken = providers.gradleProperty("taoUpdateToken").orNull.orEmpty()
// The default server of our own early builds, for installs that never stored an address (TaoIdentityStore).
val formerServer = providers.gradleProperty("taoFormerServer").orNull.orEmpty()

android {
    namespace = "team.oranges.tao"
    compileSdk = 35
    ndkVersion = "27.2.12479018"

    defaultConfig {
        applicationId = "team.oranges.tao"
        minSdk = 28
        targetSdk = 35
        testInstrumentationRunner = "androidx.test.runner.AndroidJUnitRunner"
        versionCode = taoBuild?.let(::taoVersionCode) ?: 1
        versionName = "1.0.0"
        // Only what libtao_core is built for (tao-core/build-android.sh): a phone of another ABI cannot run
        // the app anyway, and MapLibre's native library would add some 10 MB for each of them.
        ndk { abiFilters += listOf("arm64-v8a", "x86_64") }

        val firebase = googleServicesFile?.let { taoGoogleServices(file(it).readText(), applicationId!!) }
        buildConfigField("String", "FIREBASE_PROJECT_ID", "\"${firebase?.projectId.orEmpty()}\"")
        buildConfigField("String", "FIREBASE_APP_ID", "\"${firebase?.appId.orEmpty()}\"")
        buildConfigField("String", "FIREBASE_API_KEY", "\"${firebase?.apiKey.orEmpty()}\"")
        buildConfigField("String", "FIREBASE_SENDER_ID", "\"${firebase?.senderId.orEmpty()}\"")
        buildConfigField("String", "TAO_BUILD", "\"${taoBuild.orEmpty()}\"")
        buildConfigField("String", "UPDATE_URL", "\"$updateUrl\"")
        buildConfigField("String", "UPDATE_TOKEN", "\"$updateToken\"")
        buildConfigField("String", "FORMER_SERVER_URL", "\"$formerServer\"")
    }

    signingConfigs {
        if (releaseStoreFile != null) {
            create("release") {
                storeFile = file(releaseStoreFile)
                storePassword = providers.gradleProperty("taoReleaseStorePassword").get()
                keyAlias = providers.gradleProperty("taoReleaseKeyAlias").get()
                keyPassword = providers.gradleProperty("taoReleaseKeyPassword").get()
            }
        }
    }

    buildTypes {
        getByName("release") {
            signingConfig = signingConfigs.findByName("release")
        }
    }

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    kotlinOptions {
        jvmTarget = "17"
    }

    buildFeatures {
        compose = true
        buildConfig = true
    }

    // A string without its Russian or Ukrainian translation fails lint (TaoStringsTest checks the same).
    lint {
        error += "MissingTranslation"
    }

    packaging {
        jniLibs {
            useLegacyPackaging = false
        }
    }
}

// docs/client-ui.md §2.10: docs/themes.json is the one source of the colour themes. It goes into the app's assets
// unchanged (TaoThemeCatalogue reads it from there); a change to it needs only a new build.
abstract class TaoThemesAsset : DefaultTask() {
    @get:InputFile abstract val source: RegularFileProperty
    @get:OutputDirectory abstract val outputDir: DirectoryProperty

    @TaskAction fun copy() {
        source.get().asFile.copyTo(outputDir.get().file("themes.json").asFile, overwrite = true)
    }
}

val taoThemesAsset = tasks.register<TaoThemesAsset>("taoThemesAsset") {
    source.set(rootProject.file("../../docs/themes.json"))
    outputDir.set(layout.buildDirectory.dir("generated/themes-assets"))
}

// A build handed out to others carries the licences of everything in it: -PtaoLicencesFile names the text, which becomes
// the asset THIRD-PARTY-LICENCES.txt. What goes into that text is `releaseLibraries`' list.
abstract class TaoLicencesAsset : DefaultTask() {
    @get:InputFile abstract val source: RegularFileProperty
    @get:OutputDirectory abstract val outputDir: DirectoryProperty

    @TaskAction fun copy() {
        source.get().asFile.copyTo(outputDir.get().file("THIRD-PARTY-LICENCES.txt").asFile, overwrite = true)
    }
}

val taoLicencesAsset = providers.gradleProperty("taoLicencesFile").orNull?.takeIf(String::isNotBlank)?.let { licences ->
    tasks.register<TaoLicencesAsset>("taoLicencesAsset") {
        source.set(file(licences))
        outputDir.set(layout.buildDirectory.dir("generated/licences-assets"))
    }
}

androidComponents {
    onVariants { variant ->
        variant.sources.assets?.addGeneratedSourceDirectory(taoThemesAsset, TaoThemesAsset::outputDir)
        taoLicencesAsset?.let { variant.sources.assets?.addGeneratedSourceDirectory(it, TaoLicencesAsset::outputDir) }
    }
}

// LiveKit reads and rewrites session descriptions with the SDP parser of JAIN SIP. The rest of that library, a whole SIP
// stack, is never used, and its javax.sip interfaces are under a licence of Sun's and BEA's that is not an open one: only the
// parser goes into the app (TaoSdpParserTest). The version is the one LiveKit asks for; look at it when LiveKit moves.
val sdpParser: Configuration by configurations.creating { isTransitive = false }
val sdpParserJar = tasks.register<Jar>("sdpParserJar") {
    description = "Makes a jar of JAIN SIP's SDP parser alone."
    archiveBaseName.set("jain-sdp")
    destinationDirectory.set(layout.buildDirectory.dir("sdp-parser"))
    from(sdpParser.elements.map { jars -> jars.map { zipTree(it) } })
    include("android/javax/sdp/**", "android/gov/nist/javax/sdp/**", "android/gov/nist/core/**")
    include("android/gov/nist/javax/sip/Utils*.class") // Its lexer's helper.
    includeEmptyDirs = false
}

/** The libraries of the release APK, one a line: `group:name:version`, then the jars and AARs it brings, after tabs. */
abstract class TaoReleaseLibraries : DefaultTask() {
    @get:Input abstract val libraries: ListProperty<String>
    @get:OutputFile abstract val output: RegularFileProperty

    @TaskAction fun write() {
        output.get().asFile.writeText(libraries.get().joinToString("\n", postfix = "\n"))
    }
}

tasks.register<TaoReleaseLibraries>("releaseLibraries") {
    description = "Lists the libraries of the release APK in build/release-libraries.txt."
    output.set(layout.buildDirectory.file("release-libraries.txt"))
    libraries.set(provider {
        val resolved = configurations.getByName("releaseRuntimeClasspath").incoming
        val files = mutableMapOf<String, MutableSet<String>>()
        for (type in listOf("aar", "jar")) {
            resolved.artifactView {
                lenient(true)
                attributes.attribute(Attribute.of("artifactType", String::class.java), type)
            }.artifacts.forEach { files.getOrPut(it.id.componentIdentifier.displayName, ::mutableSetOf) += it.file.absolutePath }
        }
        val whole = resolved.resolutionResult.allComponents.map { it.id }.filterIsInstance<org.gradle.api.artifacts.component.ModuleComponentIdentifier>()
            .map { (listOf(it.displayName) + files[it.displayName].orEmpty().sorted()).joinToString("\t") }
        val cut = sdpParser.incoming.artifacts.map { "${it.id.componentIdentifier.displayName}\t${it.file.absolutePath}" }
        (whole + cut).sorted()
    })
}

tasks.register<Exec>("buildRustAndroid") {
    val script = rootProject.file("../tao-core/build-android.sh")
    workingDir(rootProject.projectDir)
    commandLine("bash", script.absolutePath)
}

tasks.named("preBuild").configure {
    dependsOn("buildRustAndroid")
}

// Unit tests run in several JVMs at once (one per two cores), so the whole suite is not a queue.
tasks.withType<Test>().configureEach {
    maxParallelForks = (Runtime.getRuntime().availableProcessors() / 2).coerceAtLeast(1)
}

// The unit tests named *CoreTest run tao-core itself: the host build of the library that buildRustAndroid makes
// first, through the desktop JNA. They run in testDebugCoreUnitTest, after the others, which never load the core
// and stand in for it (TaoKeyCheck.Core, for one, compares keys only without it).
val coreUnitTests = "**/*CoreTest.class"
val hostCoreLibrary = rootProject.file("../tao-core/target/release/" +
    if (System.getProperty("os.name").startsWith("Mac")) "libtao_core.dylib" else "libtao_core.so")
afterEvaluate {
    val unitTests = tasks.named<Test>("testDebugUnitTest")
    val coreTests = tasks.register<Test>("testDebugCoreUnitTest") {
        description = "Runs the unit tests that load tao-core (*CoreTest)."
        group = "verification"
        testClassesDirs = unitTests.get().testClassesDirs
        classpath = unitTests.get().classpath
        include(coreUnitTests)
        systemProperty("uniffi.component.tao_core.libraryOverride", hostCoreLibrary.absolutePath)
        dependsOn("buildRustAndroid")
        mustRunAfter(unitTests)
    }
    unitTests.configure {
        exclude(coreUnitTests)
        finalizedBy(coreTests)
    }
}

dependencies {
    implementation(platform("androidx.compose:compose-bom:2025.02.00"))
    implementation("androidx.activity:activity-compose:1.10.1")
    implementation("androidx.core:core-ktx:1.15.0")
    implementation("androidx.compose.material3:material3")
    implementation("androidx.compose.ui:ui")
    implementation("androidx.compose.ui:ui-tooling-preview")
    implementation("androidx.lifecycle:lifecycle-runtime-compose:2.8.7")
    // The app lock (docs/client.md "App lock"): the process's stop and start, and BiometricPrompt with the
    // screen lock, which needs a FragmentActivity.
    implementation("androidx.lifecycle:lifecycle-process:2.8.7")
    implementation("androidx.biometric:biometric:1.1.0")
    implementation("androidx.fragment:fragment-ktx:1.8.5")
    implementation("androidx.webkit:webkit:1.12.1")
    implementation("org.jetbrains.kotlinx:kotlinx-coroutines-android:1.10.1")
    implementation("net.java.dev.jna:jna:5.14.0@aar")
    implementation("com.google.zxing:core:3.5.3")
    implementation("androidx.work:work-runtime-ktx:2.10.0")
    // The scanner's camera; QR codes are read (and the v1 transfer drawn) with ZXing, Baukodes with tao-core.
    implementation("androidx.camera:camera-camera2:1.5.3")
    implementation("androidx.camera:camera-lifecycle:1.5.3")
    implementation("androidx.camera:camera-view:1.5.3")
    // Video messages and video avatars: ExoPlayer plays them, Transformer makes the MP4s this phone sends.
    // 1.9.x is the last line that builds with compileSdk 35 (1.10 needs 36).
    implementation("androidx.media3:media3-common:1.9.4")
    implementation("androidx.media3:media3-exoplayer:1.9.4")
    implementation("androidx.media3:media3-ui:1.9.4")
    implementation("androidx.media3:media3-transformer:1.9.4")
    implementation("androidx.media3:media3-effect:1.9.4")
    // Maps of shared locations (docs/protocol.md "Maps"), drawn from the style the server names. The OpenGL ES
    // build: since 13.0 plain `android-sdk` renders with Vulkan, which an Android 9 phone need not have.
    implementation("org.maplibre.gl:android-sdk-opengl:13.7.1")
    // Calls (docs/protocol.md "Calls"): LiveKit's client (Apache 2.0) with its own build of WebRTC. 2.28 is the last
    // line with one native library; later ones add a second. Its AudioSwitch lives only on JitPack and is left out:
    // the app routes a call's sound itself (TaoCallAudio.kt).
    implementation("io.livekit:livekit-android:2.28.2") {
        exclude(group = "com.github.davidliu", module = "audioswitch")
        exclude(group = "javax.sip", module = "android-jain-sip-ri")
    }
    sdpParser("javax.sip:android-jain-sip-ri:1.3.0-91")
    implementation(files(sdpParserJar))
    // Telecom for a call of this app's own: the sound's route, headset buttons, and holding it for the phone's other calls.
    implementation("androidx.core:core-telecom:1.0.1")
    // The live socket that tells of calls while the app is in front (TaoCallLive.kt): the version LiveKit brings anyway.
    implementation("com.squareup.okhttp3:okhttp:4.12.0")
    // LiveKit brings it at run time only, and its encryption type is a protobuf enum.
    compileOnly("com.google.protobuf:protobuf-javalite:3.25.9")
    androidTestCompileOnly("com.google.protobuf:protobuf-javalite:3.25.9")
    // FCM wake-ups only: no Analytics or other Firebase products.
    implementation(platform("com.google.firebase:firebase-bom:35.0.0"))
    implementation("com.google.firebase:firebase-messaging")

    debugImplementation("androidx.compose.ui:ui-tooling")
    debugImplementation("androidx.compose.ui:ui-test-manifest")

    testImplementation("junit:junit:4.13.2")
    // The *CoreTest unit tests load tao-core on this computer; the AAR above carries only Android's own native JNA.
    testImplementation("net.java.dev.jna:jna:5.14.0")
    // Android's org.json is a stub in JVM unit tests; the wire and engine tests need the real one.
    testImplementation("org.json:json:20240303")
    // The sealed store's conversion runs against SQLite itself (TaoLocalStoreMigrationTest).
    testImplementation("org.robolectric:robolectric:4.14.1")
    testImplementation("androidx.test:core:1.6.1")
    // The call engine's times, on a clock the tests move.
    testImplementation("org.jetbrains.kotlinx:kotlinx-coroutines-test:1.10.1")
    androidTestImplementation(platform("androidx.compose:compose-bom:2025.02.00"))
    androidTestImplementation("androidx.compose.ui:ui-test-junit4")
    androidTestImplementation("androidx.test.ext:junit:1.2.1")
    androidTestImplementation("androidx.test:runner:1.6.2")
    androidTestImplementation("androidx.test:core:1.6.1")
}

// A release never lets its screen be captured nor its lock be left out (TaoReleaseBuildTest): no release APK without that check.
val checkReleaseBuild = tasks.register<Test>("checkReleaseBuild") {
    description = "Checks what only a release build must hold to (TaoReleaseBuildTest)."
    group = "verification"
    filter.includeTestsMatching("team.oranges.tao.TaoReleaseBuildTest")
}
afterEvaluate {
    val unitTests = tasks.named<Test>("testReleaseUnitTest")
    checkReleaseBuild.configure {
        testClassesDirs = unitTests.get().testClassesDirs
        classpath = unitTests.get().classpath
        systemProperty("tao.releaseBuild", "true")
    }
    tasks.named("packageRelease").configure { dependsOn(checkReleaseBuild) }
}
