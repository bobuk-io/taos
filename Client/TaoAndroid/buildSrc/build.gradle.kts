// Build logic the app's build script uses, with tests of its own: ./gradlew :buildSrc:test
plugins {
    `kotlin-dsl`
}

repositories {
    mavenCentral()
}

dependencies {
    testImplementation("junit:junit:4.13.2")
}
