package com.opentune.ui.components

/** Ways to back the project: the GitHub repository, opened from Settings and the welcome. */
object Support {
    val REPO: String get() = com.opentune.data.config.RemoteConfig.current.github
}
