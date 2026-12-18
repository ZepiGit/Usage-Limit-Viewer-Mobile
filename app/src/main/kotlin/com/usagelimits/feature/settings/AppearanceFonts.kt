package com.usagelimits.feature.settings

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.itemsIndexed
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.produceState
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalResources
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.dp
import com.usagelimits.R
import com.usagelimits.core.settings.AppSettings
import com.usagelimits.core.settings.FigureFont
import com.usagelimits.core.settings.TextFont
import com.usagelimits.ui.components.Spinner
import com.usagelimits.ui.components.TextAction
import com.usagelimits.ui.text.percentFigureText
import com.usagelimits.ui.theme.UsageColors
import com.usagelimits.ui.theme.face
import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext

private val textLabels = mapOf(
    TextFont.ROBOTO to R.string.settings_font_roboto,
    TextFont.ROBOTO_FLEX to R.string.settings_font_roboto_flex,
    TextFont.IBM_PLEX_SANS to R.string.settings_font_ibm_plex_sans,
    TextFont.FIGTREE to R.string.settings_font_figtree,
)

private val figureLabels = mapOf(
    FigureFont.ROBOTO_MONO to R.string.settings_font_roboto_mono,
    FigureFont.JETBRAINS_MONO to R.string.settings_font_jetbrains_mono,
    FigureFont.IBM_PLEX_MONO to R.string.settings_font_ibm_plex_mono,
)

private val fontNotices = listOf(
    textLabels.getValue(TextFont.ROBOTO_FLEX) to R.raw.font_license_roboto_flex,
    textLabels.getValue(TextFont.IBM_PLEX_SANS) to R.raw.font_license_ibm_plex_sans,
    textLabels.getValue(TextFont.FIGTREE) to R.raw.font_license_figtree,
    figureLabels.getValue(FigureFont.ROBOTO_MONO) to R.raw.font_license_roboto_mono,
    figureLabels.getValue(FigureFont.JETBRAINS_MONO) to R.raw.font_license_jetbrains_mono,
    figureLabels.getValue(FigureFont.IBM_PLEX_MONO) to R.raw.font_license_ibm_plex_mono,
)

@Composable
internal fun AppearanceFonts(
    settings: AppSettings,
    onTextFontChange: (TextFont) -> Unit,
    onFigureFontChange: (FigureFont) -> Unit,
    licenceReadDispatcher: CoroutineDispatcher = Dispatchers.IO,
) {
    Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
        AppearanceHeading(R.string.settings_text_font, R.string.settings_text_font_subtitle)
        AppearanceGrid(TextFont.entries, maxColumns = 2, minTileWidth = 112.dp) { font, tile ->
            val selected = font == settings.textFont
            AppearanceChoice(selected, { onTextFontChange(font) }, tile) {
                Text(stringResource(textLabels.getValue(font)),
                    style = font.face.style(14, 20, emphasised = selected),
                    textAlign = TextAlign.Center, color = UsageColors.Ink)
            }
        }
    }

    Column(Modifier.padding(top = 16.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
        AppearanceHeading(R.string.settings_figure_font, R.string.settings_figure_font_subtitle)
        AppearanceGrid(FigureFont.entries, maxColumns = 3, minTileWidth = 88.dp) { font, tile ->
            AppearanceChoice(font == settings.figureFont, { onFigureFontChange(font) }, tile) {
                Text(percentFigureText("61"), Modifier.clearAndSetSemantics {},
                    style = font.face.FigureLarge, color = UsageColors.Ink)
                Text(stringResource(figureLabels.getValue(font)), style = MaterialTheme.typography.bodySmall,
                    textAlign = TextAlign.Center, color = UsageColors.Muted)
            }
        }
    }

    var showLicences by rememberSaveable { mutableStateOf(false) }
    TextAction(stringResource(R.string.settings_font_licences), { showLicences = true })
    if (showLicences) FontLicences(licenceReadDispatcher) { showLicences = false }
}

@Composable
private fun FontLicences(readDispatcher: CoroutineDispatcher, onDismiss: () -> Unit) {
    val resources = LocalResources.current
    val notices by produceState<List<String>?>(null, resources, readDispatcher) {
        value = withContext(readDispatcher) {
            fontNotices.map { (_, raw) -> resources.openRawResource(raw).bufferedReader().use { it.readText() } }
        }
    }
    AlertDialog(
        onDismissRequest = onDismiss,
        containerColor = UsageColors.Raised,
        title = { Text(stringResource(R.string.settings_font_licences), style = MaterialTheme.typography.titleMedium) },
        text = {
            val documents = notices
            if (documents == null) Spinner() else LazyColumn(
                Modifier.heightIn(max = 440.dp), verticalArrangement = Arrangement.spacedBy(16.dp),
            ) {
                itemsIndexed(fontNotices, key = { _, notice -> notice.first }) { index, (label, _) ->
                    Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
                        Text(stringResource(label), Modifier.semantics { heading() }, style = MaterialTheme.typography.labelLarge)
                        Text(documents[index], style = MaterialTheme.typography.bodySmall)
                    }
                }
            }
        },
        confirmButton = {
            TextButton(onClick = onDismiss) { Text(stringResource(R.string.action_done), style = MaterialTheme.typography.labelLarge) }
        },
    )
}
