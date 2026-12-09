plugins {
    id("com.android.application")
    // The Flutter Gradle Plugin must be applied after the Android and Kotlin Gradle plugins.
    id("dev.flutter.flutter-gradle-plugin")
}

// Release signing: android/key.properties (git-ignored) -> releaseSigning.
// NB: `import` needed — bare `java.util...` resolves to the `java` project
// extension here, not the package.
import java.util.Properties

val keystorePropsFile = rootProject.file("key.properties")
val keystoreProps = Properties().apply {
    if (keystorePropsFile.exists()) keystorePropsFile.inputStream().use { load(it) }
}

android {
    signingConfigs {
        create("release") {
            if (keystorePropsFile.exists()) {
                // file() резолвится от модуля app/ — ключ лежит в корне android/
                storeFile = rootProject.file(keystoreProps.getProperty("storeFile"))
                storePassword = keystoreProps.getProperty("storePassword")
                keyAlias = keystoreProps.getProperty("keyAlias")
                keyPassword = keystoreProps.getProperty("keyPassword")
                // AOSP 12 / HarmonyOS 4.3 (Huawei): штатный установщик и
                // файловые менеджеры EMUI проверяют и v1 (JAR)-подпись тоже.
                // Без v1 установка «из файлов» может отказать как битой сборке.
                enableV1Signing = true
                enableV2Signing = true
                enableV3Signing = true
            }
        }
    }
    val releaseSigning = signingConfigs.getByName("release")

    namespace = "ru.mytolm.personalnotes"
    compileSdk = 36
    // deviation: NDK not installed on this machine (owner directive: do not
    // install SDK packages); no plugin here compiles native code, so the NDK
    // pin is dropped — AGP only needs it for externalNativeBuild.
    // ndkVersion = flutter.ndkVersion

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    defaultConfig {
        // TODO: Specify your own unique Application ID (https://developer.android.com/studio/build/application-id.html).
        applicationId = "ru.mytolm.personalnotes"
        minSdk = 24
        targetSdk = 35
        // релиз только под телефонные ABI: x86_64 из AAR-плагинов не нужен
        ndk {
            abiFilters += listOf("arm64-v8a", "armeabi-v7a")
        }
        // Uses the version code from pubspec.yaml. When using split APKs, 1000 * ABI_VERSION
        // is added automatically by Flutter. (https://developer.android.com/studio/build/configure-apk-splits#configure-APK-versions)
        // You can force using the value of versionCode by specifying the `-P force-version-code-ignoring-abi=true`
        // flag during build.
        versionCode = flutter.versionCode
        versionName = flutter.versionName
    }

    buildTypes {
        release {
            // Release signing from android/key.properties (git-ignored; falls
            // back to debug keys for dev machines without the keystore).
            signingConfig = if (keystorePropsFile.exists()) releaseSigning else signingConfigs.getByName("debug")
            // v1.9.9: JNI-обёртки sherpa/vosk читаются нативным кодом по
            // имени поля (GetFieldID) — без keep правил R8 переименовывает
            // decodingMethod и диктовка падает «Failed to get field ID ...»
            proguardFiles(
                getDefaultProguardFile("proguard-android-optimize.txt"),
                "proguard-rules.pro",
            )
        }
    }

    // x86_64 вырезается и на упаковке: AAR-плагины (sqlite3, datastore)
    // тащат чужие .so в обход abiFilters при мерже.
    packaging {
        jniLibs {
            excludes += setOf("lib/x86_64/*", "lib/x86/*")
        }
    }
}

dependencies {
    // v1.8.0 «Хранить локально»: запись экспорта в SAF-папку (DocumentFile)
    implementation("androidx.documentfile:documentfile:1.0.1")
    // v1.9.8: Vosk — резервная локальная STT-модель (Kaldi, офлайн)
    implementation("com.alphacephei:vosk-android:0.3.75")
}

kotlin {
    compilerOptions {
        jvmTarget = org.jetbrains.kotlin.gradle.dsl.JvmTarget.JVM_17
    }
}

flutter {
    source = "../.."
}
