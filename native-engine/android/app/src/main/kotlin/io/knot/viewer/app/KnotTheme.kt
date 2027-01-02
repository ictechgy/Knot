// SPDX-License-Identifier: GPL-3.0-only
package io.knot.viewer.app

import androidx.compose.foundation.isSystemInDarkTheme
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Shapes
import androidx.compose.material3.darkColorScheme
import androidx.compose.material3.lightColorScheme
import androidx.compose.runtime.Composable
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.unit.dp

/** The palette of the Mac, iPad and Windows apps; see DESIGN.md. */
object KnotColors {
    /** Fills behind white text. */
    val Vermilion = Color(0xFFD2300C)
    /** Text and symbols on graphite. */
    val LuminousVermilion = Color(0xFFFF6A3D)
    val Graphite = Color(0xFF0F1013)
    val GraphiteLine = Color(0xFF2D2F37)
}

private val light = lightColorScheme(
    primary = KnotColors.Vermilion, onPrimary = Color.White, primaryContainer = Color(0xFFFCECE8), onPrimaryContainer = Color(0xFF111318),
    secondaryContainer = Color(0xFFEAECEF), onSecondaryContainer = Color(0xFF111318),
    background = Color(0xFFF4F5F7), onBackground = Color(0xFF111318), surface = Color.White, onSurface = Color(0xFF111318),
    surfaceVariant = Color(0xFFEAECEF), onSurfaceVariant = Color(0xFF5C6472), outline = Color(0xFF5C6472), outlineVariant = Color(0xFFE0E3E9),
    surfaceContainerHigh = Color.White, surfaceContainerHighest = Color(0xFFEAECEF),
)
private val dark = darkColorScheme(
    primary = KnotColors.LuminousVermilion, onPrimary = KnotColors.Graphite, primaryContainer = Color(0xFF3A1A10), onPrimaryContainer = Color(0xFFF4F5F7),
    secondaryContainer = KnotColors.GraphiteLine, onSecondaryContainer = Color(0xFFF4F5F7),
    background = KnotColors.Graphite, onBackground = Color(0xFFF4F5F7), surface = Color(0xFF181A1F), onSurface = Color(0xFFF4F5F7),
    surfaceVariant = KnotColors.GraphiteLine, onSurfaceVariant = Color(0xFFB4BAC6), outline = Color(0xFF8B92A0), outlineVariant = KnotColors.GraphiteLine,
    surfaceContainerHigh = Color(0xFF181A1F), surfaceContainerHighest = KnotColors.GraphiteLine,
)
private val shapes = Shapes(small = RoundedCornerShape(10.dp), medium = RoundedCornerShape(14.dp), large = RoundedCornerShape(18.dp), extraLarge = RoundedCornerShape(20.dp))

@Composable
fun KnotTheme(isDark: Boolean = isSystemInDarkTheme(), content: @Composable () -> Unit) =
    MaterialTheme(colorScheme = if (isDark) dark else light, shapes = shapes, content = content)
