// SPDX-License-Identifier: GPL-3.0-only
package io.knot.viewer.app

import android.app.Activity
import androidx.activity.compose.BackHandler
import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.defaultMinSize
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.imePadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.selection.selectable
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.dp
import androidx.compose.ui.viewinterop.AndroidView
import androidx.core.view.WindowCompat
import androidx.core.view.WindowInsetsCompat
import androidx.core.view.WindowInsetsControllerCompat
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleEventObserver
import androidx.lifecycle.compose.LocalLifecycleOwner
import io.knot.viewer.core.AndroidViewerSession
import io.knot.viewer.core.ScenePhase
import io.knot.viewer.core.TouchMode
import io.knot.viewer.core.ViewerPhase
import io.knot.viewer.core.ViewerSnapshot
import kotlinx.coroutines.delay

/**
 * Leaving the screen closes the session and releases every key; coming back reconnects to a
 * saved host. The activity observes this for its whole life, so the session always knows
 * where the app is.
 */
@Composable
fun SessionLifecycle(session: AndroidViewerSession) {
    val owner = LocalLifecycleOwner.current
    DisposableEffect(owner, session) {
        val observer = LifecycleEventObserver { _, event ->
            when (event) {
                Lifecycle.Event.ON_START, Lifecycle.Event.ON_RESUME -> session.enter(ScenePhase.ACTIVE)
                Lifecycle.Event.ON_PAUSE -> session.enter(ScenePhase.INACTIVE)
                Lifecycle.Event.ON_STOP -> session.enter(ScenePhase.BACKGROUND)
                else -> Unit
            }
        }
        owner.lifecycle.addObserver(observer)
        onDispose { owner.lifecycle.removeObserver(observer) }
    }
}

/** From the first "connecting" to the end. The surface is there early, so the first keyframe is never missed. */
@Composable
fun StreamScreen(controller: ViewerController, snapshot: ViewerSnapshot) {
    val session = controller.session
    val context = LocalContext.current
    val canvas = remember { HostCanvas(context, session, controller.decoder) }
    var mode by remember { mutableStateOf(session.input.mode) }
    var composing by remember { mutableStateOf("") }
    var showsBar by remember { mutableStateOf(true) }
    val hasPicture = snapshot.phase == ViewerPhase.STREAMING

    Immersive()
    // Back first brings the bar, with the way out on it. A second one leaves.
    BackHandler { if (hasPicture && !showsBar) showsBar = true else session.disconnect() }

    Box(Modifier.fillMaxSize().background(Color.Black).imePadding()) {
        AndroidView(factory = { canvas.apply { onComposing = { composing = it } } }, update = { it.show(snapshot) }, modifier = Modifier.fillMaxSize())
        if (hasPicture) {
            val notice = snapshot.notice
            when {
                snapshot.isInputPaused -> Capsule("입력을 잠시 멈췄어요. 화면을 누르면 다시 시작해요.", Modifier.align(Alignment.Center))
                composing.isNotEmpty() -> Capsule(composing, Modifier.align(Alignment.TopCenter))
                notice != null -> {
                    Capsule(ViewerMessages.notice(notice), Modifier.align(Alignment.TopCenter))
                    LaunchedEffect(notice) { delay(6000); session.clearNotice() }
                }
            }
            PillBar(mode, showsBar, onFold = { showsBar = !showsBar }, onMode = { mode = it; canvas.setMode(it) },
                onKeyboard = canvas::toggleKeyboard, onEnd = session::disconnect, modifier = Modifier.align(Alignment.BottomCenter))
        } else {
            Waiting(snapshot, onCancel = session::disconnect)
        }
    }
}

/** Hides the system bars while the host's screen is up. A swipe from the edge brings them for a moment. */
@Composable
private fun Immersive() {
    val activity = LocalContext.current as? Activity ?: return
    DisposableEffect(activity) {
        val bars = WindowCompat.getInsetsController(activity.window, activity.window.decorView)
        bars.systemBarsBehavior = WindowInsetsControllerCompat.BEHAVIOR_SHOW_TRANSIENT_BARS_BY_SWIPE
        bars.hide(WindowInsetsCompat.Type.systemBars())
        onDispose { bars.show(WindowInsetsCompat.Type.systemBars()) }
    }
}

@Composable
private fun Waiting(snapshot: ViewerSnapshot, onCancel: () -> Unit) {
    KnotTheme(isDark = true) {
        // It swallows touches too: there is nothing to touch behind it yet.
        Surface(Modifier.fillMaxSize(), color = KnotColors.Graphite) {
            Column(Modifier.padding(28.dp), Arrangement.spacedBy(18.dp, Alignment.CenterVertically), Alignment.CenterHorizontally) {
                CircularProgressIndicator()
                Text(ViewerMessages.progress(snapshot), style = MaterialTheme.typography.titleMedium, textAlign = TextAlign.Center)
                snapshot.fingerprint?.let {
                    Text("호스트 지문 $it", style = MaterialTheme.typography.bodySmall, fontFamily = FontFamily.Monospace, color = MaterialTheme.colorScheme.onSurfaceVariant)
                }
                OutlinedButton(onCancel) { Text("취소") }
            }
        }
    }
}

@Composable
private fun Capsule(text: String, modifier: Modifier) {
    Text(text, modifier.padding(20.dp).clip(CircleShape).background(KnotColors.Graphite.copy(alpha = 0.9f)).padding(horizontal = 16.dp, vertical = 10.dp),
        color = Color.White, style = MaterialTheme.typography.bodyMedium, textAlign = TextAlign.Center)
}

/** It can sit on the host's taskbar or Dock, so it folds into one button. */
@Composable
private fun PillBar(mode: TouchMode, isOpen: Boolean, onFold: () -> Unit, onMode: (TouchMode) -> Unit, onKeyboard: () -> Unit, onEnd: () -> Unit, modifier: Modifier) {
    Surface(modifier.padding(10.dp), CircleShape, KnotColors.Graphite.copy(alpha = 0.92f), Color.White, border = BorderStroke(1.dp, KnotColors.GraphiteLine)) {
        Row(Modifier.horizontalScroll(rememberScrollState()).padding(4.dp), Arrangement.spacedBy(2.dp), Alignment.CenterVertically) {
            if (isOpen) {
                Pill("트랙패드", Modifier.selectable(mode == TouchMode.TRACKPAD, role = Role.RadioButton) { onMode(TouchMode.TRACKPAD) }, mode == TouchMode.TRACKPAD)
                Pill("직접 터치", Modifier.selectable(mode == TouchMode.DIRECT, role = Role.RadioButton) { onMode(TouchMode.DIRECT) }, mode == TouchMode.DIRECT)
                Pill("키보드", Modifier.clickable(role = Role.Button, onClick = onKeyboard))
                Pill("연결 종료", Modifier.clickable(role = Role.Button, onClick = onEnd))
            }
            val title = if (isOpen) "도구 막대 접기" else "도구 막대 펼치기"
            Pill(if (isOpen) "⌄" else "⋯", Modifier.clickable(role = Role.Button, onClick = onFold).semantics { contentDescription = title })
        }
    }
}

@Composable
private fun Pill(title: String, action: Modifier, isOn: Boolean = false) {
    Box(Modifier.clip(CircleShape).background(if (isOn) KnotColors.Vermilion else Color.Transparent).then(action)
        .defaultMinSize(48.dp, 48.dp).padding(horizontal = 13.dp), Alignment.Center) {
        Text(title, style = MaterialTheme.typography.labelLarge, maxLines = 1)
    }
}
