pluginManagement {
    repositories {
        google()
        mavenCentral()
        gradlePluginPortal()
    }
}
dependencyResolutionManagement {
    repositories {
        google()
        mavenCentral()
        // The bar vendor's plugin SDK (MIT, github.com/Qinkunex/ultrabarx-integration-sdk) is published on JitPack only;
        // nothing else may come from there.
        maven("https://jitpack.io") { content { includeGroup("com.github.Qinkunex") } }
    }
}
rootProject.name = "DeckhandMonitor"
include(":app")
include(":home")
include(":vivocube")
