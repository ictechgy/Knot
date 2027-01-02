// SPDX-License-Identifier: GPL-3.0-only
package io.knot.viewer.app

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.imePadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.selection.selectable
import androidx.compose.foundation.selection.toggleable
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.RadioButton
import androidx.compose.material3.Surface
import androidx.compose.material3.Switch
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.text.input.PasswordVisualTransformation
import androidx.compose.ui.unit.dp
import androidx.compose.ui.window.Dialog
import androidx.compose.ui.window.DialogProperties
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import io.knot.viewer.core.Invitation
import io.knot.viewer.core.NativeException
import io.knot.viewer.core.PairingRequest

/**
 * Every way to reach a computer for the first time: one found nearby or a typed address,
 * both with its 8-digit number, and the long code of a Windows host. Nothing typed here
 * outlives the dialog.
 */
@Composable
fun ConnectDialog(controller: ViewerController, onClose: () -> Unit) {
    val nearby by controller.nearby.collectAsStateWithLifecycle()
    var selected by remember { mutableStateOf<String?>(null) }
    var address by remember { mutableStateOf("") }
    var number by remember { mutableStateOf("") }
    var remembers by remember { mutableStateOf(true) }
    DisposableEffect(controller) { controller.findNearby(); onDispose(controller::stopFinding) }

    val code = number.filter { it in '0'..'9' }
    val host = nearby.hosts.firstOrNull { it.id == selected }
    val request = when { // A new number is a new entry, so an old choice may be gone.
        code.length != 8 -> null
        host != null -> PairingRequest(host, code, remembers)
        Invitation.isPrivateIpv4(address.trim()) -> PairingRequest(address.trim(), code, remembers)
        else -> null
    }

    Dialog(onClose, DialogProperties(usePlatformDefaultWidth = false, decorFitsSystemWindows = false)) {
        Surface(Modifier.padding(16.dp).widthIn(max = 520.dp).fillMaxWidth().imePadding(), MaterialTheme.shapes.extraLarge) {
            Column {
                Column(Modifier.weight(1f, fill = false).verticalScroll(rememberScrollState()).padding(24.dp), Arrangement.spacedBy(12.dp)) {
                    Text("새 연결", Modifier.semantics { heading() }, style = MaterialTheme.typography.headlineSmall)
                    Title("주변 컴퓨터")
                    for (candidate in nearby.hosts) {
                        val isSelected = candidate.id == selected
                        Row(Modifier.fillMaxWidth().selectable(isSelected, role = Role.RadioButton) { selected = candidate.id; address = "" }.heightIn(min = 52.dp),
                            Arrangement.spacedBy(12.dp), Alignment.CenterVertically) {
                            RadioButton(isSelected, onClick = null)
                            Column { Text(candidate.name, maxLines = 1); Hint(candidate.address) }
                        }
                    }
                    if (nearby.isSearching) {
                        Row(horizontalArrangement = Arrangement.spacedBy(12.dp), verticalAlignment = Alignment.CenterVertically) {
                            CircularProgressIndicator(Modifier.size(20.dp), strokeWidth = 2.dp); Hint("공유 중인 컴퓨터를 찾고 있어요…")
                        }
                    } else {
                        Hint(when {
                            nearby.hasFailed -> "주변을 찾지 못했어요. 네트워크 연결을 확인하거나 아래에 주소를 입력해 주세요."
                            nearby.hasLooked && nearby.hosts.isEmpty() -> "공유 중인 컴퓨터를 찾지 못했어요. 컴퓨터의 Knot에서 8자리 번호가 보이는지 확인하거나 주소를 입력해 주세요."
                            else -> "Mac이나 Windows PC의 Knot에서 화면 공유를 시작하면 여기에 나타나요."
                        })
                        TextButton(controller::findNearby) { Text("다시 찾기") }
                    }
                    OutlinedTextField(address, { address = it; if (it.isNotEmpty()) selected = null }, Modifier.fillMaxWidth(), singleLine = true,
                        label = { Text("주소로 연결") }, placeholder = { Text("192.168.0.10") }, supportingText = { Text("컴퓨터의 내부 IP나 Tailscale 주소") },
                        keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Uri, autoCorrectEnabled = false))

                    Title("8자리 번호")
                    OutlinedTextField(number, { next -> number = next.filter { it in '0'..'9' || it == ' ' || it == '-' }.take(11) }, Modifier.fillMaxWidth(), singleLine = true,
                        label = { Text("컴퓨터에 보이는 번호") }, placeholder = { Text("0000 0000") }, textStyle = MaterialTheme.typography.titleLarge,
                        keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Number))
                    Row(Modifier.toggleable(remembers, role = Role.Switch) { remembers = it }.heightIn(min = 48.dp), verticalAlignment = Alignment.CenterVertically) {
                        Column(Modifier.weight(1f)) {
                            Text("이 기기 등록 (자동 재연결)")
                            Hint(if (remembers) "다음부터 번호 없이 연결해요." else "이번 한 번만 연결해요.")
                        }
                        Switch(remembers, onCheckedChange = null)
                    }
                    LongCode { controller.session.connect(it); onClose() }
                }
                Row(Modifier.fillMaxWidth().padding(horizontal = 24.dp, vertical = 12.dp), Arrangement.spacedBy(8.dp, Alignment.End), Alignment.CenterVertically) {
                    TextButton(onClose) { Text("취소") }
                    Vermilion("연결", isEnabled = request != null) { if (request != null) { controller.session.connect(request); onClose() } }
                }
            }
        }
    }
}

/** One use, never saved, and only after the person compared the fingerprint with the host's screen. */
@Composable
private fun LongCode(onConnect: (Invitation) -> Unit) {
    var isOpen by remember { mutableStateOf(false) }
    var text by remember { mutableStateOf("") }
    TextButton({ isOpen = !isOpen; text = "" }) { Text(if (isOpen) "긴 연결 코드 닫기" else "긴 연결 코드 사용 (Windows)") }
    if (!isOpen) return
    OutlinedTextField(text, { text = it.trim() }, Modifier.fillMaxWidth(), singleLine = true, label = { Text("knot-native:v1:…") },
        visualTransformation = PasswordVisualTransformation(), keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Password, autoCorrectEnabled = false))
    val invitation = remember(text) { try { Invitation.parse(text) } catch (_: NativeException) { null } }
    if (invitation != null) {
        Text("주소 ${invitation.address}")
        Hint("인증서 지문")
        Text(invitation.certificateSha256, style = MaterialTheme.typography.bodySmall, fontFamily = FontFamily.Monospace)
        Hint("한 번만 쓸 수 있고 저장하지 않아요. 호스트 화면의 지문과 같은지 확인한 뒤 연결하세요.")
        Vermilion("이 코드로 연결") { onConnect(invitation) }
    } else if (text.isNotEmpty()) {
        Hint("연결 코드를 확인할 수 없어요. 호스트에서 새 코드를 만들어 주세요.")
    }
}

@Composable
private fun Title(text: String) = Text(text, Modifier.padding(top = 8.dp).semantics { heading() }, style = MaterialTheme.typography.titleMedium)

@Composable
private fun Hint(text: String) = Text(text, style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
