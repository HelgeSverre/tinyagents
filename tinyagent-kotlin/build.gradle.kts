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
    // Step 1: coroutines + Channel drive the input/render loops.
    implementation("org.jetbrains.kotlinx:kotlinx-coroutines-core:1.8.1")

    // Step 2: provider client. Ktor CIO (pure Kotlin, no native deps, good
    // GraalVM story) + kotlinx.serialization for @Serializable request body.
    // Step 3 layers SSE streaming over the same CIO engine using
    // `HttpStatement.execute { }` + `ByteReadChannel.readUTF8Line` — no SSE
    // plugin needed; the Anthropic SSE framing is trivial to parse by hand
    // (4 line types, blank-line separator) and staying close to the bytes
    // keeps cancellation semantics obvious.
    implementation("io.ktor:ktor-client-core:3.3.0")
    implementation("io.ktor:ktor-client-cio:3.3.0")
    implementation("org.jetbrains.kotlinx:kotlinx-serialization-json:1.7.3")

    // Silence Ktor's SLF4J warnings on stderr so the `--stream-prompt`
    // `[usage]` line is the only thing there on success.
    implementation("org.slf4j:slf4j-nop:2.0.16")
}

kotlin {
    jvmToolchain(21)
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
