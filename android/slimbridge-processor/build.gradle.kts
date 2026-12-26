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

kotlin {
    jvmToolchain(17)
    compilerOptions {
        jvmTarget.set(JvmTarget.JVM_17)
    }
}

dependencies {
    implementation(libs.symbol.processing.api)

    testImplementation(libs.junit)
}