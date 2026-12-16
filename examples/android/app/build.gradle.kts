plugins {
    alias(libs.plugins.android.application)
}

android {
    namespace = "net.projectflora.slimbridge.example"
    compileSdk = 37

    defaultConfig {
        applicationId = "net.projectflora.slimbridge.example"
        minSdk = 29
        targetSdk = 37
        versionCode = 1
        versionName = "0.1.0"
    }

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }
}

kotlin {
    jvmToolchain(17)
}

dependencies {
    // Replaced with the library project in ../../android by the composite
    // build (settings.gradle.kts), so this always builds the current sources.
    implementation("net.project-flora:slimbridge")
    // WebViewAssetLoader serves the demo page from the app's assets. The
    // library itself does not depend on it (implementation, not api).
    implementation(libs.androidx.webkit)
}
