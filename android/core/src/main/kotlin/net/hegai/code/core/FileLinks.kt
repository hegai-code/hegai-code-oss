package net.hegai.code.core

import java.io.OutputStream
import java.nio.ByteBuffer
import java.nio.charset.CodingErrorAction

/**
 * Links an agent writes into an answer that point at a FILE ON THE MACHINE (`[x](/home/a/b.pdf)`,
 * `content/README.md`, `file:///…`), not at a web page. Port of web `fileLinkTarget` /
 * `FILE_LINK_EXTENSIONS` (`web/src/render/filePaths.ts`) and ios `FileLinks`: the rules change together.
 * Spec: `.agent/SPEC.md` (file links), points 1, 3, 4.
 */
object FileLinks {
    /** Files a chat chip offers to open (never previewed inline). Disjoint from `PreviewPaths.extensions`. */
    val extensions = setOf(
        "mp4", "mov", "webm", "m4v", "mkv", "mp3", "wav", "m4a", "ogg", "flac",
        "pdf", "zip", "tar", "gz", "tgz", "7z", "csv", "tsv", "json", "txt", "log",
        "docx", "xlsx", "pptx", "doc", "xls", "ppt", "html", "svg", "psd", "key",
    )
    /** Roots of a POSIX filesystem: an absolute link starting elsewhere is a hub route (`/w/reports/…`, `/dl/…`). */
    private val roots = setOf(
        "home", "Users", "srv", "tmp", "root", "opt", "var", "mnt", "Volumes", "private", "etc", "usr",
        "workspace", "workspaces", "data", "media", "run", "Library", "Applications", "nix",
    )
    /** The most one download reads (`FS_CHUNK_BYTES` windows of base64 inside JSON). */
    const val MAX_BYTES = 64L * 1024 * 1024
    /** `shared/src/rpc.ts` FS_CHUNK_BYTES. */
    const val WINDOW_BYTES = 512 * 1024

    private val schemeRe = Regex("^[A-Za-z][A-Za-z0-9+.-]*:")
    private val lineTailRe = Regex("(?::\\d+){1,2}$")

    /** Extensions that make a bare `name.ext` (no `/`) a file: chips + peek + code/text. `example.com` is not one. */
    private val bareExtensions = extensions + PreviewPaths.extensions + setOf(
        "ts", "tsx", "js", "mjs", "cjs", "jsx", "py", "rb", "go", "rs", "swift", "kt", "kts", "java", "c", "h", "cpp",
        "sh", "bash", "zsh", "yml", "yaml", "toml", "ini", "conf", "env", "sql", "css", "scss", "xml", "txt", "log", "html", "htm",
    )
    private val winDriveRe = Regex("^[A-Za-z]:(?:[\\\\/]|%5[Cc])")
    private val bareLineRe = Regex("^[^/\\\\:#?]+\\.[A-Za-z0-9]{1,8}(?::\\d+){1,2}$")

    /** The path on the machine a link points at, or null when it is not a file link. */
    fun target(href: String): String? {
        val raw = href.trim()
        if (raw.isEmpty() || raw.length > 4096) return null
        var relative = false
        val path: String
        if (raw.startsWith("file://", ignoreCase = true)) {
            var rest = raw.substring(7)
            if (rest.startsWith("localhost/", ignoreCase = true)) rest = rest.substring(9)
            if (!rest.startsWith("/")) return null
            // file:///C:/x — the drive letter after the leading slash.
            path = if (Regex("^/[A-Za-z]:([\\\\/]|%5[Cc])").containsMatchIn(rest)) rest.substring(1) else rest
        } else if (winDriveRe.containsMatchIn(raw)) {
            path = raw
        } else if (bareLineRe.matches(raw)) {
            path = raw; relative = true          // report.md:28 — before schemes are thrown out
        } else if (schemeRe.containsMatchIn(raw)) {
            return null
        } else if (raw.startsWith("#") || raw.startsWith("?") || raw.startsWith("//")) {
            return null
        } else if (raw.startsWith("/")) {
            val first = raw.drop(1).substringBefore('/')
            if (first !in roots) return null
            path = raw
        } else if (raw.startsWith("~")) {
            return null                           // the agent does not expand `~`: plain text, as on the web
        } else {
            if (raw.lowercase().startsWith("www.")) return null
            path = raw; relative = !raw.substringBefore('#').substringBefore('?').contains('/')
        }
        // A raw `#…` / `?…` is a fragment or a query; `%23` / `%3F` (still encoded here) belong to the name.
        val cut = path.substringBefore('#').substringBefore('?')
        // The line tail goes off the RAW text: `report.md%23L12` / `%3A28` are part of the name.
        val clean = percentDecode(stripLineTail(cut))
        if (clean.isBlank()) return null
        if (relative && PreviewPaths.extensionOf(clean) !in bareExtensions) return null
        return clean
    }

