package com.opentune.data.sync

import java.io.File
import java.util.Properties
import kotlinx.serialization.Serializable

/**
 * Supabase project coordinates (`SUPABASE_URL` and `SUPABASE_ANON_KEY`).
 * Never hardcoded: read from explicit overrides, environment variables,
 * JVM system properties, or a local properties file.
 */
@Serializable
data class SupabaseConfig(
    val url: String,
    val anonKey: String,
) {
    val normalizedUrl: String get() = url.trim().trimEnd('/')

    fun isConfigured(): Boolean = normalizedUrl.startsWith("http") && anonKey.isNotBlank()

    companion object {
        /**
         * Resolves config in priority order:
         * 1. Explicit in-app settings ([overrideUrl] / [overrideAnonKey])
         * 2. Build-time values ([buildUrl] / [buildAnonKey])
         * 3. Environment variables (`SUPABASE_URL`, `SUPABASE_ANON_KEY`)
         * 4. JVM system properties (`SUPABASE_URL`, `SUPABASE_ANON_KEY`)
         * 5. Local properties file ([localFile], e.g. `~/.opentune/supabase.properties`)
         */
        fun resolve(
            overrideUrl: String? = null,
            overrideAnonKey: String? = null,
            buildUrl: String? = null,
            buildAnonKey: String? = null,
            localFile: File? = defaultLocalFile(),
            env: (String) -> String? = System::getenv,
            prop: (String) -> String? = System::getProperty,
        ): SupabaseConfig? {
            val fileProps = Properties().apply {
                if (localFile != null && localFile.isFile) {
                    runCatching { localFile.inputStream().use(::load) }
                }
            }
            val url = firstNonBlank(
                overrideUrl,
                buildUrl,
                env("SUPABASE_URL"),
                prop("SUPABASE_URL"),
                fileProps.getProperty("SUPABASE_URL"),
            )
            val key = firstNonBlank(
                overrideAnonKey,
                buildAnonKey,
                env("SUPABASE_ANON_KEY"),
                prop("SUPABASE_ANON_KEY"),
                fileProps.getProperty("SUPABASE_ANON_KEY"),
            )
            if (url == null || key == null) return null
            return SupabaseConfig(url = url, anonKey = key).takeIf { it.isConfigured() }
        }

        fun defaultLocalFile(): File? {
            val home = System.getProperty("user.home")?.takeIf { it.isNotBlank() } ?: return null
            val preferred = File(home, ".openmusic/supabase.properties")
            val legacy = File(home, ".opentune/supabase.properties")
            return if (preferred.isFile || !legacy.isFile) preferred else legacy
        }

        private fun firstNonBlank(vararg candidates: String?): String? =
            candidates.firstOrNull { !it.isNullOrBlank() }?.trim()
    }
}
