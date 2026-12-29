group = "com.fluttermeshnetwork.flutter_mesh_network"
version = "1.0-SNAPSHOT"

buildscript {
    val kotlinVersion = "2.2.20"
    repositories {
        google()
        mavenCentral()
    }

    dependencies {
        classpath("com.android.tools.build:gradle:8.11.1")
        classpath("org.jetbrains.kotlin:kotlin-gradle-plugin:$kotlinVersion")
    }
}

allprojects {
    repositories {
        google()
        mavenCentral()
    }
}

plugins {
    id("com.android.library")
}

// Who compiles the Kotlin sources depends on the app. Android Gradle Plugin 9
// does it itself ("built-in Kotlin") unless the app switched that off; before
// 9 the Kotlin Gradle plugin does, applied here. Declaring it in the plugins
// block instead would make Flutter 3.44+ warn about this plugin in every app.
val agpMajor = com.android.Version.ANDROID_GRADLE_PLUGIN_VERSION.substringBefore('.').toInt()
val builtInKotlin = agpMajor >= 9 &&
    (providers.gradleProperty("android.builtInKotlin").orNull?.toBoolean() ?: true)
if (!builtInKotlin) {
    apply(plugin = "org.jetbrains.kotlin.android")
}

// Set on the compile tasks: the one form that every setup above understands,
// from Kotlin 1.8 on.
tasks.withType<org.jetbrains.kotlin.gradle.tasks.KotlinJvmCompile>().configureEach {
    compilerOptions {
        jvmTarget.set(org.jetbrains.kotlin.gradle.dsl.JvmTarget.JVM_17)
    }
}

// What the app's Flutter builds with, so that no app has to raise its own
// settings for this plugin. Read by name: the extension's class differs
// between Flutter versions. Absent when the plugin is built outside an app.
fun flutterDefault(name: String): Any? = extensions.findByName("flutter")?.let { flutter ->
    runCatching { flutter.withGroovyBuilder { getProperty(name) } }.getOrNull()
}

android {
    namespace = "com.fluttermeshnetwork.flutter_mesh_network"

    compileSdk = flutterDefault("compileSdkVersion") as? Int ?: 36
    (flutterDefault("ndkVersion") as? String)?.let { ndkVersion = it }

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    sourceSets {
        getByName("main") {
            java.srcDirs("src/main/kotlin")
        }
    }

    defaultConfig {
        minSdk = 26
    }
}
