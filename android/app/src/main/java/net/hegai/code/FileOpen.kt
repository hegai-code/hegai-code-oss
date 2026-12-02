package net.hegai.code

import android.app.Application
import android.content.ActivityNotFoundException
import android.content.ClipData
import android.content.Intent
import android.widget.Toast
import androidx.compose.material3.*
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.runtime.*
import androidx.compose.ui.Modifier
import androidx.compose.ui.unit.dp
import androidx.core.content.FileProvider
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import kotlinx.coroutines.*
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.sync.Semaphore
import kotlinx.coroutines.sync.withPermit
import kotlinx.serialization.json.*
import net.hegai.code.core.*
import java.io.File
import java.io.FileOutputStream

/** `total` 0: size not known yet (indeterminate bar). */
data class FileOpenProgress(val name: String, val done: Long, val total: Long)

/**
 * Opens a file an answer LINKED on the session machine (spec «file links»): images and .md go to the
 * existing `fs.peek` preview, everything else is read by `fs.download` windows into the app cache and
 * handed to the system (`FileProvider` + `ACTION_VIEW` through a chooser; no viewer → `ACTION_SEND`).
 * The agent's own limits stay the only access check; this class never widens them.
 */
class FileOpener(
    private val app: Application,
    private val scope: CoroutineScope,
    private val rpc: suspend (machineId: String, method: String, params: JsonObject) -> JsonObject,
    /** A private (E2EE) machine: its files never rest on the phone's disk (docs/E2EE.md), so no download and no chip. */
    private val isPrivate: (machineId: String) -> Boolean = { false },
    /** The active profile's id: opened files live in `opened/<profile>/<machine>`, so switching profiles keeps each one's files. */
    private val profile: () -> String = { "-" },
    private val now: () -> Long = System::currentTimeMillis,
) {
    private val _progress = MutableStateFlow<FileOpenProgress?>(null)
    val progress: StateFlow<FileOpenProgress?> = _progress
    private val _preview = MutableStateFlow<PreviewKey?>(null)
    val preview: StateFlow<PreviewKey?> = _preview
    private var job: Job? = null
    private var jobMachine: String? = null
    private var seq = 0
    // id -> (exists, at). Successes and FINAL refusals only; a timeout / drop is asked again. Capped (LRU).
    private val probes = object : LinkedHashMap<String, Pair<Boolean, Long>>(64, 0.75f, true) {
        override fun removeEldestEntry(eldest: MutableMap.MutableEntry<String, Pair<Boolean, Long>>?) = size > 200
    }
    private val gate = Semaphore(2)

    fun cachedProbe(key: PreviewKey): Boolean? = probes[key.id]?.takeIf { now() - it.second < PROBE_MS }?.first

    /** One byte of the file: the chip under an answer exists only when this passes (no file / outside the folder → no chip). */
    suspend fun probe(key: PreviewKey): Boolean {
        if (isPrivate(key.machineId)) return false
        cachedProbe(key)?.let { return it }
        val ok = gate.withPermit {
            try { window(key, "fs.download", 0, 1); true }
            catch (e: CancellationException) { throw e }
            catch (e: Exception) {
                // Hidden for good only when the agent said so; a timeout / reconnect / «not created yet» is retried on the next `ready`.
                if (FINAL_REFUSAL.containsMatchIn(e.message.orEmpty())) false else return@withPermit null
            }
        } ?: return false
        probes[key.id] = ok to now()
        return ok
    }

    fun closePreview() { _preview.value = null }
    fun cancel() { job?.cancel() }

    /** A machine turned private (or its key arrived): what was opened from it while public does not stay on disk. */
    fun purgeMachines(ids: Collection<String>) {
        if (ids.isEmpty()) return
        if (jobMachine in ids) job?.cancel()
        scope.launch(Dispatchers.IO) { ids.forEach { machineDir(it).deleteRecursively() } }
    }

    /** A profile is forgotten: nothing of its files stays in the cache. */
    fun purgeProfile(profileId: String) {
        job?.cancel()
        scope.launch(Dispatchers.IO) { profileDir(profileId).deleteRecursively() }
    }

    private fun profileDir(profileId: String) = File(File(app.cacheDir, OPENED), profileId.replace(Regex("[^A-Za-z0-9_-]"), "_").take(80).ifEmpty { "_" })
    private fun machineDir(machineId: String) = File(profileDir(profile()), machineId.replace(Regex("[^A-Za-z0-9_-]"), "_").take(80).ifEmpty { "_" })

    fun open(key: PreviewKey) {
        job?.cancel()
        val id = ++seq
        val name = PreviewPaths.fileName(key.path)
        jobMachine = key.machineId
        job = scope.launch {
            _progress.value = FileOpenProgress(name, 0, 0)
            try {
                val peekable = FileLinks.isPeekable(key.path) && try {
                    // Only to learn the agent's refusal in words; the preview itself is the existing store.
                    window(key, "fs.peek", 0, 1); true
                } catch (e: CancellationException) { throw e }
                catch (e: Exception) {
                    // Over the preview limit: not an error, the file is downloaded like any other.
                    if (e.message.orEmpty().contains("too large to preview", ignoreCase = true)) false else throw e
                }
                if (peekable) _preview.value = key
                else if (isPrivate(key.machineId)) Toast.makeText(app, PRIVATE_MACHINE, Toast.LENGTH_LONG).show()
                else {
                    val file = download(key, name)
                    // Turned private while the bytes travelled: they do not stay, and nothing is shown.
                    if (isPrivate(key.machineId)) {
                        withContext(NonCancellable + Dispatchers.IO) { file.parentFile?.deleteRecursively() }
                        Toast.makeText(app, PRIVATE_MACHINE, Toast.LENGTH_LONG).show()
                    } else launchViewer(file)
                }
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                val message = e.message.orEmpty()
                Toast.makeText(app, if (message == PRIVATE_MACHINE) message else FileLinks.errorMessage(message, key.path), Toast.LENGTH_LONG).show()
            } finally { if (seq == id) _progress.value = null }
        }
    }

    private suspend fun window(key: PreviewKey, method: String, offset: Long, length: Int): DownloadWindow {
        val r = rpc(key.machineId, method, buildJsonObject { put("cwd", key.cwd); put("path", key.path); put("offset", offset); put("length", length) })
        val bytes = (r["bytes"] as? JsonPrimitive)?.intOrNull ?: throw PreviewReadException("bad window")
        val data = withContext(Dispatchers.Default) { android.util.Base64.decode(r.string("data").orEmpty(), android.util.Base64.DEFAULT) }
        return DownloadWindow(
            offset = (r["offset"] as? JsonPrimitive)?.longOrNull ?: -1, bytes = bytes,
            size = (r["size"] as? JsonPrimitive)?.longOrNull ?: -1, mtime = (r["mtime"] as? JsonPrimitive)?.doubleOrNull ?: Double.NaN,
            eof = (r["eof"] as? JsonPrimitive)?.booleanOrNull ?: false, data = data,
        )
    }

    /** Windows into `cache/opened/<profile>/<machine>/<stamp>-<uuid>/<name>`; a file that changes under the read is read again once.
     *  Earlier downloads stay while a viewer may still read them (its URI grant outlives our tap) and go after an hour. */
    private suspend fun download(key: PreviewKey, name: String): File {
        val root = machineDir(key.machineId)
        withContext(Dispatchers.IO) {
            val stale = now() - STALE_MS
            root.listFiles()?.forEach { d -> if ((d.name.substringBefore('-').toLongOrNull() ?: 0L) < stale) d.deleteRecursively() }
        }
        for (attempt in 0..1) {
            // The time for the hourly sweep, a random tail so a cancelled download's cleanup never hits its replacement's folder.
            val dir = File(root, "${now()}-${java.util.UUID.randomUUID()}")
            val file = File(dir, safeName(name))
            try {
                withContext(Dispatchers.IO) { dir.mkdirs() }
                val sink = withContext(Dispatchers.IO) { FileOutputStream(file) }
                try {
                    val assembler = DownloadAssembler(sink)
                    while (!assembler.done) {
                        val (offset, length) = assembler.next()
                        if (isPrivate(key.machineId)) throw DownloadException(PRIVATE_MACHINE)
                        val part = window(key, "fs.download", offset, length)
                        withContext(Dispatchers.IO) { assembler.accept(part) }
                        _progress.value = FileOpenProgress(name, assembler.written, assembler.size)
                    }
                } finally { withContext(NonCancellable + Dispatchers.IO) { sink.close() } }
                return file
            } catch (e: FileChangedException) {
                withContext(NonCancellable + Dispatchers.IO) { dir.deleteRecursively() }
                if (attempt == 1) throw e
            } catch (e: Throwable) {
                withContext(NonCancellable + Dispatchers.IO) { dir.deleteRecursively() }
                throw e
            }
        }
        throw DownloadException("file changed while reading")
    }

    /** A file name the cache accepts: no separators, at most 120 UTF-8 BYTES (ENAMETOOLONG), the extension kept. */
    private fun safeName(name: String): String {
        val clean = name.map { if (it in "\\/:*?\"<>|" || it.code < 32) '_' else it }.joinToString("").trim().ifEmpty { "file" }
        if (clean.toByteArray(Charsets.UTF_8).size <= 120) return clean
        val dot = clean.lastIndexOf('.')
        val ext = if (dot > 0 && clean.length - dot <= 12) clean.substring(dot) else ""
        var base = clean.removeSuffix(ext)
        while (base.length > 1 && (base + ext).toByteArray(Charsets.UTF_8).size > 120) base = base.substring(0, base.offsetByCodePoints(base.length, -1))
        return base + ext
    }

    private fun launchViewer(file: File) {
        val uri = FileProvider.getUriForFile(app, "${app.packageName}.files", file)
        val mime = FileLinks.mime(file.name)
        val view = Intent(Intent.ACTION_VIEW).apply {
            setDataAndType(uri, mime); clipData = ClipData.newRawUri(file.name, uri)
            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
        }
        val canView = view.resolveActivity(app.packageManager) != null
        val send = Intent(Intent.ACTION_SEND).apply {
            type = mime; putExtra(Intent.EXTRA_STREAM, uri); clipData = ClipData.newRawUri(file.name, uri)
            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
        }
        val chooser = Intent.createChooser(if (canView) view else send, file.name).addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
        // From the application context: the tap's Activity may be gone (rotation) by the time the download ends.
        chooser.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        try { app.startActivity(chooser) }
        catch (e: ActivityNotFoundException) { Toast.makeText(app, "Не удалось открыть файл: нет подходящего приложения", Toast.LENGTH_LONG).show() }
    }

    private companion object {
        const val PROBE_MS = 300_000L
        const val STALE_MS = 3_600_000L
        const val OPENED = "opened"
        const val PRIVATE_MACHINE = "Файл с приватной машины на телефон не сохраняется — откройте его на компьютере."
        val FINAL_REFUSAL = Regex("ENOENT|not found|no such file|is a directory|EISDIR|escapes working directory|outside|Read-only workspace access", RegexOption.IGNORE_CASE)
    }
}

