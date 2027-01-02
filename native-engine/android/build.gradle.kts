// SPDX-License-Identifier: GPL-3.0-only
plugins {
    id("com.android.application") version "8.7.3" apply false
    id("com.android.library") version "8.7.3" apply false
    id("org.jetbrains.kotlin.jvm") version "2.0.21" apply false
    id("org.jetbrains.kotlin.android") version "2.0.21" apply false
    id("org.jetbrains.kotlin.plugin.compose") version "2.0.21" apply false
}

// The source snapshot hashes every file under native-engine, so nothing is built in here.
val outputs = rootDir.resolve("../../build/native-engine/android")
allprojects {
    layout.buildDirectory.set(outputs.resolve(name))
    extra["kotlin.project.persistent.dir"] = outputs.resolve("kotlin").canonicalPath
}
