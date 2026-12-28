// The SlimBridge annotation processor (#55): a KSP symbol processor that
// turns @SlimBridgeModule/@SlimBridgeMethod/@SlimBridgeEvent declarations
// into registration code and a method definition file
// (spec/method-definitions.md). A build-time tool, never linked into the
// slimbridge AAR or an app's runtime.
import org.jetbrains.kotlin.gradle.dsl.JvmTarget

plugins {
    // The Kotlin JVM plugin is already on the build classpath: AGP 9's
    // built-in Kotlin support and the KSP plugin both bring in this Kotlin
    // Gradle plugin (2.2.10 with AGP 9.5.3). Applying it by id without a
    // version binds to that; asking for a version here fails with "already
    // on the classpath with an unknown version". The processor therefore
    // always builds with the same Kotlin as the rest of the android build.
    id("org.jetbrains.kotlin.jvm")
    id("maven-publish")
    id("signing")
}

// The composite-build coordinates (android/README.md, "Applying the
// processor in an app build"): an app that includeBuild's this android build
// depends on the processor as net.project-flora:slimbridge-processor, and
// Gradle substitutes these coordinates for the included project. The
// publication below uses the same ones.
group = "net.project-flora"
version = providers.gradleProperty("slimbridge.version").get()

kotlin {
    jvmToolchain(17)
    compilerOptions {
        jvmTarget.set(JvmTarget.JVM_17)
    }
}

dependencies {
    implementation(libs.symbol.processing.api)

    testImplementation(libs.junit)
    testImplementation(libs.kctfork.core)
    testImplementation(libs.kctfork.ksp)
}

// kctfork 0.11.1 annotates its compilation API (KotlinCompilation and its
// KSP extensions) with the Kotlin compiler's ExperimentalCompilerApi; the
// tests that drive it opt in. Scoped to the test compilation: the processor
// itself never touches kctfork.
tasks.named("compileTestKotlin", org.jetbrains.kotlin.gradle.tasks.KotlinCompile::class.java) {
    compilerOptions {
        optIn.add("org.jetbrains.kotlin.compiler.plugin.ExperimentalCompilerApi")
    }
}

// Align the KSP test runtime with the build's KSP version: kctfork 0.11.1
// bundles KSP 2.3.2, while the processor compiles against symbol-processing-api
// 2.3.16. Gradle's conflict resolution already picks the higher 2.3.16 for
// symbol-processing-api; this forces the rest of the KSP artifacts
// (symbol-processing, -common-deps, -aa-embeddable) onto the same version.
// If the 2.3.16 Analysis API does not run against kctfork's Kotlin 2.2.21
// compiler, drop this block and keep the test runtime on kctfork's 2.3.2
// (recording the difference in the plan and the PR).
configurations.matching { it.name.startsWith("test") && it.isCanBeResolved }.configureEach {
    resolutionStrategy.eachDependency {
        if (requested.group == "com.google.devtools.ksp") {
            useVersion(libs.versions.ksp.get())
        }
    }
}

// Publishing to Maven Central (#308), with every release of the library and
// in the same deployment (android/README.md#publishing). Maven Central
// requires a javadoc jar; the module is no API that apps call, so its jar
// holds only the manifest and the LICENSE.
java {
    withSourcesJar()
    withJavadocJar()
}

// Apache-2.0 Section 4(a): every published archive carries the root LICENSE
// under META-INF/, as in slimbridge/build.gradle.kts (#241).
val rootLicense = rootProject.file("../LICENSE")
tasks.withType<Jar>().configureEach {
    from(rootLicense) {
        into("META-INF")
    }
}

publishing {
    publications {
        create<MavenPublication>("release") {
            from(components["java"])
            artifactId = "slimbridge-processor"

            pom {
                name.set("SlimBridge Android annotation processor")
                description.set(
                    "The KSP processor that generates SlimBridge registration code " +
                        "and method definitions from annotated Kotlin declarations."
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
        // The library's staging directory: the release workflow uploads both
        // artifacts as one deployment.
        maven {
            name = "staging"
            url = uri(rootProject.layout.buildDirectory.dir("staging-repo"))
        }
    }
}

// The same signing variables as slimbridge/build.gradle.kts, which documents
// them. Without a key, a local build stages unsigned artifacts.
val slimbridgeSigningKey = System.getenv("SLIMBRIDGE_SIGNING_KEY")?.takeIf { it.isNotEmpty() }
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
