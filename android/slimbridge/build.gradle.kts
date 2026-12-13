import org.jetbrains.kotlin.gradle.dsl.JvmTarget
import org.jetbrains.kotlin.gradle.dsl.KotlinVersion

plugins {
    alias(libs.plugins.android.library)
}

android {
    namespace = "net.projectflora.slimbridge"
    compileSdk = 37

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

dependencies {
    implementation(libs.androidx.webkit)

    testImplementation(libs.junit)

    androidTestImplementation(libs.androidx.test.runner)
    androidTestImplementation(libs.androidx.test.ext.junit)
    androidTestImplementation(libs.androidx.webkit)
}
