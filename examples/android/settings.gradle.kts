// The example's own Gradle build, separate from the adapter's build root in
// android/ (android/README.md, "Project layout"). It includes the adapter
// through a composite build, so the example always builds the current sources
// in this repository, like the Apple example links the Swift package (see
// examples/android/README.md).

pluginManagement {
    repositories {
        google()
        mavenCentral()
        gradlePluginPortal()
    }
}

dependencyResolutionManagement {
    repositoriesMode.set(RepositoriesMode.FAIL_ON_PROJECT_REPOS)
    repositories {
        google()
        mavenCentral()
    }
}

rootProject.name = "slimbridge-android-example"
include(":app")

// The net.project-flora:slimbridge dependency resolves to the library project
// in ../../android instead of the published artifact, so the example builds
// against the local sources while they are under development.
includeBuild("../../android") {
    dependencySubstitution {
        substitute(module("net.project-flora:slimbridge")).using(project(":slimbridge"))
    }
}
