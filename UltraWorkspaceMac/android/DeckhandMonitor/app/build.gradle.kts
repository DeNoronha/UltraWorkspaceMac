plugins {
    id("com.android.application")
}

android {
    namespace = "nl.denoronha.deckhand.monitor"
    compileSdk = 34

    defaultConfig {
        minSdk = 29
        targetSdk = 34
        versionCode = 20
        versionName = "2.9"
    }

    buildFeatures {
        buildConfig = true
        resValues = true
    }

    // The page scripts are the Mac app's own (Sources/UltraWorkspaceApp/Resources/pages): one source for the pages
    // Deckhand serves and the pages the on-bar apps carry. Packaged as assets: shell.html, <page>.js.
    sourceSets {
        getByName("main") {
            assets.srcDir("../../../Sources/UltraWorkspaceApp/Resources/pages")
        }
    }

    // One card per page on the CoreBar launcher: each flavor is its own package.
    flavorDimensions += "page"
    productFlavors {
        val pages = listOf(
            Triple("monitor", "nl.denoronha.deckhand.monitor", "Monitor"),
            Triple("claude", "nl.denoronha.deckhand.claude", "Claude"),
            Triple("crypto", "nl.denoronha.deckhand.crypto", "Crypto"),
            Triple("weather", "nl.denoronha.deckhand.weather", "Weather"),
            Triple("music", "nl.denoronha.deckhand.music", "Music"),
            Triple("audiobooks", "nl.denoronha.deckhand.audiobooks", "Audiobooks"),
            Triple("calendar", "nl.denoronha.deckhand.calendar", "Calendar"),
            Triple("flights", "nl.denoronha.deckhand.flights", "Flights"),
            Triple("sky", "nl.denoronha.deckhand.sky", "Sun & Moon"),
            Triple("news", "nl.denoronha.deckhand.news", "Headlines"),
            Triple("verse", "nl.denoronha.deckhand.verse", "Verse"),
            Triple("tasks", "nl.denoronha.deckhand.tasks", "Tasks"),
            Triple("haven", "nl.denoronha.deckhand.haven", "Haven"),
            Triple("tide", "nl.denoronha.deckhand.tide", "Tide"),
            Triple("strava", "nl.denoronha.deckhand.strava", "Training"),
            Triple("cask", "nl.denoronha.deckhand.cask", "Whisky Portfolio"),
            Triple("schiphol", "nl.denoronha.deckhand.schiphol", "Schiphol"),
            Triple("teletekst", "nl.denoronha.deckhand.teletekst", "Teletekst"),
            Triple("earth", "nl.denoronha.deckhand.earth", "Earth"),
            Triple("seo", "nl.denoronha.deckhand.seo", "SEO"),
            Triple("portfolio", "nl.denoronha.deckhand.portfolio", "Portfolio"),
            Triple("status", "nl.denoronha.deckhand.status", "Cloud Status"),
            Triple("actions", "nl.denoronha.deckhand.actions", "GitHub Actions"),
            Triple("jira", "nl.denoronha.deckhand.jira", "Jira Board"),
            Triple("climate", "nl.denoronha.deckhand.climate", "Climate"),
            Triple("books", "nl.denoronha.deckhand.books", "Books"),
            Triple("traffic", "nl.denoronha.deckhand.traffic", "Traffic"),
            Triple("connection", "nl.denoronha.deckhand.connection", "Connection"),
            Triple("chess", "nl.denoronha.deckhand.chess", "Chess"),
            Triple("teams", "nl.denoronha.deckhand.teams", "Teams"),
            Triple("walk", "nl.denoronha.deckhand.walk", "Walk"),
            Triple("homeassistant", "nl.denoronha.deckhand.vivocube", "Home Assistant"),
            // Not a page of its own: the bar's screensaver, showing the pages Deckhand names (src/screensaver).
            Triple("screensaver", "nl.denoronha.deckhand.screensaver", "Deckhand Screensaver"),
        )
        // These fetch their own data on the bar (1.9): page and feeds in the APK, only config.json from the Mac.
        val onBar = setOf("flights", "crypto", "weather", "sky", "news", "verse", "tide", "teletekst", "earth", "status", "chess")
        for ((flavor, appId, label) in pages) {
            create(flavor) {
                dimension = "page"
                applicationId = appId
                resValue("string", "app_name", label)
                buildConfigField("String", "PAGE", "\"$flavor\"")
                buildConfigField("String", "TITLE", "\"$label\"")
                buildConfigField("boolean", "ON_BAR", if (flavor in onBar) "true" else "false")
            }
        }
        named("homeassistant") {
            versionCode = 7
            versionName = "1.6"
            resValue("string", "notification_text", "Home Assistant controls")
        }
    }

    sourceSets.named("homeassistant") {
        assets.directories.add("../../../site/assets/img/icons/licenses/home-assistant")
    }

    buildTypes {
        release {
            isMinifyEnabled = false
        }
    }

    compileOptions {
        sourceCompatibility = JavaVersion.VERSION_17
        targetCompatibility = JavaVersion.VERSION_17
    }
}

androidComponents {
    onVariants(selector().withFlavor("page" to "homeassistant")) { variant ->
        variant.packaging.resources.excludes.addAll("META-INF/INDEX.LIST", "META-INF/io.netty.versions.properties")
    }
}

dependencies {
    add("homeassistantImplementation", "com.squareup.okhttp3:okhttp:4.12.0")
    add("homeassistantImplementation", "com.github.Qinkunex:ultrabarx-integration-sdk:1.1.1")
    add("homeassistantImplementation", "net.java.dev.jna:jna:5.17.0@aar")
    add("homeassistantImplementation", "io.netty:netty-all:4.1.94.Final")
    add("homeassistantImplementation", "com.fasterxml.jackson.core:jackson-databind:2.15.2")
    add("homeassistantImplementation", "org.slf4j:slf4j-simple:2.0.7")
}
