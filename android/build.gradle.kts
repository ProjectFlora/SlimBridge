import java.net.URLClassLoader

plugins {
    alias(libs.plugins.android.library) apply false
}

/**
 * Writes the public API listing of a module, or checks the committed one
 * (docs/public-api.md). The listing is the JVM ABI: Kotlin `internal`
 * declarations, which are public in the bytecode, are left out.
 *
 * It runs the Kotlin ABI tool on the compiled classes. The Kotlin Gradle
 * plugin's own abiValidation tasks do not exist for a library module with
 * AGP's built-in Kotlin (#58). The tool is loaded in its own class loader: it
 * brings the Kotlin compiler, which must not join the build's classpath.
 */
abstract class ApiListingTask : DefaultTask() {
    @get:InputFiles
    @get:PathSensitive(PathSensitivity.RELATIVE)
    abstract val classes: ConfigurableFileCollection

    @get:Classpath
    abstract val tool: ConfigurableFileCollection

    @get:Internal
    abstract val listing: RegularFileProperty

    /** `true` writes the listing; `false` fails when it differs. */
    @get:Internal
    abstract val update: Property<Boolean>

    @TaskAction
    fun run() {
        val classFiles = classes.asFileTree.files.filter { it.extension == "class" }.sorted()
        if (classFiles.isEmpty()) throw GradleException("No class files to list the API of")
        val current = dump(classFiles).replace("\r\n", "\n").trimEnd() + "\n"
        val file = listing.get().asFile
        if (update.get()) {
            file.parentFile.mkdirs()
            file.writeText(current)
            return
        }
        val committed = if (file.exists()) file.readText().replace("\r\n", "\n") else ""
        if (committed == current) return
        val before = committed.lines()
        val after = current.lines()
        val changes = (before - after.toSet()).map { "- ${it.trim()}" } + (after - before.toSet()).map { "+ ${it.trim()}" }
        throw GradleException(
            "The public API differs from ${file.name}:\n${changes.joinToString("\n")}\n" +
                "If the change is intended, run ./gradlew updateApiListing and commit the file (docs/public-api.md).",
        )
    }

    private fun dump(classFiles: List<File>): String {
        val urls = tool.files.map { it.toURI().toURL() }.toTypedArray()
        return URLClassLoader(urls, ClassLoader.getPlatformClassLoader()).use { loader ->
            val api = "org.jetbrains.kotlin.abi.tools.api"
            val filters = loader.loadClass("$api.AbiFilters")
            val none = emptySet<String>()
            val noFilters = filters.constructors.single { it.parameterCount == 4 }.newInstance(none, none, none, none)
            val factory = loader.loadClass("org.jetbrains.kotlin.abi.tools.AbiToolsFactory").getConstructor().newInstance()
            val tools = loader.loadClass("$api.AbiToolsFactory").getMethod("get").invoke(factory)
            val v2 = loader.loadClass("$api.AbiToolsInterface").getMethod("getV2").invoke(tools)
            val text = StringBuilder()
            loader.loadClass("$api.v2.AbiToolsV2")
                .getMethod("printJvmDump", Appendable::class.java, Iterable::class.java, filters)
                .invoke(v2, text, classFiles, noFilters)
            text.toString()
        }
    }
}

// The published modules, and the task that compiles the classes each one publishes.
mapOf(
    ":slimbridge" to "compileReleaseKotlin",
    ":slimbridge-processor" to "compileKotlin",
).forEach { (path, compileTask) ->
    project(path) {
        val abiTools = configurations.create("abiTools") {
            isCanBeConsumed = false
        }
        dependencies.add(abiTools.name, rootProject.libs.kotlin.abi.tools)
        // AGP registers its compile tasks late, so the task is matched lazily.
        val compiledClasses = files(tasks.withType<org.jetbrains.kotlin.gradle.tasks.KotlinCompile>()
            .matching { it.name == compileTask }
            .let { matching -> provider { matching.map { it.destinationDirectory } } })
        fun register(taskName: String, updates: Boolean, about: String) =
            tasks.register<ApiListingTask>(taskName) {
                group = "verification"
                description = about
                dependsOn(tasks.matching { it.name == compileTask })
                classes.from(compiledClasses)
                tool.from(abiTools)
                listing = layout.projectDirectory.file("api/${project.name}.api")
                update = updates
            }
        register("updateApiListing", true, "Writes the public API listing (docs/public-api.md).")
        val checkApi = register("checkApiListing", false, "Checks the public API against the committed listing.")
        tasks.matching { it.name == "check" }.configureEach { dependsOn(checkApi) }
    }
}