val LocalFileLinks = staticCompositionLocalOf<((String) -> Unit)?> { null }

/** The tap handler for file links of THIS session; null on a screen without machine + folder (then a link is plain text). */
@Composable fun rememberFileLinkHandler(state: HubState, model: HubViewModel?): ((String) -> Unit)? {
    val target = state.target ?: return null
    if (model == null || target.cwd.isBlank() || model.previewScope() == null) return null
    return remember(model, target.machineId, target.cwd) {
        { path: String ->
            val scope = model.previewScope()
            if (scope != null) model.fileOpener.open(PreviewKey(scope, target.machineId, target.cwd, path))
        }
    }
}

/** Progress of a running download and the preview of a tapped image / .md link. */
@Composable fun FileOpenDialogs(model: HubViewModel) {
    val progress by model.fileOpener.progress.collectAsStateWithLifecycle()
    val preview by model.fileOpener.preview.collectAsStateWithLifecycle()
    progress?.let { p ->
        AlertDialog(onDismissRequest = model.fileOpener::cancel,
            title = { Text("Открываем файл") },
            text = { Column {
                Text(p.name, maxLines = 2)
                if (p.total > 0) LinearProgressIndicator({ (p.done.toFloat() / p.total).coerceIn(0f, 1f) }, Modifier.fillMaxWidth().padding(top = 12.dp))
                else LinearProgressIndicator(Modifier.fillMaxWidth().padding(top = 12.dp))
                if (p.total > 0) Text("%.1f из %.1f МБ".format(p.done / 1048576.0, p.total / 1048576.0), Modifier.padding(top = 8.dp), style = MaterialTheme.typography.bodySmall)
            } },
            confirmButton = { TextButton(model.fileOpener::cancel) { Text("Отмена") } })
    }
    preview?.let { key -> FileLinkPreview(key, model.previews, model.fileOpener, model.fileOpener::closePreview) }
}
