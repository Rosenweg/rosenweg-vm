plugins {
    id("com.android.application")
    // The Flutter Gradle Plugin must be applied after the Android and Kotlin Gradle plugins.
    id("dev.flutter.flutter-gradle-plugin")
}

android {
    namespace = "ch.rosenweg4303.vm"
    // 37.2 statt flutter.compileSdkVersion (36): rosenweg_basis 0.19 (commons cloud ab 0.17.0) zieht androidx core 1.19 / Compose 1.13, die mindestens 37.1 verlangen
    compileSdk {
        version = release(37) {
            minorApiLevel = 2
        }
    }
    ndkVersion = flutter.ndkVersion

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_25
        targetCompatibility = JavaVersion.VERSION_25
        // rosenweg_basis ab 0.8: flutter_local_notifications (Benachrichtigung) braucht es
        isCoreLibraryDesugaringEnabled = true
    }

    defaultConfig {
        applicationId = "ch.rosenweg4303.vm"
        // You can update the following values to match your application needs.
        // For more information, see: https://flutter.dev/to/review-gradle-config.
        // rosenweg_basis: Anmeldung ueber commons-rosenweg (Anmeldeschirm mit Karte), verlangt 26
        minSdk = 26
        targetSdk = flutter.targetSdkVersion
        // Uses the version code from pubspec.yaml. When using split APKs, 1000 * ABI_VERSION
        // is added automatically by Flutter. (https://developer.android.com/studio/build/configure-apk-splits#configure-APK-versions)
        // You can force using the value of versionCode by specifying the `-P force-version-code-ignoring-abi=true`
        // flag during build.
        versionCode = flutter.versionCode
        versionName = flutter.versionName
        // Nur die ABIs, fuer die es den nativen Stapel gibt (native/spice-stapel);
        // flutter build apk braucht dazu --target-platform android-arm64,android-x64,android-arm:
        // Telefone (arm64, aeltere armeabi-v7a) und der Emulator (x86_64).
        ndk {
            abiFilters += listOf("arm64-v8a", "x86_64", "armeabi-v7a")
        }
    }

    // librwspice.so, libspiceglib.so, librwtunnel.so je ABI; zusammengestellt
    // von android/native-sammeln.sh (lokal) bzw. dem Workflow android.yml.
    sourceSets["main"].jniLibs.srcDir("${rootDir}/../build/android-jniLibs")
    // Plugins bringen teils x86 mit; ohne Flutter und rwspice dafuer wuerde ein
    // 32-Bit-x86-Geraet die App installieren und abstuerzen. armeabi-v7a hat den
    // ganzen Stapel (Workflow-Matrix) und bleibt drin.
    packaging {
        jniLibs {
            excludes += listOf("lib/x86/**")
        }
    }

    // Rosenweg-Signierschluessel nur ueber Umgebungsvariablen (CI-Secrets,
    // siehe .github/workflows/android.yml; lokal aus keystore.properties
    // gesetzt). Ohne sie: Debug-Signatur, damit `flutter run --release` und
    // der CI-Bau ohne Schluessel gehen. Wie rosenweg-salz.
    val signierDatei = providers.environmentVariable("SIGNING_STORE_FILE").orNull
    signingConfigs {
        if (signierDatei != null) {
            create("rosenweg") {
                storeFile = file(signierDatei)
                storePassword = providers.environmentVariable("SIGNING_STORE_PASSWORD").get()
                keyAlias = providers.environmentVariable("SIGNING_KEY_ALIAS").get()
                keyPassword = providers.environmentVariable("SIGNING_KEY_PASSWORD").get()
            }
        }
    }

    buildTypes {
        release {
            signingConfig = signingConfigs.getByName(if (signierDatei != null) "rosenweg" else "debug")
        }
    }
}

kotlin {
    compilerOptions {
        jvmTarget = org.jetbrains.kotlin.gradle.dsl.JvmTarget.JVM_25
    }
}

flutter {
    source = "../.."
}

dependencies {
    // Benachrichtigung (flutter_local_notifications) ueber rosenweg_basis
    coreLibraryDesugaring("com.android.tools:desugar_jdk_libs:2.1.4")
}
