import Foundation

/// Файл больше потолка: ошибка до первого записанного байта.
public enum FileDownloadError: Error, Sendable, Equatable {
    case tooLarge(Int)
}

/// Ссылки агента на файлы машины: `[Конспект](/home/u/data/a.pdf)`, `[README](content/README.md)`,
/// `[m.mjs:28](/srv/x/m.mjs:28)`. Веб, iOS и Android разбирают их одинаково (ТЗ «ссылки агента на
/// файлы»): `fileLinkTarget` в `web/src/render/filePaths.ts` и `FileLinks.target` здесь — одно правило.
///
/// Markdown-разборщик не отдаёт такие назначения как `URL` надёжно (`/home/…/Конспект.pdf`, пробелы,
/// кириллица), поэтому до него текст переписывается: назначение-файл заменяется на `ccremote-file:` и
/// полностью percent-кодированный путь. Тап ловит свою схему и достаёт путь обратно.
public enum FileLinks {
    public static let scheme = "ccremote-file"
    /// Потолок скачивания, как в вебе.
    public static let maxDownloadBytes = 64 * 1024 * 1024
    /// Содержимое приватной (E2EE) машины на диск телефона не пишется: скачивание запрещено.
    public static let privateMachineMessage = "Файл с приватной машины на телефон не сохраняется — откройте его на компьютере."

    /// Расширения чипов под ответом: зеркало `FILE_LINK_EXTENSIONS` в `web/src/render/filePaths.ts`.
    public static let chipExtensions: Set<String> = [
        "mp4", "mov", "webm", "m4v", "mkv", "mp3", "wav", "m4a", "ogg", "flac",
        "pdf", "zip", "tar", "gz", "tgz", "7z", "csv", "tsv", "json", "txt", "log",
        "docx", "xlsx", "pptx", "doc", "xls", "ppt", "html", "svg", "psd", "key",
    ]

    /// Корни файловой системы: остальное `/…` — маршрут хаба (`/w/reports/…`, `/dl/…`).
    static let roots: Set<String> = [
        "home", "Users", "srv", "tmp", "root", "opt", "var", "mnt", "Volumes", "private", "etc", "usr",
        "workspace", "workspaces", "data", "media", "run", "Library", "Applications", "nix",
    ]

    // MARK: - Классификатор

    /// Расширения, по которым имя БЕЗ `/` считается файлом (`report.md`; `example.com` — нет):
    /// чипы ∪ превью ∪ код и текст.
    static let knownExtensions: Set<String> = chipExtensions.union(PreviewPaths.extensions).union([
        "ts", "tsx", "js", "mjs", "cjs", "jsx", "py", "rb", "go", "rs", "swift", "kt", "kts", "java", "c", "h",
        "cpp", "sh", "bash", "zsh", "yml", "yaml", "toml", "ini", "conf", "env", "sql", "css", "scss", "xml",
        "txt", "log", "html", "htm",
    ])

