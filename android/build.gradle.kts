import org.jetbrains.kotlin.gradle.dsl.JvmTarget
import org.gradle.api.specs.Spec

plugins {
    id("com.android.library")
    id("org.jetbrains.kotlin.android")
}

group = "com.BNeoTech.app_info_builder"
version = "1.0-SNAPSHOT"

allprojects {
    repositories {
        google()
        mavenCentral()
    }
}

android {
    namespace = "com.BNeoTech.app_info_builder"
    compileSdk = 34

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    sourceSets {
        getByName("main").java.srcDirs("src/main/kotlin")
    }

    defaultConfig {
        minSdk = 21
    }
}

kotlin {
    compilerOptions {
        jvmTarget.set(JvmTarget.JVM_17)
    }
}

class AppInfoGeneratorPlugin : Plugin<Project> {

    private fun findFlutterProject(rootProject: Project): Project? {
        for (entry in rootProject.allprojects) {
            for (plugin in entry.plugins) {
                if (plugin.javaClass.name == "com.flutter.gradle.FlutterPlugin") {
                    return entry
                }
            }
        }
        return null
    }

    private fun runDartGenerate(userProjectDir: File, extraArgs: List<String>) {
        val cmd = mutableListOf("dart", "run", "app_info_builder:generate")
        cmd.addAll(extraArgs)

        val pb = ProcessBuilder(cmd)
        pb.directory(userProjectDir)
        pb.redirectErrorStream(true)

        val proc = pb.start()
        val output = proc.inputStream.bufferedReader().use { it.readText() }
        val exitCode = proc.waitFor()

        if (output.isNotBlank()) {
            output.trim().lines().forEach { line ->
                println("[app_info_builder] $line")
            }
        }

        if (exitCode != 0) {
            throw GradleException(
                "app_info_builder generate failed with exit code $exitCode"
            )
        }
    }

