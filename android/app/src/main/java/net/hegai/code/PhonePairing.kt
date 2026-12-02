package net.hegai.code

import androidx.compose.foundation.layout.*
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.outlined.QrCodeScanner
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import com.google.mlkit.vision.barcode.common.Barcode
import com.google.mlkit.vision.codescanner.GmsBarcodeScannerOptions
import com.google.mlkit.vision.codescanner.GmsBarcodeScanning
import net.hegai.code.core.HubLink
import net.hegai.code.core.HubUrl
import net.hegai.code.core.Pairing

/**
 * Phone sign-in by QR (docs/PHONE-PAIRING.md): scan the code the web shows (Google's system scanner — no camera
 * permission, the app sees no image) or type the server address and the short code.
 */
@Composable fun scanPairingQr(model: HubViewModel, onProblem: (String?) -> Unit): () -> Unit {
    val context = LocalContext.current
    return {
        onProblem(null)
        val options = GmsBarcodeScannerOptions.Builder().setBarcodeFormats(Barcode.FORMAT_QR_CODE).enableAutoZoom().build()
        GmsBarcodeScanning.getClient(context, options).startScan()
            .addOnSuccessListener { barcode ->
                val link = barcode.rawValue?.let(HubLink::parseLink)
                when {
                    link == null -> onProblem("Это не QR-код Hegai Code. Откройте «Подключить телефон» на компьютере.")
                    link.pair != null -> model.startPairing(link.hub, link.pair, null)
                    else -> model.proposeHub(barcode.rawValue.orEmpty())
                }
            }
            .addOnCanceledListener { }
            .addOnFailureListener { onProblem("Сканер недоступен: на этом телефоне нет сервисов Google Play или нет доступа к камере. Нажмите «Ввести код» и введите адрес сервера и код с экрана компьютера.") }
    }
}

/** «Ввести код»: server address + the short code from the web. */
@Composable fun PairingCodeDialog(model: HubViewModel, dismiss: () -> Unit) {
    val current by model.hubBase.collectAsStateWithLifecycle()
    var address by rememberSaveable { mutableStateOf(HubUrl.label(current)) }
    var code by rememberSaveable { mutableStateOf("") }
    val hub = HubLink.parse(address)
    val ready = hub != null && Pairing.normalizeCode(code) != null
    AlertDialog(onDismissRequest = dismiss,
        title = { Text("Ввести код") },
        text = {
            Column(verticalArrangement = Arrangement.spacedBy(12.dp)) {
                Text("На компьютере, где вы уже вошли, откройте «Подключить телефон» и введите то, что на экране.", style = MaterialTheme.typography.bodyMedium)
                OutlinedTextField(address, { address = it.take(2048) }, Modifier.fillMaxWidth(), label = { Text("Адрес сервера") }, singleLine = true,
                    keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Uri))
                OutlinedTextField(code, { code = it.take(12) }, Modifier.fillMaxWidth(), label = { Text("Код") }, placeholder = { Text("XXXX-XXXX") }, singleLine = true,
                    keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Ascii, capitalization = androidx.compose.ui.text.input.KeyboardCapitalization.Characters))
            }
        },
        confirmButton = { TextButton({ model.startPairing(hub!!, null, code); dismiss() }, enabled = ready) { Text("Продолжить") } },
        dismissButton = { TextButton(dismiss) { Text("Отмена") } })
}

/** A pairing link opened from outside (`ccremote://connect?hub=…&pair=…`): asks before claiming. */
@Composable fun PairLinkDialog(model: HubViewModel, signedIn: Boolean) {
    val link by model.pairLink.collectAsStateWithLifecycle()
    val current by model.hubBase.collectAsStateWithLifecycle()
    val l = link ?: return
    AlertDialog(onDismissRequest = { model.dismissPairLink() },
        title = { Text("Войти на сервер ${HubUrl.label(l.hub)}?", fontWeight = FontWeight.SemiBold) },
        text = {
            Column(verticalArrangement = Arrangement.spacedBy(12.dp)) {
                Text("Вход подтверждается на компьютере: там появится номер, который нужно сверить.", style = MaterialTheme.typography.bodyMedium)
                if (signedIn) Text("Сервер будет добавлен к вашим серверам. Вход на ${HubUrl.label(current)} сохранится.", style = MaterialTheme.typography.bodyMedium)
            }
        },
        confirmButton = { TextButton({ model.startPairing(l.hub, l.secret, null) }) { Text("Войти") } },
        dismissButton = { TextButton({ model.dismissPairLink() }) { Text("Отмена") } })
}

/** Full-screen state of a pairing: claiming, waiting for the computer's «Подключить», or a readable failure. */
@Composable fun PairingScreen(model: HubViewModel, phase: HubViewModel.PairingPhase) {
    Column(Modifier.fillMaxSize().safeDrawingPadding().verticalScroll(rememberScrollState()).padding(horizontal = 24.dp, vertical = 32.dp),
        verticalArrangement = Arrangement.spacedBy(16.dp, Alignment.CenterVertically), horizontalAlignment = Alignment.CenterHorizontally) {
        Text("Сервер ${HubUrl.label(phase.hub)}", style = MaterialTheme.typography.titleMedium, color = MaterialTheme.colorScheme.onSurfaceVariant)
        when (phase) {
            is HubViewModel.PairingPhase.Claiming -> {
                LinearProgressIndicator(Modifier.fillMaxWidth())
                Text("Подключаемся…", style = MaterialTheme.typography.bodyLarge)
            }
            is HubViewModel.PairingPhase.Waiting -> {
                if (phase.accountName.isNotBlank() || phase.emailMasked.isNotBlank())
                    Text(listOf(phase.accountName, phase.emailMasked).filter { it.isNotBlank() }.joinToString(" · "), style = MaterialTheme.typography.titleLarge, textAlign = TextAlign.Center)
                Text(phase.matchNumber, fontSize = 96.sp, fontWeight = FontWeight.Bold, color = MaterialTheme.colorScheme.primary)
                Text("Подтвердите на компьютере", style = MaterialTheme.typography.titleMedium, textAlign = TextAlign.Center)
                Text("Сверьте номер на экране компьютера и нажмите «Подключить».", style = MaterialTheme.typography.bodyMedium, color = MaterialTheme.colorScheme.onSurfaceVariant, textAlign = TextAlign.Center)
                LinearProgressIndicator(Modifier.fillMaxWidth())
            }
            is HubViewModel.PairingPhase.Failed ->
                Text(phase.message, color = MaterialTheme.colorScheme.error, style = MaterialTheme.typography.bodyLarge, textAlign = TextAlign.Center)
        }
        OutlinedButton({ model.cancelPairing() }, Modifier.fillMaxWidth().heightIn(min = 56.dp)) {
            Text(if (phase is HubViewModel.PairingPhase.Failed) "Назад" else "Отмена", style = MaterialTheme.typography.titleSmall)
        }
    }
}