    /** `docs/api/README.md` + `guide.md` → `docs/api/guide.md`; an absolute / `~/` / drive link stays as it is. */
    fun resolveFrom(file: String, link: String): String {
        if (link.startsWith("/") || link.startsWith("~/") || PreviewPaths.isWindowsDrive(link)) return link
        val sep = if (file.contains('\\') && !file.contains('/')) "\\" else "/"
        val rooted = file.startsWith("/")
        val parts = file.split('/', '\\').dropLast(1).filter { it.isNotEmpty() && it != "." }.toMutableList()
        for (seg in link.split('/', '\\')) when (seg) {
            "", "." -> {}
            ".." -> if (parts.isNotEmpty() && parts.last() != "..") parts.removeAt(parts.size - 1) else if (!rooted) parts.add("..")
            else -> parts.add(seg)
        }
        return (if (rooted) "/" else "") + parts.joinToString(sep)
    }

    /** Paths in an answer's text that are worth a chip (video, pdf, archives…), same rules as `PreviewPaths.find`. */
    fun find(text: String): List<String> = PreviewPaths.find(text, extensions)

    fun isPeekable(path: String) = PreviewPaths.extensionOf(path) in PreviewPaths.extensions

    private fun hasExtension(name: String): Boolean {
        val dot = name.lastIndexOf('.')
        if (dot <= 0 || dot == name.length - 1) return false
        val ext = name.substring(dot + 1)
        return ext.length <= 8 && ext.all { it.code < 128 && it.isLetterOrDigit() }
    }

    /** `%D0%9F` → `П`. A malformed escape or non-UTF-8 bytes: the text as it came (`+` stays a plus). */
    internal fun percentDecode(s: String): String {
        if (!s.contains('%')) return s
        val out = java.io.ByteArrayOutputStream()
        var i = 0
        while (i < s.length) {
            val c = s[i]
            if (c == '%') {
                val v = if (i + 2 < s.length) hex(s[i + 1], s[i + 2]) else -1
                if (v < 0) return s
                out.write(v); i += 3
            } else { val n = Character.charCount(s.codePointAt(i)); out.write(s.substring(i, i + n).toByteArray(Charsets.UTF_8)); i += n }
        }
        return try {
            Charsets.UTF_8.newDecoder().onMalformedInput(CodingErrorAction.REPORT).onUnmappableCharacter(CodingErrorAction.REPORT)
                .decode(ByteBuffer.wrap(out.toByteArray())).toString()
        } catch (e: java.nio.charset.CharacterCodingException) { s }
    }

    private fun hex(a: Char, b: Char): Int {
        val x = Character.digit(a, 16); val y = Character.digit(b, 16)
        return if (x < 0 || y < 0) -1 else x * 16 + y
    }

    /** `…/a.kt:28`, `:28:3`, `#L28`, `#L28-L40`: a line in the file, not part of its name. `C:` is untouched. */
    internal fun stripLineTail(path: String): String {
        val cut = lineTailRe.replace(path, "")
        return if (cut.isEmpty()) path else cut
    }

