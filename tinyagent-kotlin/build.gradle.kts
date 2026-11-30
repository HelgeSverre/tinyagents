plugins {
    kotlin("jvm") version "2.1.21"
    kotlin("plugin.serialization") version "2.1.21"
    application
}

// Empty version so the assembled jar is `build/libs/tinyagent-kotlin.jar`.
version = ""

repositories {
    mavenCentral()
}

dependencies {
    // Structured concurrency: one Job per turn, cancelled from the SIGINT handler.
    implementation("org.jetbrains.kotlinx:kotlinx-coroutines-core:1.8.1")

    // Both wire formats are hand-rolled over Ktor CIO (pure Kotlin, no native
    // deps) with one SSE line reader; JSON is kotlinx.serialization's tree API.
    implementation("io.ktor:ktor-client-core:3.3.0")
    implementation("io.ktor:ktor-client-cio:3.3.0")
    implementation("org.jetbrains.kotlinx:kotlinx-serialization-json:1.7.3")

    // Silence Ktor's SLF4J warnings on stderr.
    implementation("org.slf4j:slf4j-nop:2.0.16")
}

kotlin {
    jvmToolchain(21)
}

// SPEC §Prompt templates: prompts/*.md are compiled into the binary. Each file
// becomes a `const val` on a generated `EmbeddedPrompts` object, so there is
// no runtime resource lookup (and nothing for native-image to configure).
val generatePrompts by tasks.registering {
    val src = layout.projectDirectory.dir("prompts")
    val out = layout.buildDirectory.dir("generated/prompts")
    inputs.dir(src)
    outputs.dir(out)
    doLast {
        val body = src.asFile.listFiles { f -> f.extension == "md" }!!.sortedBy { it.name }.joinToString("") { f ->
            val literal = f.readText()
                .replace("\\", "\\\\")
                .replace("\"", "\\\"")
                .replace("$", "\\$")
                .replace("\n", "\\n")
            "    const val ${f.nameWithoutExtension.uppercase()} = \"$literal\"\n"
        }
        val dir = out.get().asFile.apply { mkdirs() }
        dir.resolve("EmbeddedPrompts.kt").writeText(
            "// Generated from prompts/*.md by the generatePrompts task. Do not edit.\n\nobject EmbeddedPrompts {\n$body}\n"
        )
    }
}

kotlin.sourceSets.main {
    kotlin.srcDir(generatePrompts)
}

application {
    mainClass.set("MainKt")
}

// Make the assembled jar runnable directly with `java -jar`.
tasks.jar {
    manifest {
        attributes["Main-Class"] = "MainKt"
    }
    // Bundle runtime deps into the jar so `java -jar` works without a separate classpath.
    from({
        configurations.runtimeClasspath.get().map { if (it.isDirectory) it else zipTree(it) }
    }) {
        exclude("META-INF/*.SF", "META-INF/*.DSA", "META-INF/*.RSA")
    }
    duplicatesStrategy = DuplicatesStrategy.EXCLUDE
}
