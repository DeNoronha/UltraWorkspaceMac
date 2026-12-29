plugins {
    id("com.android.application")
}

android {
    namespace = "nl.denoronha.deckhand.vivocube"
    compileSdk = 34

    defaultConfig {
        applicationId = "nl.denoronha.deckhand.vivocube"
        minSdk = 29
        targetSdk = 34
        versionCode = 1
        versionName = "1.0"
    }

    packaging {
        resources.excludes += setOf("META-INF/INDEX.LIST", "META-INF/io.netty.versions.properties")
    }

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }
}

dependencies {
    implementation("com.github.Qinkunex:ultrabarx-integration-sdk:1.1.1")
    implementation("com.squareup.okhttp3:okhttp:4.12.0")
    implementation("io.netty:netty-all:4.1.94.Final")
    implementation("com.fasterxml.jackson.core:jackson-databind:2.15.2")
    implementation("org.slf4j:slf4j-simple:2.0.7")
}