    /** The user-facing text of a failed download (spec point 3); `error` is the RPC error text. */
    fun errorMessage(error: String, path: String): String {
        val e = error.lowercase()
        val name = PreviewPaths.fileName(path)
        return when {
            "больше 64" in e -> TOO_LARGE
            "escapes working directory" in e || "outside this project" in e || "read-only workspace access" in e || "outside" in e ->
                "Файл вне папки проекта — из приложения его не открыть. Попросите агента выложить файл ссылкой."
            "enoent" in e || "not found" in e || "no such file" in e -> "Файла уже нет: $name"
            "eisdir" in e || "is a directory" in e -> "Это папка, а не файл: $path"
            else -> "Не удалось открыть файл: $error"
        }
    }
    const val TOO_LARGE = "Файл больше 64 МБ — откройте его на компьютере или попросите агента выложить ссылкой."

    /** MIME type for `ACTION_VIEW` by extension; octet-stream when unknown (the chooser then lists everything). */
    fun mime(path: String): String = when (PreviewPaths.extensionOf(path)) {
        "pdf" -> "application/pdf"
        "zip" -> "application/zip"
        "tar" -> "application/x-tar"
        "gz", "tgz" -> "application/gzip"
        "7z" -> "application/x-7z-compressed"
        "csv" -> "text/csv"
        "tsv" -> "text/tab-separated-values"
        "json" -> "application/json"
        "txt", "log" -> "text/plain"
        "html" -> "text/html"
        "svg" -> "image/svg+xml"
        "docx" -> "application/vnd.openxmlformats-officedocument.wordprocessingml.document"
        "xlsx" -> "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet"
        "pptx" -> "application/vnd.openxmlformats-officedocument.presentationml.presentation"
        "doc" -> "application/msword"
        "xls" -> "application/vnd.ms-excel"
        "ppt" -> "application/vnd.ms-powerpoint"
        "mp4", "m4v" -> "video/mp4"
        "mov" -> "video/quicktime"
        "webm" -> "video/webm"
        "mkv" -> "video/x-matroska"
        "mp3" -> "audio/mpeg"
        "wav" -> "audio/wav"
        "m4a" -> "audio/mp4"
        "ogg" -> "audio/ogg"
        "flac" -> "audio/flac"
        "png" -> "image/png"
        "jpg", "jpeg" -> "image/jpeg"
        "gif" -> "image/gif"
        "webp" -> "image/webp"
        "md", "markdown" -> "text/markdown"
        else -> "application/octet-stream"
    }
}

/** One `fs.download` window: `FsDownloadResult` in shared/src/rpc.ts. */
class DownloadWindow(val offset: Long, val bytes: Int, val size: Long, val mtime: Double, val eof: Boolean, val data: ByteArray)

class DownloadException(message: String) : Exception(message)

/**
 * The windowed read of one file into `sink` (peek's sibling, without keeping a copy in memory):
 * ask `next()`, feed the reply to `accept`. Stops — never leaves a truncated file for the caller to
 * open — when the file is over `maxBytes`, when mtime/size change between windows (the caller starts
 * again) or when a window lies about its offset.
 */
class DownloadAssembler(private val sink: OutputStream, private val maxBytes: Long = FileLinks.MAX_BYTES, private val window: Int = FileLinks.WINDOW_BYTES) {
    private var first: DownloadWindow? = null
    var written = 0L
        private set
    var size = 0L
        private set
    var done = false
        private set
    fun next(): Pair<Long, Int> = written to window
    fun accept(part: DownloadWindow) {
        val f = first
        if (f != null) {
            if (f.mtime != part.mtime || f.size != part.size) throw FileChangedException()
        } else {
            if (part.size > maxBytes) throw DownloadException(FileLinks.TOO_LARGE)
            first = part; size = part.size
        }
        if (part.offset != written || part.data.size != part.bytes || part.bytes > window) throw DownloadException("bad window")
        // A window past the advertised size, or an end before it, is a lie: never hand a truncated file on.
        val end = written + part.bytes
        // `eof` and «reached the size» must agree (the agent sets eof = offset + bytes >= size).
        if (end > part.size || part.eof != (end == part.size)) throw DownloadException("bad window")
        sink.write(part.data)
        written = end
        if (written > maxBytes) throw DownloadException(FileLinks.TOO_LARGE)
        if (part.eof) { done = true; return }
        if (part.bytes <= 0) throw DownloadException("bad window")
    }
}

/** The file changed between windows: start over (once), then give up. */
class FileChangedException : Exception("file changed while reading")
