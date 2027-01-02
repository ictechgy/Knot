// SPDX-License-Identifier: GPL-3.0-only
package io.knot.viewer.app

import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.aspectRatio
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.safeDrawingPadding
import androidx.compose.foundation.lazy.grid.GridCells
import androidx.compose.foundation.lazy.grid.GridItemSpan
import androidx.compose.foundation.lazy.grid.LazyVerticalGrid
import androidx.compose.foundation.lazy.grid.items
import androidx.compose.foundation.selection.toggleable
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Button
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.Card
import androidx.compose.material3.CardDefaults
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Surface
import androidx.compose.material3.Switch
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import io.knot.viewer.core.SavedHost
import io.knot.viewer.core.ViewerSnapshot

/** The saved computers, and the way to a new one. */
@Composable
fun HostGalleryScreen(controller: ViewerController, snapshot: ViewerSnapshot) {
    val session = controller.session
    var showsConnect by rememberSaveable { mutableStateOf(false) }
    var removing by remember { mutableStateOf<SavedHost?>(null) }
    var reconnects by remember { mutableStateOf(session.autoReconnect) }

    Surface(Modifier.fillMaxSize(), color = MaterialTheme.colorScheme.background) {
        LazyVerticalGrid(GridCells.Adaptive(260.dp), Modifier.safeDrawingPadding(), contentPadding = PaddingValues(20.dp),
            horizontalArrangement = Arrangement.spacedBy(16.dp), verticalArrangement = Arrangement.spacedBy(16.dp)) {
            item(span = { GridItemSpan(maxLineSpan) }) {
                Row(verticalAlignment = Alignment.CenterVertically) {
                    Text("내 컴퓨터", Modifier.weight(1f).semantics { heading() }, style = MaterialTheme.typography.headlineMedium)
                    Vermilion("새 연결") { showsConnect = true }
                }
            }
            snapshot.end?.let { end ->
                item(span = { GridItemSpan(maxLineSpan) }) {
                    Surface(shape = MaterialTheme.shapes.medium, color = MaterialTheme.colorScheme.primaryContainer) {
                        Text(ViewerMessages.ending(end), Modifier.fillMaxWidth().padding(16.dp), style = MaterialTheme.typography.bodyMedium)
                    }
                }
            }
            if (snapshot.savedHosts.isEmpty()) {
                item(span = { GridItemSpan(maxLineSpan) }) { Empty { showsConnect = true } }
            } else {
                items(snapshot.savedHosts, key = { it.id }) { host -> HostCard(host, onOpen = { session.connectSaved(host.id) }, onRemove = { removing = host }) }
                item(span = { GridItemSpan(maxLineSpan) }) {
                    Row(Modifier.toggleable(reconnects, role = Role.Switch) { reconnects = it; session.autoReconnect = it }.padding(vertical = 8.dp),
                        verticalAlignment = Alignment.CenterVertically) {
                        Text("연결이 끊기면 자동으로 다시 연결", Modifier.weight(1f), style = MaterialTheme.typography.bodyLarge)
                        Switch(reconnects, onCheckedChange = null)
                    }
                }
            }
        }
    }

    if (showsConnect) ConnectDialog(controller) { showsConnect = false }
    removing?.let { host ->
        AlertDialog(
            onDismissRequest = { removing = null }, title = { Text("등록 해제") },
            text = { Text("‘${host.name}’에 다시 연결하려면 새로 등록해야 해요.") },
            confirmButton = { TextButton({ controller.forget(host.id); removing = null }) { Text("등록 해제") } },
            dismissButton = { TextButton({ removing = null }) { Text("취소") } },
        )
    }
}

@Composable
internal fun Vermilion(title: String, modifier: Modifier = Modifier, isEnabled: Boolean = true, onClick: () -> Unit) =
    Button(onClick, modifier, isEnabled, MaterialTheme.shapes.small, ButtonDefaults.buttonColors(KnotColors.Vermilion, Color.White)) { Text(title) }

@Composable
private fun Empty(onConnect: () -> Unit) {
    Surface(shape = MaterialTheme.shapes.extraLarge) {
        Column(Modifier.fillMaxWidth().padding(horizontal = 28.dp, vertical = 64.dp), Arrangement.spacedBy(14.dp), Alignment.CenterHorizontally) {
            Text("저장된 컴퓨터가 없어요", style = MaterialTheme.typography.titleLarge)
            Text("Mac이나 Windows PC의 Knot에서 화면 공유를 시작하고, 거기에 보이는 8자리 번호를 입력하세요.",
                style = MaterialTheme.typography.bodyMedium, color = MaterialTheme.colorScheme.onSurfaceVariant, textAlign = TextAlign.Center)
            Vermilion("컴퓨터 연결", onClick = onConnect)
        }
    }
}

@Composable
private fun HostCard(host: SavedHost, onOpen: () -> Unit, onRemove: () -> Unit) {
    Card(onOpen, shape = MaterialTheme.shapes.large, colors = CardDefaults.cardColors(MaterialTheme.colorScheme.surface)) {
        Column(Modifier.padding(14.dp), Arrangement.spacedBy(12.dp)) {
            // A stage, not a screenshot: nothing of the host's screen is ever kept.
            Box(Modifier.fillMaxWidth().aspectRatio(16f / 9f).clip(MaterialTheme.shapes.medium).background(KnotColors.Graphite), Alignment.Center) {
                Box(Modifier.fillMaxWidth(0.42f).aspectRatio(16f / 10f).clip(MaterialTheme.shapes.small).background(KnotColors.GraphiteLine))
            }
            Row(verticalAlignment = Alignment.CenterVertically) {
                Column(Modifier.weight(1f)) {
                    Text(host.name, style = MaterialTheme.typography.titleMedium, maxLines = 1, overflow = TextOverflow.Ellipsis)
                    Text(host.address, style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
                }
                TextButton(onRemove) { Text("등록 해제", color = MaterialTheme.colorScheme.onSurfaceVariant) }
            }
        }
    }
}
