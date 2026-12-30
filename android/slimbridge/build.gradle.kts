import org.jetbrains.kotlin.gradle.dsl.JvmTarget
import org.jetbrains.kotlin.gradle.dsl.KotlinVersion

plugins {
    alias(libs.plugins.android.library)
    alias(libs.plugins.kover)
    // KSP (#55): the annotation processor runs over the unit-test sources
    // only, so the annotated fixtures and their parity tests compile against
    // the generated registration code. The processor never reaches the
    // published AAR (it is a test-only dependency, below).
    alias(libs.plugins.ksp)
    id("maven-publish")
    id("signing")
    // Dokka (#240): declared after AGP on purpose. With AGP's built-in Kotlin
    // the Dokka plugin must be applied after AGP, or the module is skipped
    // (Kotlin/dokka#4415).
    alias(libs.plugins.dokka)
}

// The composite-build coordinates (android/README.md, "Applying the processor
// in an app build"): an app that includeBuild's this android build can depend
// on the library as net.project-flora:slimbridge and Gradle substitutes these
// coordinates for the included project. The publication sets its own groupId
// below, so this does not change the published artifacts.
group = "net.project-flora"

android {
    namespace = "net.projectflora.slimbridge"
    compileSdk = 37

    // Publish only the release variant, with its sources and a javadoc jar
    // (AGP generates it from the KDoc with its built-in Dokka), as Maven
    // Central requires (android/README.md#publishing).
    publishing {
        singleVariant("release") {
            withSourcesJar()
            withJavadocJar()
        }
    }

    defaultConfig {
        minSdk = 29
        testInstrumentationRunner = "androidx.test.runner.AndroidJUnitRunner"
    }

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    sourceSets {
        getByName("androidTest") {
            // Serve the shared conformance runner (conformance/runner/) to the
            // WebView through WebViewAssetLoader, at
            // https://appassets.androidplatform.net/assets/. The runner's
            // index.html loads cases.js and runner.js by relative name, so all
            // three land side by side under the assets root. Declaring the
            // directory (rather than copying it in a task) lets the androidTest
            // asset merge pick it up with no extra wiring.
            assets.srcDir("../../conformance/runner")
            // The case files themselves, so the harness can read every case's
            // id and timeout (the shared-page deadline and the one-result-per-case
            // check) without the device reading the repository's file system.
            // They land under their area directories (event/, handshake/, …).
            assets.srcDir("../../conformance/cases")
        }
    }
}

kotlin {
    explicitApi()
    jvmToolchain(17)
    compilerOptions {
        jvmTarget.set(JvmTarget.JVM_17)
        // The oldest Kotlin that AGP 9 supports, so that apps on Kotlin 2.2
        // or later can use the library (android/README.md, "Toolchain").
        languageVersion.set(KotlinVersion.KOTLIN_2_2)
        apiVersion.set(KotlinVersion.KOTLIN_2_2)
    }
}

// Kover measures the coverage of the existing JVM unit tests (#188,
// docs/coverage.md). Build tooling only: the plugin attaches an agent to
// the test tasks and adds no dependency to the published artifacts. CI
// runs the debug variant's report task (:slimbridge:koverXmlReportDebug)
// in the same Gradle invocation as `build`, so the suite runs once and
// the report reuses its results. The XML file name is set explicitly so
// the Codecov upload points at a fixed path; the instrumented emulator
// tests are not measured (Kover does not support them; the decision is
// recorded in docs/coverage.md).
kover {
    reports {
        variant("debug") {
            xml {
                xmlFile = file("build/reports/kover/xml/report-debug.xml")
            }
        }
    }
}

dependencies {
    implementation(libs.androidx.webkit)

    testImplementation(libs.junit)

    // The annotation processor (#55) over the unit-test sources: the annotated
    // fixtures and their parity tests in src/test compile against the code the
    // processor generates. Test-only; the processor is never in the AAR.
    kspTest(project(":slimbridge-processor"))

    androidTestImplementation(libs.androidx.test.runner)
    androidTestImplementation(libs.androidx.test.ext.junit)
    androidTestImplementation(libs.androidx.webkit)
}

