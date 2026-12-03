package com.termbridge.android.data

import androidx.appcompat.app.AppCompatDelegate
import org.junit.Assert.assertEquals
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import java.io.File

class ThemePreferenceTest {
    @get:Rule
    val tempFolder = TemporaryFolder()

    @Test
    fun `defaults to follow system when unset or invalid`() {
        val missing = File(tempFolder.root, "appearance_mode.txt")
        assertEquals(ThemeMode.SYSTEM, ThemeStore.loadFromFile(missing))
        assertEquals(ThemeMode.SYSTEM, ThemeMode.fromWireValue(null))
        assertEquals(ThemeMode.SYSTEM, ThemeMode.fromWireValue("unknown"))
        assertEquals(AppCompatDelegate.MODE_NIGHT_FOLLOW_SYSTEM, ThemeMode.SYSTEM.nightMode)
    }

    @Test
    fun `round trips manual light, dark, and system selections`() {
        val file = File(tempFolder.root, "appearance_mode.txt")

        ThemeStore.saveToFile(file, ThemeMode.DARK)
        assertEquals(ThemeMode.DARK, ThemeStore.loadFromFile(file))
        assertEquals(AppCompatDelegate.MODE_NIGHT_YES, ThemeMode.DARK.nightMode)

        ThemeStore.saveToFile(file, ThemeMode.LIGHT)
        assertEquals(ThemeMode.LIGHT, ThemeStore.loadFromFile(file))
        assertEquals(AppCompatDelegate.MODE_NIGHT_NO, ThemeMode.LIGHT.nightMode)

        ThemeStore.saveToFile(file, ThemeMode.SYSTEM)
        assertEquals(ThemeMode.SYSTEM, ThemeStore.loadFromFile(file))
    }
}
