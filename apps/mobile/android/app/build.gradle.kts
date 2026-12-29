import java.util.Properties

plugins {
    id("com.android.application")
    // The Flutter Gradle Plugin must be applied after the Android and Kotlin Gradle plugins.
    id("dev.flutter.flutter-gradle-plugin")
}

val releaseSigning = Properties()
val releaseSigningFile = rootProject.file("key.properties")
if (releaseSigningFile.isFile) {
    releaseSigningFile.inputStream().use(releaseSigning::load)
}

fun signingValue(property: String, environment: String): String? =
    System.getenv(environment)?.trim()?.takeIf(String::isNotEmpty)
        ?: releaseSigning.getProperty(property)?.trim()?.takeIf(String::isNotEmpty)

val releaseStoreFile = signingValue("storeFile", "DSH_ANDROID_KEYSTORE")
val releaseStorePassword = signingValue("storePassword", "DSH_ANDROID_STORE_PASSWORD")
val releaseKeyAlias = signingValue("keyAlias", "DSH_ANDROID_KEY_ALIAS")
val releaseKeyPassword = signingValue("keyPassword", "DSH_ANDROID_KEY_PASSWORD")
val releaseSigningValues = listOf(releaseStoreFile, releaseStorePassword, releaseKeyAlias, releaseKeyPassword)
val releaseSigningReady = releaseSigningValues.all { it != null }
if (!releaseSigningReady && releaseSigningValues.any { it != null }) {
    throw GradleException("Android release signing is incomplete; provide all four DSH_ANDROID_* values or all key.properties fields")
}

android {
    namespace = "com.dshremote.dsh_remote"
    compileSdk = flutter.compileSdkVersion

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    defaultConfig {
        applicationId = "com.dshremote.dsh_remote"
        // You can update the following values to match your application needs.
        // For more information, see: https://flutter.dev/to/review-gradle-config.
        minSdk = 24
        targetSdk = flutter.targetSdkVersion
        versionCode = flutter.versionCode
        versionName = flutter.versionName
    }

    signingConfigs {
        if (releaseSigningReady) {
            create("release") {
                storeFile = rootProject.file(releaseStoreFile!!)
                storePassword = releaseStorePassword
                keyAlias = releaseKeyAlias
                keyPassword = releaseKeyPassword
            }
        }
    }

    buildTypes {
        release {
            // 未提供发行凭据时保持 unsigned；绝不把 debug 证书冒充正式签名。
            if (releaseSigningReady) signingConfig = signingConfigs.getByName("release")
        }
    }
}

kotlin {
    compilerOptions {
        jvmTarget = org.jetbrains.kotlin.gradle.dsl.JvmTarget.JVM_17
    }
}

flutter {
    source = "../.."
}
