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
}

// The composite-build coordinates (android/README.md, "Applying the
// processor in an app build"): an app that includeBuild's this android build
// depends on the processor as net.project-flora:slimbridge-processor, and
// Gradle substitutes these coordinates for the included project.
group = "net.project-flora"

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