package net.hegai.code

import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.outlined.Check
import androidx.compose.material.icons.outlined.Close
import androidx.compose.material.icons.outlined.KeyboardArrowDown
import androidx.compose.material.icons.outlined.KeyboardArrowRight
import androidx.compose.ui.Alignment
import androidx.compose.runtime.saveable.listSaver
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.role
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.semantics.stateDescription
import androidx.compose.ui.text.SpanStyle
import androidx.compose.ui.text.buildAnnotatedString
import androidx.compose.ui.text.withStyle
import androidx.compose.ui.text.style.TextOverflow
import kotlinx.coroutines.delay
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Modifier
import androidx.compose.ui.unit.dp
import kotlinx.coroutines.launch
import kotlinx.serialization.json.*
import net.hegai.code.core.*

/** A child talks in its own read-only transcript, never as the parent's answer. */
@OptIn(ExperimentalMaterial3Api::class)
@Composable fun SubagentPanel(state: HubState, model: HubViewModel) {
    val target = state.target ?: return
    if (target.sessionId == null) return
    // Saveable: the panel is a lazy item, and scrolling it away must not fold it back.
    var expanded by rememberSaveable(target.key) { mutableStateOf(false) }
    var selected by remember(target.key) { mutableStateOf<Subagent?>(null) }
    // Retained history still offers a transcript after the live run disappears.
    val history = remember(state.messages) { state.messages.flatMap { it.blocks }.filter {
        it.kind == "tool_use" && it.name in listOf("Agent", "Task", "spawn_agent") && it.id != null
    }.map { block ->
        val input = block.input as? JsonObject
        Subagent(block.id!!, input?.string("subagent_type") ?: input?.string("agent_type") ?: "Агент",
            input?.string("description") ?: input?.string("message")?.take(200) ?: "Помощник", "history", 0.0, toolUseId = block.id)
    } }
    val agents = state.subagents + history.filter { h -> state.subagents.none { it.toolUseId == h.toolUseId || it.id == h.id } }
    if (agents.isEmpty()) return
    val scope = rememberCoroutineScope()
    var stopping by remember { mutableStateOf<String?>(null) }
    var error by remember { mutableStateOf<String?>(null) }
    val open = rememberSaveable(target.key, saver = listSaver(
        save = { m -> m.filterValues { it }.keys.toList() },
        restore = { ks -> mutableStateMapOf<String, Boolean>().apply { ks.forEach { put(it, true) } } },
    )) { mutableStateMapOf<String, Boolean>() }
    val running = agents.count { it.status == "running" }
    val failed = agents.count { it.status == "failed" }
    // The clock only ticks while a running row is on screen.
    var now by remember { mutableLongStateOf(System.currentTimeMillis()) }
    LaunchedEffect(expanded, running > 0) {
        now = System.currentTimeMillis()
        while (expanded && running > 0) { delay(1000); now = System.currentTimeMillis() }
    }
    val errorColor = MaterialTheme.colorScheme.error
    Column(Modifier.fillMaxWidth().padding(top = 12.dp)) {
        Row(Modifier.fillMaxWidth().heightIn(min = 48.dp)
            .semantics { role = Role.Button; stateDescription = if (expanded) "развёрнуто" else "свёрнуто" }
            .clickable { expanded = !expanded }.padding(horizontal = 4.dp),
            verticalAlignment = Alignment.CenterVertically) {
            Text(buildAnnotatedString {
                append("Помощники · ${agents.size}")
                if (running > 0) append(" · работают $running")
                if (failed > 0) { append(" · "); withStyle(SpanStyle(color = errorColor)) { append("ошибка $failed") } }
            }, Modifier.weight(1f), style = MaterialTheme.typography.labelLarge, maxLines = 1, overflow = TextOverflow.Ellipsis)
            Icon(if (expanded) Icons.Outlined.KeyboardArrowDown else Icons.Outlined.KeyboardArrowRight, if (expanded) "Свернуть" else "Развернуть",
                Modifier.size(18.dp), tint = MaterialTheme.colorScheme.onSurfaceVariant)
        }
        if (expanded) agents.forEach { agent ->
            val rowKey = agent.toolUseId ?: agent.id
            val isOpen = open[rowKey] == true
            Column(Modifier.fillMaxWidth()) {
                Row(Modifier.fillMaxWidth().heightIn(min = 48.dp)
                    .semantics { role = Role.Button; stateDescription = statusWord(agent.status) + ", " + if (isOpen) "развёрнуто" else "свёрнуто" }
                    .clickable { open[rowKey] = !isOpen }.padding(horizontal = 4.dp),
                    verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                    when (agent.status) {
                        "running" -> Box(Modifier.size(8.dp).background(MaterialTheme.colorScheme.primary, CircleShape))
                        "completed" -> Icon(Icons.Outlined.Check, null, Modifier.size(14.dp), tint = MaterialTheme.colorScheme.primary)
                        "failed" -> Icon(Icons.Outlined.Close, null, Modifier.size(14.dp), tint = errorColor)
                        else -> Box(Modifier.size(8.dp).background(MaterialTheme.colorScheme.outline, CircleShape))
                    }
                    Text(agent.description, Modifier.weight(1f, fill = false), style = MaterialTheme.typography.bodyMedium, maxLines = 1, overflow = TextOverflow.Ellipsis)
                    val step = agent.lastAction?.takeIf { agent.status == "running" && !isOpen }
                    if (step != null) Text(step, Modifier.weight(1f), style = MaterialTheme.typography.bodySmall,
                        color = MaterialTheme.colorScheme.onSurfaceVariant.copy(alpha = 0.7f), maxLines = 1, overflow = TextOverflow.Ellipsis)
                    else Spacer(Modifier.weight(1f))
                    // A finished helper without an end time has no honest clock.
                    val end = if (agent.status == "running") now else agent.endedAt?.toLong()
                    if (agent.startedAt > 0 && end != null) {
                        val sec = ((end - agent.startedAt.toLong()) / 1000).coerceAtLeast(0)
                        Text("%d:%02d".format(sec / 60, sec % 60), style = MaterialTheme.typography.labelSmall, color = MaterialTheme.colorScheme.onSurfaceVariant, maxLines = 1)
                    }
                    Icon(if (isOpen) Icons.Outlined.KeyboardArrowDown else Icons.Outlined.KeyboardArrowRight, null, Modifier.size(18.dp),
                        tint = MaterialTheme.colorScheme.onSurfaceVariant)
                }
                if (isOpen) Column(Modifier.fillMaxWidth().padding(start = 22.dp, end = 4.dp, bottom = 8.dp)) {
                    val cost = listOfNotNull(agent.kind, agent.model,
                        agent.toolUses?.let { "$it ${callsWord(it)}" }, agent.tokens?.takeIf { it > 0 }?.let { "${if (it >= 1000) "${(it + 500) / 1000}k" else "$it"} токенов" },
                        statusWord(agent.status))
                    Text(cost.joinToString(" · "), style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
                    agent.lastAction?.let { Text(it, Modifier.padding(top = 8.dp), style = MaterialTheme.typography.bodyMedium) }
                    (agent.steps.ifEmpty { agent.recent }).forEach { Text(it, style = MaterialTheme.typography.bodySmall) }
                    agent.summary?.let { Markdown(it) }
                    Row {
                        TextButton({ selected = agent }) { Text("Открыть разговор") }
                        if (agent.status == "running") TextButton({ stopping = agent.id; scope.launch {
                            try { model.rpc(target.machineId, "run.stopSubagent", buildJsonObject { put("sessionId", target.sessionId); put("id", agent.id) }) }
                            catch (e: Exception) { error = e.message } finally { stopping = null }
                        } }, enabled = stopping == null && state.canSend) { Text("Остановить") }
                    }
                }
            }
        }
        ErrorNote(error)
    }
    selected?.let { agent ->
        var lines by remember(agent.id) { mutableStateOf<List<ChatLine>?>(null) }
        var failure by remember(agent.id) { mutableStateOf<String?>(null) }
        var attempt by remember(agent.id) { mutableIntStateOf(0) }
        LaunchedEffect(agent.id, attempt) {
            try {
                val response = model.rpc(target.machineId, "session.subagent", buildJsonObject {
                    put("sessionId", target.sessionId); put("cwd", target.cwd); put("source", target.source); put("toolChars", 4000)
                    agent.toolUseId?.let { put("toolUseId", it) }; if (agent.status != "history") put("id", agent.id)
                })
                lines = historyLines(wireJson.decodeFromJsonElement<List<HistoryMessage>>(response["messages"] ?: JsonArray(emptyList()))); failure = null
            } catch (e: Exception) { failure = e.message }
        }
        ModalBottomSheet(onDismissRequest = { selected = null }, sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true)) {
            LazyColumn(Modifier.fillMaxWidth().padding(horizontal = 20.dp), contentPadding = PaddingValues(bottom = 32.dp)) {
                item { Text(agent.description, style = MaterialTheme.typography.titleLarge); TextButton({ attempt++ }) { Text("Обновить") }; ErrorNote(failure) }
                if (lines == null && failure == null) item { CircularProgressIndicator() }
                items(lines.orEmpty().withIndex().toList(), key = { it.index }) { (_, line) ->
                    Column(Modifier.padding(vertical = 8.dp)) {
                        Text(if (line.role == "user") "Задача" else if (line.role == "assistant") "Помощник" else "Действия", style = MaterialTheme.typography.labelSmall)
                        Markdown(line.text.ifBlank { line.details })
                    }
                }
            }
        }
    }
}

/** «1 вызов», «3 вызова», «12 вызовов». */
private fun callsWord(n: Int): String {
    val d = n % 10; val h = n % 100
    return if (d == 1 && h != 11) "вызов" else if (d in 2..4 && h !in 12..14) "вызова" else "вызовов"
}

private fun statusWord(status: String): String = when (status) {
    "running" -> "работает"; "completed" -> "готово"; "failed" -> "ошибка"; "stopped" -> "остановлен"; else -> "из истории"
}
