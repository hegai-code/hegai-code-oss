package net.hegai.code

import android.net.Uri
import androidx.compose.foundation.*
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.ui.Modifier
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import androidx.compose.ui.unit.dp
import kotlinx.coroutines.launch
import kotlinx.serialization.json.*
import net.hegai.code.core.*

fun segment(value: String) = Uri.encode(value)
fun roleLabel(value: String?) = when(value) { "owner" -> "Владелец"; "manager" -> "Менеджер"; else -> "Участник" }

@Composable fun TeamScreen(state: HubState, model: HubViewModel) {
    val hubBase by model.hubBase.collectAsStateWithLifecycle()
    val clipboard = androidx.compose.ui.platform.LocalClipboardManager.current
    val context = androidx.compose.ui.platform.LocalContext.current
    var tab by rememberSaveable { mutableIntStateOf(0) }
    val workspace = state.viewer?.workspace ?: return
    val base = "/api/workspaces/${segment(workspace.workspaceId)}"
    var members by remember(workspace.workspaceId) { mutableStateOf<List<JsonObject>>(emptyList()) }
    var projects by remember(workspace.workspaceId) { mutableStateOf<List<JsonObject>>(emptyList()) }
    var events by remember(workspace.workspaceId) { mutableStateOf<List<JsonObject>>(emptyList()) }
    var error by remember { mutableStateOf<String?>(null) }
    var loading by remember { mutableStateOf(false) }
    var invitation by remember { mutableStateOf<JsonObject?>(null) }
    var email by rememberSaveable { mutableStateOf("") }
    var invitedTelegram by remember { mutableStateOf<String?>(null) }
    val publicConfig by model.publicConfig.collectAsStateWithLifecycle()
    // A cold start with a saved session skips the sign-in screen, the only other place that loads it.
    LaunchedEffect(Unit) { if (model.publicConfig.value == null) model.refreshPublicConfig() }
    // «@username» works only where Telegram sign-in is on, on a self-hosted hub (as in the web client).
    val telegramInvites = publicConfig?.let { it.edition == "external" && it.telegram } == true
    val inviteTarget = InviteTarget.parse(email).takeIf { it !is InviteTarget.Telegram || telegramInvites }
    var inviteRole by rememberSaveable { mutableStateOf("member") }
    var publish by remember { mutableStateOf(false) }
    var member by remember { mutableStateOf<JsonObject?>(null) }
    var remove by remember { mutableStateOf<JsonObject?>(null) }
    var roleChange by remember { mutableStateOf<Pair<JsonObject, String>?>(null) }
    var removePerson by remember { mutableStateOf<JsonObject?>(null) }
    var leave by remember { mutableStateOf(false) }
    var invitationToken by rememberSaveable { mutableStateOf("") }
    var adminName by rememberSaveable { mutableStateOf("") }
    var assignmentTarget by remember { mutableStateOf("") }
    val scope = rememberCoroutineScope()
    val owner = workspace.role == "owner"
    suspend fun reload() {
        loading = true
        try { when(tab) {
            1 -> members = model.api("$base/members").rows("members")
            2 -> projects = model.api("$base/projects").rows("projects")
            3 -> events = model.api("$base/audit").rows("events")
        }; error = null } catch(e: Exception) { error = e.message } finally { loading = false }
    }
    LaunchedEffect(tab, workspace.workspaceId) { reload() }
    Column(Modifier.fillMaxSize()) {
        ScrollableTabRow(tab, edgePadding = 12.dp) { listOf("Обзор", "Люди", "Проекты", "Аудит").forEachIndexed { i, name -> Tab(tab == i, { tab = i }, text = { Text(name) }) } }
        LazyColumn(Modifier.fillMaxSize().padding(horizontal = 20.dp), contentPadding = PaddingValues(bottom = 24.dp)) {
            item { ErrorNote(error); if (loading) LinearProgressIndicator(Modifier.fillMaxWidth()) }
            when(tab) {
                0 -> {
                    item { Section(workspace.name) {
                        ValueRow("Ваша роль", roleLabel(workspace.role))
                        ValueRow("Подключённых машин", state.machines.count { it.online }.toString())
                        ValueRow("Активных сессий", state.runs.count { it.state == "working" }.toString())
                        if (!owner && workspace.kind != "personal") TextButton({ leave = true }) { Text("Покинуть команду", color = MaterialTheme.colorScheme.error) }
                    } }
                    items(state.machines) { machine -> Section(machine.machine.name) {
                        Text(if (machine.online) "В сети" else "Не в сети")
                        machine.sessions.take(5).forEach { session -> Text(shown(session.title), style = MaterialTheme.typography.bodyMedium) }
                    } }
                    item { Section("Принять приглашение") {
                        OutlinedTextField(invitationToken, { invitationToken = it }, label = { Text("Код приглашения") }, modifier = Modifier.fillMaxWidth())
                        Button({ scope.launch { runCatching {
                            model.api("/api/invitations/accept", "POST", buildJsonObject { put("token", invitationToken.trim()) })
                        }.onSuccess { invitationToken = ""; model.retry() }.onFailure { error = it.message } } }, enabled = invitationToken.isNotBlank()) { Text("Присоединиться") }
                    } }
                    if (state.viewer?.platformAdmin == true) item { Section("Создать рабочее пространство") {
                        OutlinedTextField(adminName, { adminName = it }, label = { Text("Название") }, modifier = Modifier.fillMaxWidth())
                        Button({ scope.launch { runCatching { model.api("/api/admin/workspaces", "POST", buildJsonObject { put("name", adminName.trim()) }) }.onSuccess { adminName = ""; model.retry() }.onFailure { error = it.message } } }, enabled = adminName.isNotBlank()) { Text("Создать") }
                    } }
                }
                1 -> {
                    if (owner) item { Section("Пригласить участника") {
                        OutlinedTextField(email, { email = it }, label = { Text(if (telegramInvites) "E-mail или @telegram" else "E-mail") }, singleLine = true, modifier = Modifier.fillMaxWidth(),
                            isError = email.isNotBlank() && inviteTarget == null,
                            supportingText = { if (email.isNotBlank() && inviteTarget == null) Text(if (telegramInvites) "Введите e-mail или @username в Telegram" else "Введите корректный e-mail") })
                        listOf("member", "manager").filter { !workspace.selfServe || it == "member" }.forEach { value -> RadioRow(roleLabel(value), inviteRole == value) { inviteRole = value } }
                        Button({ val target = inviteTarget ?: return@Button; scope.launch { runCatching {
                            model.api("$base/invitations", "POST", buildJsonObject {
                                when (target) { is InviteTarget.Email -> put("email", target.email); is InviteTarget.Telegram -> put("telegram", target.username) }
                                put("role", inviteRole)
                            })
                        }.onSuccess { invitation = it; invitedTelegram = (target as? InviteTarget.Telegram)?.username; email = ""; error = null }.onFailure { error = it.message } } }, enabled = inviteTarget != null) { Text("Создать приглашение") }
                        invitation?.let { value ->
                            val tg = invitedTelegram
                            val bot = value.string("botUrl")?.takeIf { it.isNotBlank() }
                            val setup = value.string("setupUrl")?.takeIf { it.isNotBlank() }
                            val text = if (tg != null) "Откройте приложение Hegai Code → «Свой сервер» → ${HubUrl.label(hubBase)} → «Войти через Telegram»" + (bot?.let { " ($it)" } ?: "")
                                else InviteLink.build(hubBase, value.string("token"), setup)
                            if (text == null) Text("Приглашение создано") else {
                                SelectionContainer { Text(text, fontFamily = if (tg != null) null else HegaiTokens.Mono, style = MaterialTheme.typography.bodyMedium) }
                                Text(when {
                                    tg != null -> "Письмо не уходит. Человек должен войти через Telegram с именем @$tg; приглашение действует 7 дней."
                                    setup != null -> "Ссылка одноразовая: по ней человек задаст пароль и код аутентификатора и сразу попадёт в команду. Письмо сервер не отправляет — перешлите ссылку сами."
                                    else -> "Ссылка одноразовая: человек входит с той же почтой и попадает в команду. Письмо сервер не отправляет — перешлите ссылку сами."
                                }, style = MaterialTheme.typography.bodyMedium)
                                Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                                    OutlinedButton({ clipboard.setText(androidx.compose.ui.text.AnnotatedString(text)) }) { Text(if (tg != null) "Скопировать текст" else "Скопировать") }
                                    OutlinedButton({ context.startActivity(android.content.Intent.createChooser(android.content.Intent(android.content.Intent.ACTION_SEND).setType("text/plain").putExtra(android.content.Intent.EXTRA_TEXT, text), null)) }) { Text("Поделиться") }
                                }
                            }
                        }
                    } }
                    items(members) { person -> ListItem(headlineContent = { Text(personName(person)) }, supportingContent = { Text(listOfNotNull(person.string("email"), roleLabel(person.string("role"))).joinToString(" · ")) }, modifier = Modifier.clickable(enabled = owner && person.string("role") != "owner") { member = person }) }
                }
                2 -> {
                    if (owner) item { Button({ publish = true }, Modifier.padding(vertical = 16.dp)) { Text("Открыть доступ к проекту") } }
                    items(projects) { project -> Section(project.string("name") ?: "Проект") {
                        Text(project.string("root").orEmpty(), fontFamily = HegaiTokens.Mono, style = MaterialTheme.typography.bodyMedium)
                        ValueRow("Доступ", if (project.string("access") == "control") "Можно работать" else "Просмотр")
                        if (owner) TextButton({ remove = project }) { Text("Закрыть доступ") }
                    } }
                }
                3 -> items(events) { event -> ListItem(headlineContent = { Text(event.string("action").orEmpty()) }, supportingContent = { Text("${event.string("actorName") ?: event.string("actorUserId")} · ${dateLabel(event.number("createdAt"))}\n${event.string("targetId").orEmpty()}") }) }
            }
            if (tab > 0) item { TextButton({ scope.launch { reload() } }) { Text("Обновить") } }
        }
    }
    member?.let { person -> AlertDialog(onDismissRequest = { member = null }, title = { Text(personName(person)) },
        text = { Column(Modifier.verticalScroll(rememberScrollState())) {
            listOf("member", "manager").filter { !workspace.selfServe || it != "manager" }.forEach { role ->
                RadioRow(roleLabel(role), person.string("role") == role) { if (person.string("role") != role) roleChange = person to role }
            }
            if (!workspace.selfServe && person.string("role") == "manager") {
                Text("Назначить участника менеджеру")
                members.filter { it.string("role") == "member" }.forEach { target -> RadioRow(personName(target), assignmentTarget == target.string("userId")) { assignmentTarget = target.string("userId").orEmpty() } }
                TextButton({ scope.launch { runCatching {
                    model.api("$base/assignments", "POST", buildJsonObject { put("managerUserId", person.string("userId")); put("targetKind", "member"); put("targetId", assignmentTarget) })
                }.onSuccess { member = null }.onFailure { error = it.message } } }, enabled = assignmentTarget.isNotBlank()) { Text("Назначить") }
            }
            TextButton({ removePerson = person }) { Text("Убрать из команды", color = MaterialTheme.colorScheme.error) }
        } }, confirmButton = { TextButton({ member = null }) { Text("Закрыть") } }) }
    roleChange?.let { (person, role) -> AlertDialog(onDismissRequest = { roleChange = null }, title = { Text("Изменить роль?") },
        text = { Text("${personName(person)}: ${roleLabel(person.string("role"))} → ${roleLabel(role)}.") },
        confirmButton = { TextButton({ roleChange = null; scope.launch {
            runCatching { model.api("$base/members/${segment(person.string("userId").orEmpty())}", "PATCH", buildJsonObject { put("role", role) }) }
                .onSuccess { member = null; reload() }.onFailure { error = it.message }
        } }) { Text("Изменить") } },
        dismissButton = { TextButton({ roleChange = null }) { Text("Отмена") } }) }
    removePerson?.let { person -> AlertDialog(onDismissRequest = { removePerson = null }, title = { Text("Убрать ${personName(person)} из команды?") },
        text = { Text("Человек потеряет доступ к проектам команды. Вернуться он сможет только по новому приглашению.") },
        confirmButton = { TextButton({ removePerson = null; scope.launch {
            runCatching { model.api("$base/members/${segment(person.string("userId").orEmpty())}", "DELETE") }
                .onSuccess { member = null; reload() }.onFailure { error = it.message }
        } }) { Text("Убрать", color = MaterialTheme.colorScheme.error) } },
        dismissButton = { TextButton({ removePerson = null }) { Text("Отмена") } }) }
    if (leave) AlertDialog(onDismissRequest = { leave = false }, title = { Text("Покинуть «${workspace.name}»?") },
        text = { Text("Вернуться можно только по новому приглашению.") },
        confirmButton = { TextButton({ leave = false; val me = state.viewer?.userId; if (me.isNullOrBlank()) { error = "Профиль ещё не загрузился — попробуйте ещё раз."; return@TextButton }; scope.launch {
            runCatching { model.api("$base/members/${segment(me)}", "DELETE") }
                .onSuccess { model.retry() }.onFailure { error = it.message }
        } }) { Text("Покинуть", color = MaterialTheme.colorScheme.error) } },
        dismissButton = { TextButton({ leave = false }) { Text("Отмена") } })
    if (publish) ShareProject(state, model, base, { publish = false }) { scope.launch { reload() } }
    remove?.let { project -> AlertDialog(onDismissRequest = { remove = null }, title = { Text("Закрыть доступ к проекту?") }, text = { Text("Файлы проекта сохранятся на машине владельца.") },
        confirmButton = { TextButton({ remove = null; scope.launch { runCatching { model.api("$base/projects/${segment(project.string("projectShareId").orEmpty())}", "DELETE"); reload() }.onFailure { error = it.message } } }) { Text("Закрыть доступ") } },
        dismissButton = { TextButton({ remove = null }) { Text("Отмена") } }) }
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable private fun ShareProject(state: HubState, model: HubViewModel, base: String, dismiss: () -> Unit, changed: () -> Unit) {
    var machineId by rememberSaveable { mutableStateOf("") }
    var root by rememberSaveable { mutableStateOf("") }
    var name by rememberSaveable { mutableStateOf("") }
    var access by rememberSaveable { mutableStateOf("view") }
    var error by remember { mutableStateOf<String?>(null) }
    var roots by remember { mutableStateOf<List<JsonObject>>(emptyList()) }
    var saving by remember { mutableStateOf(false) }
    val scope = rememberCoroutineScope()
    LaunchedEffect(machineId) { roots = emptyList(); if (machineId.isNotEmpty()) runCatching { model.rpc(machineId, "projects.list").rows("projects") }.onSuccess { roots = it } }
    ModalBottomSheet(onDismissRequest = dismiss) {
        Column(Modifier.fillMaxWidth().verticalScroll(rememberScrollState()).padding(24.dp)) {
            Text("Открыть доступ к проекту", style = MaterialTheme.typography.titleLarge)
            state.machines.filter { it.canControl }.forEach { m -> RadioRow(m.machine.name, machineId == m.machine.machineId) { machineId = m.machine.machineId; root = "" } }
            roots.forEach { project -> RadioRow(project.string("label") ?: project.string("cwd").orEmpty(), root == project.string("cwd")) { root = project.string("cwd").orEmpty(); name = project.string("label") ?: root.substringAfterLast('/') } }
            OutlinedTextField(root, { root = it }, label = { Text("Папка проекта") }, modifier = Modifier.fillMaxWidth())
            OutlinedTextField(name, { name = it }, label = { Text("Название") }, modifier = Modifier.fillMaxWidth())
            RadioRow("Только просмотр", access == "view") { access = "view" }; RadioRow("Можно работать", access == "control") { access = "control" }
            ErrorNote(error)
            Button({ scope.launch { saving = true; runCatching {
                model.api("$base/projects", "POST", buildJsonObject { put("machineId", machineId); put("root", root); put("name", name.trim()); put("access", access) })
            }.onSuccess { changed(); dismiss() }.onFailure { error = it.message }; saving = false } }, enabled = machineId.isNotBlank() && root.isNotBlank() && name.isNotBlank() && !saving) { Text("Открыть доступ") }
        }
    }
}
