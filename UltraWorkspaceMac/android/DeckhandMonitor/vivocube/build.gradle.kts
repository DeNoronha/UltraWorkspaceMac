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
        versionCode = 6
        versionName = "1.5"
    }

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }

    sourceSets.named("main") {
        assets.directories.add("../../../site/assets/img/icons/licenses/home-assistant")
    }
}

dependencies {
    implementation("com.squareup.okhttp3:okhttp:4.12.0")
    testImplementation("junit:junit:4.13.2")
}
