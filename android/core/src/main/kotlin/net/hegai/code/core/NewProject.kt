package net.hegai.code.core

/** The «Создать проект» form: what the agent accepts (`projects.create`), and why «Создать» may be grey. */
object NewProject {
    private val folder = Regex("[a-z0-9][a-z0-9._-]{0,63}")

    /** The folder name the agent will get: always lower case. */
    fun folderName(raw: String): String = raw.trim().lowercase()

    /** The person typed capitals: they are folded, and the form says so. */
    fun foldsCase(raw: String): Boolean = raw.trim() != raw.trim().lowercase()

    /** Why the form cannot be sent yet, in words; null when it can. */
    fun blocker(machineChosen: Boolean, rawName: String, repository: String): String? = when {
        !machineChosen -> "Выберите машину"
        rawName.isBlank() -> "Введите имя папки"
        !folder.matches(folderName(rawName)) -> "Имя папки: только латинские буквы, цифры, дефис, точка и подчёркивание; начинается с буквы или цифры"
        repository.isNotBlank() && !repository.trim().startsWith("https://") -> "Адрес репозитория должен начинаться с https://"
        else -> null
    }
}
