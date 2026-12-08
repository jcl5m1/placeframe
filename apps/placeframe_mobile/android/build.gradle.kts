// The Insta360 Maven repository, only when the SDK folder is on this computer (settings.gradle.kts). Its account is
// read from the folder's maven.properties; nothing of it is in git. Only the Insta360 groups (com.arashivision,
// com.insta360) come from it.
val insta360Maven: java.util.Properties? =
    (gradle.extra.properties["insta360SdkDir"] as String?)?.let { dir ->
        java.util.Properties().apply { File(dir, "maven.properties").inputStream().use { load(it) } }
    }

allprojects {
    repositories {
        google()
        mavenCentral()
        insta360Maven?.let { p ->
            maven {
                name = "insta360"
                url = uri(p.getProperty("url") ?: "https://androidsdk.insta360.com/repository/maven-public/")
                credentials {
                    username = p.getProperty("username")
                    password = p.getProperty("password")
                }
                content {
                    includeGroupByRegex("com\\.arashivision.*")
                    includeGroupByRegex("com\\.insta360.*")
                }
            }
        }
    }
}

val newBuildDir: Directory =
    rootProject.layout.buildDirectory
        .dir("../../build")
        .get()
rootProject.layout.buildDirectory.value(newBuildDir)

subprojects {
    val newSubprojectBuildDir: Directory = newBuildDir.dir(project.name)
    project.layout.buildDirectory.value(newSubprojectBuildDir)
}
subprojects {
    project.evaluationDependsOn(":app")
}

tasks.register<Delete>("clean") {
    delete(rootProject.layout.buildDirectory)
}
