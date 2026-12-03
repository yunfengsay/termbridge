package com.termbridge.android.data

import android.content.Context
import androidx.appcompat.app.AppCompatDelegate
import java.io.File

enum class ThemeMode(val wireValue: String, val nightMode: Int) {
    SYSTEM("system", AppCompatDelegate.MODE_NIGHT_FOLLOW_SYSTEM),
    LIGHT("light", AppCompatDelegate.MODE_NIGHT_NO),
    DARK("dark", AppCompatDelegate.MODE_NIGHT_YES),
    ;

    companion object {
        fun fromWireValue(value: String?): ThemeMode =
            entries.firstOrNull { it.wireValue == value?.trim()?.lowercase() } ?: SYSTEM
    }
}

/**
 * Persists the manual light/dark/system preference in a tiny app-private file so
 * separate processes (such as `:browser`) always observe updates without stale
 * SharedPreferences caches. Defaults to [ThemeMode.SYSTEM].
 */
object ThemeStore {
    private const val FILE_NAME = "appearance_mode.txt"

    fun load(context: Context): ThemeMode = loadFromFile(File(context.filesDir, FILE_NAME))

    fun saveAndApply(context: Context, mode: ThemeMode) {
        saveToFile(File(context.filesDir, FILE_NAME), mode)
        apply(mode)
    }

    fun applySaved(context: Context): ThemeMode {
        val mode = load(context)
        apply(mode)
        return mode
    }

    fun apply(mode: ThemeMode) {
        if (AppCompatDelegate.getDefaultNightMode() != mode.nightMode) {
            AppCompatDelegate.setDefaultNightMode(mode.nightMode)
        }
    }

    internal fun loadFromFile(file: File): ThemeMode =
        runCatching { if (file.isFile) ThemeMode.fromWireValue(file.readText()) else ThemeMode.SYSTEM }
            .getOrDefault(ThemeMode.SYSTEM)

    internal fun saveToFile(file: File, mode: ThemeMode) {
        runCatching {
            file.parentFile?.mkdirs()
            val temp = File(file.parentFile, "${file.name}.tmp")
            temp.writeText(mode.wireValue)
            if (!temp.renameTo(file)) {
                file.writeText(mode.wireValue)
                temp.delete()
            }
        }
    }
}