// Publishing to Maven Central (#39). The release variant is published as a
// signed AAR with its POM, Gradle module metadata, sources jar, and javadoc
// jar (android/README.md#publishing). Signing uses an in-memory PGP key when
// the environment provides one, so a local build without a key still produces
// the artifacts (unsigned); the release workflow always sets the key.
//
//   SLIMBRIDGE_SIGNING_KEY         the ASCII-armored private key
//   SLIMBRIDGE_SIGNING_KEY_ID      its key id (optional; the first key if unset)
//   SLIMBRIDGE_SIGNING_PASSWORD    its passphrase (empty if none)
val slimbridgeSigningKey = System.getenv("SLIMBRIDGE_SIGNING_KEY")?.takeIf { it.isNotEmpty() }

// Apache-2.0 Section 4(a): every published archive carries the license text
// (#241). The root LICENSE is the single source, packed under META-INF/ into
// the AAR, the sources jar, and the javadoc jar; the publish dry-run in
// ci-android.yml and the release workflow check each archive for it. AGP
// registers these tasks after this script runs, so they are matched lazily.
val rootLicense = rootProject.file("../LICENSE")
val licensedArchiveTasks = setOf("bundleReleaseAar", "sourceReleaseJar", "javaDocReleaseJar")
tasks.withType<AbstractArchiveTask>()
    .matching { it.name in licensedArchiveTasks }
    .configureEach {
        from(rootLicense) {
            into("META-INF")
        }
    }

afterEvaluate {
    publishing {
        publications {
            create<MavenPublication>("release") {
                from(components["release"])
                groupId = "net.project-flora"
                artifactId = "slimbridge"
                version = providers.gradleProperty("slimbridge.version").get()

                pom {
                    name.set("SlimBridge Android")
                    description.set(
                        "The SlimBridge Android adapter: a dependency-free bridge " +
                            "between WebView content and native code."
                    )
                    url.set("https://github.com/ProjectFlora/SlimBridge")
                    licenses {
                        license {
                            name.set("The Apache Software License, Version 2.0")
                            url.set("https://www.apache.org/licenses/LICENSE-2.0.txt")
                        }
                    }
                    developers {
                        developer {
                            id.set("projectflora")
                            name.set("Project Flora")
                        }
                    }
                    scm {
                        connection.set("scm:git:https://github.com/ProjectFlora/SlimBridge.git")
                        developerConnection.set("scm:git:git@github.com:ProjectFlora/SlimBridge.git")
                        url.set("https://github.com/ProjectFlora/SlimBridge")
                    }
                }
            }
        }

        repositories {
            // A local staging directory the release workflow zips and uploads to
            // Maven Central. It is never a remote repository here, so a plain
            // `./gradlew build` publishes nowhere. slimbridge-processor stages
            // into the same directory, so one deployment holds both (#308).
            maven {
                name = "staging"
                url = uri(rootProject.layout.buildDirectory.dir("staging-repo"))
            }
        }
    }

    if (slimbridgeSigningKey != null) {
        signing {
            useInMemoryPgpKeys(
                System.getenv("SLIMBRIDGE_SIGNING_KEY_ID")?.takeIf { it.isNotEmpty() },
                slimbridgeSigningKey,
                System.getenv("SLIMBRIDGE_SIGNING_PASSWORD") ?: ""
            )
            sign(publishing.publications.getByName("release"))
            isRequired = true
        }
    }
}

// Dokka (#240): the HTML API reference CI generates with
// :slimbridge:dokkaGeneratePublicationHtml into build/dokka/html and publishes
// on the docs site (docs/api-references.md). Build tooling only: the plugin
// adds no dependency to the AAR, and the javadoc jar Maven Central requires
// stays AGP's built-in Dokka output (the publishing block above).
//
// The documentation-coverage check (#239): reportUndocumented makes every
// public declaration without a KDoc a warning. The android CI job runs the
// task with SLIMBRIDGE_DOKKA_STRICT set, and failOnWarning then turns the
// warnings into a build failure. The docs-site build (docs.yml) runs the same
// task without the variable, so it keeps generating the reference.
dokka {
    dokkaSourceSets.configureEach {
        reportUndocumented.set(true)
    }
    dokkaPublications.html {
        moduleName.set("slimbridge")
        moduleVersion.set(providers.gradleProperty("slimbridge.version").get())
        failOnWarning.set(providers.environmentVariable("SLIMBRIDGE_DOKKA_STRICT").isPresent)
    }
}