    /// Путь файла на машине, на который указывает `href`, или nil, если это не файл.
    public static func target(_ href: String) -> String? {
        let raw = href.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty, raw.count <= 4096 else { return nil }
        let lower = raw.lowercased()
        // file:///abs/path, file:///C:/x
        if lower.hasPrefix("file://") {
            var rest = String(raw.dropFirst(7))
            if rest.lowercased().hasPrefix("localhost/") { rest = String(rest.dropFirst(9)) }
            guard rest.hasPrefix("/") else { return nil }
            var path = decode(stripLine(cutRaw(rest)))
            if isWindowsDrive("\(path.dropFirst())") { path = String(path.dropFirst()) }
            return clean(path)
        }
        if raw.hasPrefix("#") || raw.hasPrefix("?") || raw.hasPrefix("//") { return nil }
        // Сырые `#…` и `?…` отрезаются ДО decode: `%23` и `%3F` — часть имени.
        // Хвост `:12`, `:12:3` — по сырой строке, до decode: `x%3A28` — имя.
        let cut = cutRaw(raw)
        let bare = stripLine(cut)
        let decoded = decode(bare)
        // Windows: диск `C:\`, `C:/` или `C:%5C` (так markdown-библиотеки кодируют `\`).
        if isWindowsDrive(decoded) { return clean(decoded) }
        // Любая схема (`https:`, `mailto:`, `ccremote…:`) — не файл. `report.md:28` после среза
        // номера строки схемы уже не содержит.
        if schemeEnd(bare) != nil { return nil }
        // `www.example.com/files/a.pdf` без схемы — сайт, а не файл.
        if decoded.lowercased().hasPrefix("www.") { return nil }
        // `~/…` агент не раскрывает (прочитал бы `<cwd>/~/…`): кнопка, которая может только упасть,
        // хуже текста — `rewrite` делает такую ссылку обычным текстом (как веб, c8211eb5).
        if decoded.hasPrefix("~") { return nil }
        if decoded.hasPrefix("/") {
            guard let first = decoded.split(separator: "/", omittingEmptySubsequences: true).first,
                  roots.contains(String(first)) else { return nil }
            return clean(decoded)
        }
        guard let path = clean(decoded) else { return nil }
        // Со слэшем — путь; без него — только известное расширение (`example.com` не файл).
        if path.contains("/") || path.contains("\\") { return path }
        return knownExtensions.contains(PreviewPaths.fileExtension(path)) ? path : nil
    }

    /// До первого сырого `#` или `?`.
    private static func cutRaw(_ s: String) -> String {
        guard let i = s.firstIndex(where: { $0 == "#" || $0 == "?" }) else { return s }
        return String(s[s.startIndex..<i])
    }

    private static func decode(_ s: String) -> String { s.removingPercentEncoding ?? s }

    /// Срезает номер строки `:12` / `:12:3` с сырой строки.
    private static func stripLine(_ s: String) -> String {
        guard let re = Re.regex(":[0-9]+(?::[0-9]+)?$") else { return s }
        return re.stringByReplacingMatches(in: s, range: NSRange(s.startIndex..., in: s), withTemplate: "")
    }

    private static func clean(_ s: String) -> String? {
        let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty || trimmed == "/" ? nil : trimmed
    }

    /// Индекс `:` схемы (`[A-Za-z][A-Za-z0-9+.-]*:`), иначе nil.
    private static func schemeEnd(_ s: String) -> String.Index? {
        guard let first = s.first, first.isASCII, first.isLetter else { return nil }
        var i = s.startIndex
        while i < s.endIndex {
            let c = s[i]
            if c == ":" { return i }
            guard c.isASCII, c.isLetter || c.isNumber || "+.-".contains(c) else { return nil }
            i = s.index(after: i)
        }
        return nil
    }

    private static func isWindowsDrive(_ s: String) -> Bool {
        let c = Array(s.prefix(3))
        guard c.count == 3, c[0].isASCII, c[0].isLetter, c[1] == ":" else { return false }
        return c[2] == "\\" || c[2] == "/"
    }

    // MARK: - Своя схема

    /// `ccremote-file:` + путь, закодированный целиком (без `/`, пробелов и скобок в открытом виде).
    public static func url(forPath path: String) -> URL? {
        URL(string: scheme + ":" + encode(path))
    }

    /// Путь из ссылки `ccremote-file:`; nil для любой другой.
    public static func path(from url: URL) -> String? {
        let s = url.absoluteString
        guard s.lowercased().hasPrefix(scheme + ":") else { return nil }
        let body = String(s.dropFirst(scheme.count + 1))
        let path = body.removingPercentEncoding ?? body
        return path.isEmpty ? nil : path
    }

