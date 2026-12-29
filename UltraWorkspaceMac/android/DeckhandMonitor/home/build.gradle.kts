plugins {
    id("com.android.application")
}

// Deckhand Home: a HOME-category launcher for the CoreBar's 1424×280 screen that lists every installed app as a tile.
// Separate package from the eighteen page kiosks (app/), its own version.
android {
    namespace = "nl.denoronha.deckhand.home"
    compileSdk = 34

    defaultConfig {
        applicationId = "nl.denoronha.deckhand.home"
        minSdk = 29
        targetSdk = 34
        versionCode = 11
        versionName = "1.10"
    }

    buildFeatures {
        buildConfig = true
    }

    buildTypes {
        release {
            isMinifyEnabled = false
        }
    }

    // The vendor's SDK guide: Netty's meta files clash when packaged.
    packaging {
        resources.excludes += setOf("META-INF/INDEX.LIST", "META-INF/io.netty.versions.properties")
    }

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }
}

// The bar's plugin channel (launcher 1.0.10): knob and key events for the Deckhand app in front, and the live cards
// (PluginService). The SDK and what its guide says it needs.
dependencies {
    implementation("com.github.Qinkunex:ultrabarx-integration-sdk:1.1.1")
    implementation("com.squareup.okhttp3:okhttp:4.12.0")
    implementation("io.netty:netty-all:4.1.94.Final")
    implementation("com.fasterxml.jackson.core:jackson-databind:2.15.2")
    implementation("org.slf4j:slf4j-simple:2.0.7")
}
