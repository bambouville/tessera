plugins {
    alias(libs.plugins.kotlin.jvm)
}

kotlin {
    jvmToolchain(17)
}

sourceSets {
    main {
        kotlin.srcDir("../../KotlinConformance/src/main/kotlin")
    }
}

val checkProtocolVectors = tasks.register<JavaExec>("checkProtocolVectors") {
    group = "verification"
    description = "Runs the independent Kotlin consumer against ProtocolVectors"
    inputs.file(rootProject.projectDir.resolve("../ProtocolVectors/agent-block/v1/shell-command.json"))
    classpath = sourceSets.main.get().runtimeClasspath
    mainClass = "tessera.conformance.MainKt"
    args(rootProject.projectDir.resolve("../ProtocolVectors").absolutePath)
}

tasks.named("check") {
    dependsOn(checkProtocolVectors)
}

// Shared Swift agent vectors are exercised through JNI, so parser behavior is
// checked against the same bytes rather than reimplemented in KotlinConformance.
val checkSSHAgentVectors = tasks.register("checkSSHAgentVectors") {
    group = "verification"
    dependsOn(":core-bridge:testDebugUnitTest")
}
tasks.named("check") { dependsOn(checkSSHAgentVectors) }