    private static let unreserved = CharacterSet(
        charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")

    private static func encode(_ s: String) -> String {
        s.addingPercentEncoding(withAllowedCharacters: unreserved) ?? s
    }

    // MARK: - Переписывание Markdown

    /// Назначения-файлы `[текст](назначение)` → `ccremote-file:…`. Без контекста сессии
    /// (`linked == false`) ссылка превращается в обычный текст: битая ссылка хуже её отсутствия.
    /// Код-блоки, код-спаны и картинки не трогаются.
    public static func rewrite(_ markdown: String, linked: Bool, baseDir: String? = nil) -> String {
        guard markdown.contains("](") || markdown.contains("]:") || markdown.lowercased().contains("<file:") else { return markdown }
        let markdown = markdown.replacingOccurrences(of: "\r\n", with: "\n")
        var out: [String] = []
        var fence: (char: Character, len: Int)?
        var prevBlank = true
        var indentedCode = false
        var listContext = false
        for line in markdown.split(separator: "\n", omittingEmptySubsequences: false) {
            let text = String(line)
            let blank = text.allSatisfy { $0 == " " || $0 == "\t" }
            // Ограждение ищем в содержимом строки: после маркеров цитаты `>` и до трёх пробелов отступа.
            var body = Substring(text)
            while true {
                let t = body.drop(while: { $0 == " " })
                guard body.count - t.count <= 3, t.first == ">" else { break }
                body = t.dropFirst()
            }
            let stripped = body.drop(while: { $0 == " " })
            if body.count - stripped.count <= 3, let marker = stripped.first, marker == "`" || marker == "~" {
                let run = stripped.prefix(while: { $0 == marker }).count
                if run >= 3 {
                    if let open = fence {
                        let rest = stripped.dropFirst(run)
                        if marker == open.char, run >= open.len, rest.allSatisfy({ $0 == " " || $0 == "\t" }) { fence = nil }
                    } else {
                        fence = (marker, run)
                    }
                    out.append(text); prevBlank = false; indentedCode = false
                    continue
                }
            }
            if fence != nil { out.append(text); prevBlank = blank; continue }
            if blank { out.append(text); prevBlank = true; continue }
            // Блок кода отступом (4 пробела / таб после пустой строки). Внутри списка тот же отступ —
            // вложенный пункт, а не код.
            let indented = text.hasPrefix("    ") || text.hasPrefix("\t")
            if indented, indentedCode || (prevBlank && !listContext) {
                indentedCode = true
                out.append(text); prevBlank = false
                continue
            }
            indentedCode = false
            if !indented { listContext = isListItem(text) }
            prevBlank = false
            out.append(rewriteDefinition(text, linked: linked, baseDir: baseDir)
                ?? (text.contains("](") || text.contains("<") ? rewriteLine(text, linked: linked, baseDir: baseDir) : text))
        }
        return out.joined(separator: "\n")
    }

    private static func isListItem(_ line: String) -> Bool {
        guard let re = Re.regex("^ {0,3}(?:[-*+]|[0-9]{1,9}[.)])[ \\t]") else { return false }
        return re.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)) != nil
    }

    /// `[x]: /home/a.pdf "title"` — определение ссылки-файла. Без контекста не трогается.
    private static func rewriteDefinition(_ line: String, linked: Bool, baseDir: String?) -> String? {
        guard linked, let re = Re.regex("^( {0,3}\\[[^\\]]+\\]:[ \\t]*)(<[^>]*>|\\S+)(.*)$"),
              let m = re.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)),
              let head = Range(m.range(at: 1), in: line), let dst = Range(m.range(at: 2), in: line),
              let tail = Range(m.range(at: 3), in: line) else { return nil }
        var dest = String(line[dst])
        if dest.hasPrefix("<"), dest.hasSuffix(">") { dest = String(dest.dropFirst().dropLast()) }
        guard let found = target(unescape(dest)),
              let u = url(forPath: baseDir.map { resolve(found, against: $0) } ?? found) else { return nil }
        return String(line[head]) + u.absoluteString + String(line[tail])
    }

    /// Обратная косая перед знаком препинания снимается, как в cmark: `x\_y.pdf` → `x_y.pdf`.
    private static func unescape(_ s: String) -> String {
        guard s.contains("\\") else { return s }
        var out = ""
        var it = s.makeIterator()
        while let ch = it.next() {
            if ch == "\\", let next = it.next() {
                if next.isASCII, next.isPunctuation || next.isSymbol { out.append(next) } else { out.append(ch); out.append(next) }
            } else { out.append(ch) }
        }
        return out
    }

    private static func rewriteLine(_ line: String, linked: Bool, baseDir: String?) -> String {
        let c = Array(line)
        var out: [Character] = []
        var i = 0
        while i < c.count {
            let ch = c[i]
            if ch == "\\", i + 1 < c.count { out.append(ch); out.append(c[i + 1]); i += 2; continue }
            if ch == "`" {
                var n = 0
                while i + n < c.count, c[i + n] == "`" { n += 1 }
                if let end = closingRun(c, from: i + n, length: n) {
                    out.append(contentsOf: c[i..<end]); i = end
                } else {
                    out.append(contentsOf: c[i..<(i + n)]); i += n
                }
                continue
            }
            if ch == "<", let close = c[(i + 1)...].firstIndex(of: ">") {
                let inner = String(c[(i + 1)..<close])
                if inner.lowercased().hasPrefix("file://"), !inner.contains(" "), let found = target(inner) {
                    let path = baseDir.map { resolve(found, against: $0) } ?? found
                    let name = PreviewPaths.fileName(path)
                    if linked, let u = url(forPath: path) {
                        out.append(contentsOf: Array("[" + name + "](" + u.absoluteString + ")"))
                    } else {
                        out.append(contentsOf: Array(name))
                    }
                    i = close + 1
                    continue
                }
            }
            if ch == "]", i + 1 < c.count, c[i + 1] == "(", let (dest, close) = destination(c, from: i + 2),
               unescape(dest).hasPrefix("~"), let open = linkOpen(out), !(open > 0 && out[open - 1] == "!") {
                out.remove(at: open)
                i = close + 1
                continue
            }
            if ch == "]", i + 1 < c.count, c[i + 1] == "(", let (dest, close) = destination(c, from: i + 2),
               let found = target(unescape(dest)), let open = linkOpen(out) {
                let path = baseDir.map { resolve(found, against: $0) } ?? found
                let image = open > 0 && out[open - 1] == "!"
                if !image {
                    if linked, let u = url(forPath: path) {
                        out.append(contentsOf: Array("](" + u.absoluteString + ")"))
                    } else if !linked {
                        out.remove(at: open)
                    } else {
                        out.append(contentsOf: c[i...close])
                    }
                    i = close + 1
                    continue
                }
            }
            out.append(ch)
            i += 1
        }
        return String(out)
    }

    /// Относительный путь из открытого markdown-файла — от папки этого файла (`docs/api` + `guide.md`
    /// → `docs/api/guide.md`). Абсолютные, `~/` и Windows-пути не меняются.
    public static func resolve(_ path: String, against dir: String) -> String {
        guard !dir.isEmpty, !path.hasPrefix("/"), !path.hasPrefix("~"), !isWindowsDrive(path) else { return path }
        if dir.contains("\\"), !dir.contains("/") { return dir.hasSuffix("\\") ? dir + path : dir + "\\" + path }
        var parts: [Substring] = []
        for seg in (dir + "/" + path).split(separator: "/", omittingEmptySubsequences: true) {
            if seg == "." { continue }
            if seg == "..", let last = parts.last, last != ".." { parts.removeLast(); continue }
            parts.append(seg)
        }
        let joined = parts.joined(separator: "/")
        return dir.hasPrefix("/") || dir.hasPrefix("~") ? (dir.hasPrefix("/") ? "/" : "") + joined : joined
    }

    /// Папка файла: всё до последнего `/` или `\`; nil, если файл лежит прямо в cwd.
    public static func directory(of path: String) -> String? {
        guard let i = path.lastIndex(where: { $0 == "/" || $0 == "\\" }) else { return nil }
        let dir = String(path[path.startIndex..<i])
        return dir.isEmpty ? "/" : dir
    }

    /// Имя временного файла: без `/`, `\`, `..` и NUL, не длиннее лимита файловой системы
    /// (кириллица — два байта на знак, имя режется по основе, расширение остаётся).
    public static func safeFileName(_ name: String) -> String {
        var n = name.replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "\\", with: "_")
            .replacingOccurrences(of: "\0", with: "").replacingOccurrences(of: "..", with: "_")
        n = n.trimmingCharacters(in: .whitespacesAndNewlines)
        if n.isEmpty || n == "." { return "file" }
        var ext = ""
        if let dot = n.lastIndex(of: "."), dot != n.startIndex {
            let e = String(n[dot...])
            if e.count <= 12 { ext = e; n = String(n[n.startIndex..<dot]) }
        }
        // По БАЙТАМ UTF-8 (лимит компонента — 255 байт; эмодзи — 4 байта на знак), целыми графемами.
        var stem = ""
        for ch in n {
            if stem.utf8.count + String(ch).utf8.count + ext.utf8.count > 200 { break }
            stem.append(ch)
        }
        return (stem.isEmpty ? "file" : stem) + ext
    }

    /// Префикс временных папок скачанных файлов (`ccr-file-<машина>-<uuid>`).
    public static let downloadDirPrefix = "ccr-file-"

    /// Префикс папок одной машины: её следы убираются, не трогая файлы других машин.
    public static func downloadDirPrefix(machineId: String) -> String {
        var h: UInt64 = 1469598103934665603  // FNV-1a: стабильно между запусками, без Foundation-хэша
        for b in machineId.utf8 { h = (h ^ UInt64(b)) &* 1099511628211 }
        return downloadDirPrefix + String(h, radix: 16) + "-"
    }

    /// Убирает временные папки скачанных файлов: все (запуск — после падения могли остаться)
    /// или одной машины, ставшей приватной: её открытый текст не должен пережить это знание
    /// (docs/E2EE.md). `except` — папка, которую сейчас показывают.
    public static func purgeDownloads(machineId: String? = nil, except keep: URL? = nil) {
        let fm = FileManager.default
        let tmp = fm.temporaryDirectory
        let prefix = machineId.map { downloadDirPrefix(machineId: $0) } ?? downloadDirPrefix
        guard let items = try? fm.contentsOfDirectory(at: tmp, includingPropertiesForKeys: nil) else { return }
        for url in items where url.lastPathComponent.hasPrefix(prefix) {
            if let keep, url.standardizedFileURL == keep.standardizedFileURL { continue }
            try? fm.removeItem(at: url)
        }
    }

    /// Файла нет, это папка или он вне папки проекта: только тогда чип под ответом прячется.
    /// Таймаут, обрыв сокета, «ещё не создан» — не причина.
    public static func isMissingFileError(_ error: Error) -> Bool {
        let m = ((error as? LocalizedError)?.errorDescription ?? error.localizedDescription).lowercased()
        return ["enoent", "not found", "no such file", "is a directory", "eisdir", "escapes working directory",
                "outside", "read-only workspace access"].contains(where: m.contains)
    }

    /// `fs.peek` отказал из-за размера: файл нужно скачать, а не показывать.
    public static func isTooLargeToPreview(_ error: Error) -> Bool {
        if error is FileDownloadError { return false }
        let m = ((error as? LocalizedError)?.errorDescription ?? error.localizedDescription).lowercased()
        return m.contains("too large")
    }

    /// Конец закрывающей серии из ровно `length` обратных кавычек (индекс за ней).
    private static func closingRun(_ c: [Character], from: Int, length: Int) -> Int? {
        var i = from
        while i < c.count {
            if c[i] == "`" {
                var n = 0
                while i + n < c.count, c[i + n] == "`" { n += 1 }
                if n == length { return i + n }
                i += n
            } else { i += 1 }
        }
        return nil
    }

    /// Назначение ссылки после `](`: `<…>` или голое со сбалансированными скобками, с необязательным
    /// заголовком (`"…"`, `'…'`, `(…)`). Возвращает назначение и индекс закрывающей `)`; заголовок
    /// при переписывании отбрасывается.
    private static func destination(_ c: [Character], from: Int) -> (String, Int)? {
        guard from < c.count else { return nil }
        if c[from] == "<" {
            guard let end = c[(from + 1)...].firstIndex(of: ">"), end + 1 < c.count else { return nil }
            if c[end + 1] == ")" { return (String(c[(from + 1)..<end]), end + 1) }
            guard let close = titleClose(c, from: end + 1) else { return nil }
            return (String(c[(from + 1)..<end]), close)
        }
        var depth = 0
        var i = from
        while i < c.count {
            let ch = c[i]
            if ch == "\\", i + 1 < c.count { i += 2; continue }
            if ch == " " || ch == "\t" {
                guard depth == 0, i > from, let close = titleClose(c, from: i) else { return nil }
                return (String(c[from..<i]), close)
            }
            if ch == "(" { depth += 1 }
            if ch == ")" {
                if depth == 0 { return (String(c[from..<i]), i) }
                depth -= 1
            }
            i += 1
        }
        return nil
    }

    /// После назначения: пробелы, заголовок в `"…"`, `'…'` или `(…)`, пробелы и `)`. Индекс этой `)`.
    private static func titleClose(_ c: [Character], from: Int) -> Int? {
        var i = from
        while i < c.count, c[i] == " " || c[i] == "\t" { i += 1 }
        guard i > from, i < c.count else { return nil }
        let open = c[i]
        let close: Character
        switch open {
        case "\"": close = "\""
        case "'": close = "'"
        case "(": close = ")"
        default: return nil
        }
        i += 1
        while i < c.count, c[i] != close {
            if c[i] == "\\" { i += 1 }
            i += 1
        }
        guard i < c.count else { return nil }
        i += 1
        while i < c.count, c[i] == " " || c[i] == "\t" { i += 1 }
        return i < c.count && c[i] == ")" ? i : nil
    }

    /// Индекс `[`, открывающего текст ссылки, который закрывает ещё не добавленная `]`.
    private static func linkOpen(_ out: [Character]) -> Int? {
        var depth = 0
        var k = out.count - 1
        while k >= 0 {
            if out[k] == "]", k == 0 || out[k - 1] != "\\" { depth += 1 }
            if out[k] == "[", k == 0 || out[k - 1] != "\\" {
                if depth == 0 { return k }
                depth -= 1
            }
            k -= 1
        }
        return nil
    }

    // MARK: - Чипы

    /// Пути файлов, названные в тексте ответа, для чипов под ним (те же правила, что `PreviewPaths`,
    /// другой список расширений; не больше шести).
    public static func chipPaths(in text: String) -> [String] {
        PreviewPaths.find(in: text, extensions: chipExtensions)
    }

    /// Превью через `fs.peek` (картинки и markdown) или скачивание через `fs.download`.
    public static func isPeekable(_ path: String) -> Bool {
        PreviewPaths.extensions.contains(PreviewPaths.fileExtension(path))
    }

    // MARK: - Ошибки

    /// Человеческий текст вместо сырой ошибки RPC.
    public static func message(for error: Error, path: String) -> String {
        if case .tooLarge? = error as? FileDownloadError {
            return "Файл больше 64 МБ — откройте его на компьютере или попросите агента выложить ссылкой."
        }
        let text = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        if text == privateMachineMessage { return text }
        let m = text.lowercased()
        let name = PreviewPaths.fileName(path)
        if ["escapes working directory", "outside this project", "read-only workspace access", "outside"].contains(where: m.contains) {
            return "Файл вне папки проекта — из приложения его не открыть. Попросите агента выложить файл ссылкой."
        }
        if ["enoent", "not found", "no such file"].contains(where: m.contains) { return "Файла уже нет: \(name)" }
        if ["eisdir", "is a directory"].contains(where: m.contains) { return "Это папка, а не файл: \(path)" }
        if m.contains("too large") {
            return "Файл больше 64 МБ — откройте его на компьютере или попросите агента выложить ссылкой."
        }
        return "Не удалось открыть файл: \(text)"
    }
}