    @Suppress("UNCHECKED_CAST")
    private fun resolveVariantArgs(flutterProject: Project, variantSuffix: String): List<String> {
        val args = mutableListOf<String>()
        val androidExt = flutterProject.extensions.findByName("android") ?: return args

        val variantsObj = runCatching {
            androidExt.javaClass.getMethod("getApplicationVariants").invoke(androidExt)
        }.getOrNull() as? Iterable<*> ?: return args

        val targetVariant = variantsObj.firstOrNull { v ->
            val name = runCatching { v?.javaClass?.getMethod("getName")?.invoke(v) as? String }.getOrNull()
            name != null && name.equals(variantSuffix, ignoreCase = true)
        } ?: return args

        val flavorName = runCatching {
            targetVariant.javaClass.getMethod("getFlavorName").invoke(targetVariant) as? String
        }.getOrNull()?.takeIf { it.isNotBlank() }

        val appId = runCatching {
            targetVariant.javaClass.getMethod("getApplicationId").invoke(targetVariant) as? String
        }.getOrNull()?.takeIf { it.isNotBlank() }

        val versionName = runCatching {
            targetVariant.javaClass.getMethod("getVersionName").invoke(targetVariant) as? String
        }.getOrNull()?.takeIf { it.isNotBlank() }

        val versionCode = runCatching {
            targetVariant.javaClass.getMethod("getVersionCode").invoke(targetVariant)?.toString()
        }.getOrNull()?.takeIf { it.isNotBlank() }

        val placeholders = mutableMapOf<String, String>()
        val mergedFlavor = runCatching {
            targetVariant.javaClass.getMethod("getMergedFlavor").invoke(targetVariant)
        }.getOrNull()
        if (mergedFlavor != null) {
            val mp = runCatching {
                mergedFlavor.javaClass.getMethod("getManifestPlaceholders").invoke(mergedFlavor) as? Map<*, *>
            }.getOrNull()
            mp?.forEach { (k, v) -> if (k != null && v != null) placeholders[k.toString()] = v.toString() }
        }
        val buildType = runCatching {
            targetVariant.javaClass.getMethod("getBuildType").invoke(targetVariant)
        }.getOrNull()
        if (buildType != null) {
            val mp = runCatching {
                buildType.javaClass.getMethod("getManifestPlaceholders").invoke(buildType) as? Map<*, *>
            }.getOrNull()
            mp?.forEach { (k, v) -> if (k != null && v != null) placeholders[k.toString()] = v.toString() }
        }

        // Resolve android:label from flavor-specific or main AndroidManifest.xml using placeholders
        val manifestFile = listOfNotNull(
            flavorName?.let { flutterProject.file("src/$it/AndroidManifest.xml") },
            flutterProject.file("src/main/AndroidManifest.xml"),
        ).firstOrNull { it.exists() }

        val resolvedAppName = manifestFile?.let { file ->
            val match = Regex("""android:label\s*=\s*"([^"]*)"""").find(file.readText())
            val rawLabel = match?.groupValues?.getOrNull(1)
            rawLabel?.let { label ->
                Regex("""\$\{([A-Za-z0-9_.-]+)\}""").replace(label) { m ->
                    placeholders[m.groupValues[1]] ?: m.value
                }
            }
        }?.takeIf { it.isNotBlank() && !it.contains("\${") }

        if (flavorName != null) {
            args.addAll(listOf("--flavor", flavorName))
        }
        if (resolvedAppName != null) {
            args.addAll(listOf("--app-name", resolvedAppName))
        }
        if (appId != null) {
            args.addAll(listOf("--package-name", appId))
        }
        if (versionName != null) {
            args.addAll(listOf("--version", versionName))
        }
        if (versionCode != null) {
            args.addAll(listOf("--build-number", versionCode))
        }

        return args
    }

    override fun apply(hostProject: Project) {
        val rootProj = hostProject.rootProject
        val flutterProject = findFlutterProject(rootProj)
        if (flutterProject == null) {
            println("[app_info_builder] FlutterPlugin not found; auto-generate disabled.")
            return
        }

        val androidRootDir = rootProj.projectDir
        val userProjectDir = androidRootDir.parentFile
            ?: throw GradleException("Root project not found from: " + androidRootDir.absolutePath)

        // Default task for manual invocation: ./gradlew :app:generateAppInfo
        val existing = flutterProject.tasks.findByName("generateAppInfo")
        if (existing == null) {
            flutterProject.tasks.register(
                "generateAppInfo",
                object : Action<Task> {
                    override fun execute(t: Task) {
                        t.group = "flutter"
                        t.description =
                            "Generate lib/generated/app_info.dart (compile-time constants)."
                        t.doLast(object : Action<Task> {
                            override fun execute(task: Task) {
                                runDartGenerate(userProjectDir, emptyList())
                            }
                        })
                    }
                },
            )
        }

        val hookAction: Action<Task> = object : Action<Task> {
            override fun execute(t: Task) {
                if (t.name.startsWith("compileFlutterBuild")) {
                    val variantSuffix = t.name.removePrefix("compileFlutterBuild")
                    val variantTaskName = "generateAppInfo$variantSuffix"
                    val variantTask = flutterProject.tasks.findByName(variantTaskName)
                        ?: flutterProject.tasks.register(
                            variantTaskName,
                            object : Action<Task> {
                                override fun execute(vt: Task) {
                                    vt.group = "flutter"
                                    vt.description =
                                        "Generate lib/generated/app_info.dart for $variantSuffix."
                                    vt.outputs.upToDateWhen(object : Spec<Task> {
                                        override fun isSatisfiedBy(element: Task): Boolean = false
                                    })
                                    vt.doLast(object : Action<Task> {
                                        override fun execute(task: Task) {
                                            val extraArgs = resolveVariantArgs(flutterProject, variantSuffix)
                                            runDartGenerate(userProjectDir, extraArgs)
                                        }
                                    })
                                }
                            },
                        ).get()

                    t.dependsOn(variantTask)
                }
            }
        }

        flutterProject.tasks.configureEach(hookAction)
    }
}

apply<AppInfoGeneratorPlugin>()
