package com.opentune.desktop

import java.io.File

/**
 * Resolves the desktop data folder (`~/.openmusic`), falling back to an
 * existing `~/.opentune` folder if `~/.openmusic` has not been created yet.
 */
internal object DataDir {
    val root: File by lazy {
        val home = System.getProperty("user.home")
        val preferred = File(home, ".openmusic")
        val legacy = File(home, ".opentune")
        if (!preferred.exists() && legacy.isDirectory) legacy else preferred
    }

    fun file(relative: String): File = File(root, relative)
}
