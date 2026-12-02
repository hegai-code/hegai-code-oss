import XCTest
@testable import CCRemoteKit

/// Ссылки агента на файлы машины: классификатор, переписывание Markdown, чипы, тексты ошибок.
final class FileLinksTests: XCTestCase {
    private func t(_ s: String) -> String? { FileLinks.target(s) }

    func testFileURLAndAbsolutePaths() {
        XCTAssertEqual(t("file:///home/u/a%20b.pdf"), "/home/u/a b.pdf")
        XCTAssertEqual(t("/home/agent/data/Аномалия_FM.pdf"), "/home/agent/data/Аномалия_FM.pdf")
        XCTAssertEqual(t("/home/agent/%D0%9A%D0%BE%D0%BD%D1%81%D0%BF%D0%B5%D0%BA%D1%82.docx"), "/home/agent/Конспект.docx")
        XCTAssertEqual(t("/tmp/a.zip"), "/tmp/a.zip")
        XCTAssertEqual(t("/Users/p/x.pdf"), "/Users/p/x.pdf")
    }

    func testHubRoutesAreNotFiles() {
        XCTAssertNil(t("/w/reports/abc"))
        XCTAssertNil(t("/dl/file.zip"))
        XCTAssertNil(t("/"))
    }

    func testWindowsAndHome() {
        XCTAssertEqual(t(#"C:\Users\p\a.pdf"#), #"C:\Users\p\a.pdf"#)
        XCTAssertEqual(t("C:/Users/p/a.pdf"), "C:/Users/p/a.pdf")
        XCTAssertNil(t("~/notes/a.md"))
        XCTAssertNil(t("~"))
    }

    func testRelative() {
        XCTAssertEqual(t("content/README.md"), "content/README.md")
        XCTAssertEqual(t("./x.pdf"), "./x.pdf")
        XCTAssertEqual(t("output/a b/x.zip"), "output/a b/x.zip")
        XCTAssertEqual(t("report.md"), "report.md")
        XCTAssertNil(t("Привет"), "слово без расширения и без слэша — не файл")
        XCTAssertNil(t("www.example.com"))
    }

    func testNotFiles() {
        XCTAssertNil(t("https://example.com/a.pdf"))
        XCTAssertNil(t("http://x/y"))
        XCTAssertNil(t("mailto:a@b.c"))
        XCTAssertNil(t("tel:+7999"))
        XCTAssertNil(t("ccremote-activity://x"))
        XCTAssertNil(t("ccremote-file:%2Fhome%2Fa.pdf"))
        XCTAssertNil(t("#anchor"))
        XCTAssertNil(t("?q=1"))
        XCTAssertNil(t("//host/a.pdf"))
        XCTAssertNil(t(""))
    }

    func testLineSuffixIsStripped() {
        XCTAssertEqual(t("/srv/x/m.mjs:28"), "/srv/x/m.mjs")
        XCTAssertEqual(t("/srv/x/m.mjs:28:3"), "/srv/x/m.mjs")
        XCTAssertEqual(t("/srv/x/m.mjs#L12"), "/srv/x/m.mjs")
        XCTAssertEqual(t("/srv/x/m.mjs#L12-L20"), "/srv/x/m.mjs")
        XCTAssertEqual(t("src/a.ts:5"), "src/a.ts")
        XCTAssertEqual(t("m-glossary.mjs:28"), "m-glossary.mjs", "имя с точкой и номером строки — файл, не схема")
        XCTAssertEqual(t(#"C:\x\a.txt"#), #"C:\x\a.txt"#, "диск не режется")
    }

    func testBadPercentEncodingKeptAsIs() {
        XCTAssertEqual(t("/srv/100%/a.pdf"), "/srv/100%/a.pdf")
    }

    func testURLRoundTrip() {
        for path in ["/home/agent/Конспект (1).pdf", "content/README.md", #"C:\a b\x.pdf"#, "/srv/a%b/c#d.zip"] {
            let url = try! XCTUnwrap(FileLinks.url(forPath: path))
            XCTAssertEqual(url.scheme, FileLinks.scheme)
            XCTAssertEqual(FileLinks.path(from: url), path)
        }
        XCTAssertNil(FileLinks.path(from: URL(string: "https://x.com/a")!))
    }

    // MARK: Поправки после ревью

    func testBareNameNeedsKnownExtension() {
        XCTAssertNil(t("example.com"))
        XCTAssertNil(t("site.ru"))
        XCTAssertEqual(t("report.md"), "report.md")
        XCTAssertEqual(t("main.swift"), "main.swift")
        XCTAssertEqual(t("data.json"), "data.json")
        XCTAssertEqual(t("docs/site.ru"), "docs/site.ru", "со слэшем — путь при любом расширении")
    }

    func testRawFragmentAndQueryCutBeforeDecode() {
        XCTAssertEqual(t("README.md#install"), "README.md")
        XCTAssertEqual(t("a.pdf#page=2"), "a.pdf")
        XCTAssertEqual(t("a.pdf?x=1"), "a.pdf")
        XCTAssertEqual(t("/srv/x/a.pdf?x=1#p"), "/srv/x/a.pdf")
        XCTAssertEqual(t("/srv/x/a%23b.pdf"), "/srv/x/a#b.pdf", "%23 — часть имени")
        XCTAssertEqual(t("/srv/x/a%3Fb.pdf"), "/srv/x/a?b.pdf", "%3F — часть имени")
        XCTAssertNil(t("report.md%23L12"), "декодированное `#L12` не срезается, имя без известного расширения")
    }

    func testLineSuffixOnRawOnly() {
        XCTAssertEqual(t("report.md:28"), "report.md")
        XCTAssertEqual(t("m-glossary.mjs:28:3"), "m-glossary.mjs")
        XCTAssertEqual(t("/srv/x/a.pdf%3A28"), "/srv/x/a.pdf:28", "%3A28 — часть имени")
        XCTAssertNil(t("example.com:8080"))
        XCTAssertNil(t("localhost:3000"))
    }

    func testWindowsForms() {
        XCTAssertEqual(t("file:///C:/x/a.pdf"), "C:/x/a.pdf")
        XCTAssertEqual(t("C:%5Cwork%5Ca.docx"), #"C:\work\a.docx"#)
    }

    func testResolveRelativeToMarkdownDirectory() {
        XCTAssertEqual(FileLinks.resolve("guide.md", against: "docs/api"), "docs/api/guide.md")
        XCTAssertEqual(FileLinks.resolve("../x.pdf", against: "docs/api"), "docs/x.pdf")
        XCTAssertEqual(FileLinks.resolve("./a/b.zip", against: "/srv/p/docs"), "/srv/p/docs/a/b.zip")
        XCTAssertEqual(FileLinks.resolve("../../../x.md", against: "a"), "../../x.md")
        XCTAssertEqual(FileLinks.resolve("/home/u/a.pdf", against: "docs"), "/home/u/a.pdf")
        XCTAssertEqual(FileLinks.resolve("~/a.md", against: "docs"), "~/a.md")
        XCTAssertEqual(FileLinks.directory(of: "docs/api/README.md"), "docs/api")
        XCTAssertEqual(FileLinks.directory(of: "/a.md"), "/")
        XCTAssertNil(FileLinks.directory(of: "README.md"))
        let out = FileLinks.rewrite("[g](guide.md) и [h](/home/u/h.pdf)", linked: true, baseDir: "docs/api")
        XCTAssertTrue(out.contains("[g](ccremote-file:docs%2Fapi%2Fguide.md)"))
        XCTAssertTrue(out.contains("[h](ccremote-file:%2Fhome%2Fu%2Fh.pdf)"))
    }

    func testSafeFileName() {
        XCTAssertEqual(FileLinks.safeFileName("a/b\\c.pdf"), "a_b_c.pdf")
        XCTAssertEqual(FileLinks.safeFileName(".."), "_")
        XCTAssertEqual(FileLinks.safeFileName(""), "file")
        let long = String(repeating: "Ж", count: 300) + ".pdf"
        let safe = FileLinks.safeFileName(long)
        XCTAssertTrue(safe.hasSuffix(".pdf"))
        XCTAssertLessThanOrEqual(safe.utf8.count, 255)
    }

    func testChipHidingOnlyForMissingFile() {
        for text in ["ENOENT", "Not Found", "no such file", "is a directory", "EISDIR", "escapes working directory",
                     "outside this project", "Read-only workspace access"] {
            XCTAssertTrue(FileLinks.isMissingFileError(ClientError.rpc(text)), text)
        }
        for text in ["rpc timeout", "connection closed", "boom"] {
            XCTAssertFalse(FileLinks.isMissingFileError(ClientError.rpc(text)), text)
        }
        XCTAssertFalse(FileLinks.isMissingFileError(ClientError.connectionClosed))
    }

    func testTooLargeToPreviewFallsBackToDownload() {
        XCTAssertTrue(FileLinks.isTooLargeToPreview(ClientError.rpc("file too large to preview")))
        XCTAssertTrue(FileLinks.isTooLargeToPreview(ClientError.rpc("file too large")))
        XCTAssertFalse(FileLinks.isTooLargeToPreview(FileDownloadError.tooLarge(70_000_000)))
        XCTAssertFalse(FileLinks.isTooLargeToPreview(ClientError.rpc("ENOENT")))
    }

    // MARK: Rewrite

    private func linkTarget(_ md: String) -> String? {
        // Первое назначение ссылки в переписанном тексте, как путь.
        guard let r = md.range(of: "(ccremote-file:") else { return nil }
        let rest = md[r.upperBound...]
        guard let end = rest.firstIndex(of: ")") else { return nil }
        return FileLinks.path(from: URL(string: "ccremote-file:" + rest[..<end])!)
    }

    func testRewriteLinks() {
        let md = "- [Конспект PDF](/home/agent/data/Аномалия.pdf)\nсм. [m.mjs:28](/home/x/m.mjs:28) и [README](content/README.md)"
        let out = FileLinks.rewrite(md, linked: true)
        XCTAssertTrue(out.contains("[Конспект PDF](ccremote-file:"))
        XCTAssertTrue(out.contains("[m.mjs:28](ccremote-file:%2Fhome%2Fx%2Fm.mjs)"))
        XCTAssertTrue(out.contains("[README](ccremote-file:content%2FREADME.md)"))
        XCTAssertEqual(linkTarget(out), "/home/agent/data/Аномалия.pdf")
    }

    func testRewriteAngleDestinationWithSpaces() {
        let out = FileLinks.rewrite("[x](</srv/my dir/a b.pdf>)", linked: true)
        XCTAssertEqual(linkTarget(out), "/srv/my dir/a b.pdf")
    }

    func testRewriteLeavesOtherLinksCodeAndImages() {
        let keep = [
            "[сайт](https://example.com/a.pdf)",
            "[отчёт](/w/reports/abc)",
            "[якорь](#x)",
            "![pic](/home/u/a.png)",
            "`[x](/home/u/a.pdf)`",
            "``[x](/home/u/a.pdf)``",
            "```\n[x](/home/u/a.pdf)\n```",
            "~~~sh\n[x](/home/u/a.pdf)\n~~~",
        ]
        for md in keep { XCTAssertEqual(FileLinks.rewrite(md, linked: true), md, md) }
        // После закрытого блока обычные ссылки снова переписываются.
        let after = FileLinks.rewrite("```\n[x](/home/u/a.pdf)\n```\n[y](/home/u/b.pdf)", linked: true)
        XCTAssertTrue(after.contains("[x](/home/u/a.pdf)"))
        XCTAssertTrue(after.contains("[y](ccremote-file:"))
    }

    func testRewriteNestedBracketsAndParens() {
        let out = FileLinks.rewrite("[a [b] c](/srv/x/y(1).pdf) и [z](/srv/q.zip)", linked: true)
        XCTAssertEqual(linkTarget(out), "/srv/x/y(1).pdf")
        XCTAssertTrue(out.contains("[z](ccremote-file:%2Fsrv%2Fq.zip)"))
    }

    func testRewriteWithoutContextIsPlainText() {
        let out = FileLinks.rewrite("см. [Конспект](/home/u/a.pdf), [сайт](https://x.com) и ![i](/home/u/p.png)", linked: false)
        XCTAssertEqual(out, "см. Конспект, [сайт](https://x.com) и ![i](/home/u/p.png)")
    }

    func testRewriteLinkWithTitle() {
        for md in ["[PDF](/srv/out/a.pdf \"release\")", "[PDF](</srv/out/a.pdf> 'release')", "[PDF](/srv/out/a.pdf (release))"] {
            let out = FileLinks.rewrite(md, linked: true)
            XCTAssertTrue(out.hasPrefix("[PDF](ccremote-file:"), out)
            XCTAssertEqual(FileLinks.path(from: URL(string: String(out.dropFirst(6).dropLast()))!), "/srv/out/a.pdf")
            XCTAssertEqual(FileLinks.rewrite(md, linked: false), "PDF")
        }
        // Пробел без заголовка — не ссылка CommonMark, не трогаем.
        XCTAssertEqual(FileLinks.rewrite("[x](/srv/a b.pdf)", linked: true), "[x](/srv/a b.pdf)")
    }

    func testSafeFileNameLimitsBytes() {
        let name = String(repeating: "😀", count: 100) + ".pdf"
        let safe = FileLinks.safeFileName(name)
        XCTAssertLessThanOrEqual(safe.utf8.count, 255)
        XCTAssertTrue(safe.hasSuffix(".pdf"))
        XCTAssertTrue(safe.hasPrefix("😀"))
    }

    func testPurgeDownloadsKeepsOnlyTheShownOne() throws {
        let fm = FileManager.default
        let a = fm.temporaryDirectory.appendingPathComponent(FileLinks.downloadDirPrefix + "test-a")
        let b = fm.temporaryDirectory.appendingPathComponent(FileLinks.downloadDirPrefix + "test-b")
        let other = fm.temporaryDirectory.appendingPathComponent("not-ours-\(UUID().uuidString)")
        for d in [a, b, other] { try fm.createDirectory(at: d, withIntermediateDirectories: true) }
        FileLinks.purgeDownloads(except: b)
        XCTAssertFalse(fm.fileExists(atPath: a.path))
        XCTAssertTrue(fm.fileExists(atPath: b.path))
        XCTAssertTrue(fm.fileExists(atPath: other.path))
        FileLinks.purgeDownloads()
        XCTAssertFalse(fm.fileExists(atPath: b.path))
        try? fm.removeItem(at: other)
    }

    func testPurgeDownloadsOfOneMachine() throws {
        let fm = FileManager.default
        let mine = fm.temporaryDirectory.appendingPathComponent(FileLinks.downloadDirPrefix(machineId: "m-private") + "x")
        let theirs = fm.temporaryDirectory.appendingPathComponent(FileLinks.downloadDirPrefix(machineId: "m-public") + "y")
        for d in [mine, theirs] { try fm.createDirectory(at: d, withIntermediateDirectories: true) }
        XCTAssertEqual(FileLinks.downloadDirPrefix(machineId: "m-private"), FileLinks.downloadDirPrefix(machineId: "m-private"))
        FileLinks.purgeDownloads(machineId: "m-private")
        XCTAssertFalse(fm.fileExists(atPath: mine.path))
        XCTAssertTrue(fm.fileExists(atPath: theirs.path))
        try? fm.removeItem(at: theirs)
    }

    func testRewriteTildeLinkIsPlainText() {
        // Агент не раскрывает `~`: ссылка становится текстом и в сессии, и без неё (как веб).
        for linked in [true, false] {
            XCTAssertEqual(FileLinks.rewrite("см. [заметки](~/notes/a.md) и [сайт](https://x.com)", linked: linked),
                           "см. заметки и [сайт](https://x.com)")
        }
    }

    func testRewriteWithoutLinksIsIdentity() {
        XCTAssertEqual(FileLinks.rewrite("просто текст", linked: true), "просто текст")
    }

    func testRewriteSkipsQuotedAndIndentedCode() {
        let keep = [
            "> ```\n> [x](/home/u/a.pdf)\n> ```",
            "   ```\n[x](/home/u/a.pdf)\n   ```",
            "текст\n\n    [x](/home/u/a.pdf)\n    ещё",
            "\t[x](/home/u/a.pdf)",
        ]
        for md in keep { XCTAssertEqual(FileLinks.rewrite(md, linked: true), md, md) }
        // Вложенный пункт списка с отступом — не код.
        let list = FileLinks.rewrite("- пункт\n\n    - [x](/home/u/a.pdf)", linked: true)
        XCTAssertTrue(list.contains("[x](ccremote-file:"))
        // Продолжение абзаца с отступом без пустой строки — тоже не код.
        let cont = FileLinks.rewrite("абзац\n    [x](/home/u/a.pdf)", linked: true)
        XCTAssertTrue(cont.contains("[x](ccremote-file:"))
    }

    func testRewriteReferenceDefinitionsAndAutolinks() {
        let ref = FileLinks.rewrite("см. [док][d]\n\n[d]: /home/u/a.pdf \"Заголовок\"", linked: true)
        XCTAssertTrue(ref.contains("[d]: ccremote-file:%2Fhome%2Fu%2Fa.pdf \"Заголовок\""), ref)
        XCTAssertEqual(FileLinks.rewrite("[d]: /home/u/a.pdf", linked: false), "[d]: /home/u/a.pdf", "без контекста не трогаем")
        XCTAssertEqual(FileLinks.rewrite("[d]: https://x.com/a", linked: true), "[d]: https://x.com/a")
        let auto = FileLinks.rewrite("файл <file:///home/u/a%20b.pdf> готов", linked: true)
        XCTAssertTrue(auto.contains("[a b.pdf](ccremote-file:%2Fhome%2Fu%2Fa%20b.pdf)"), auto)
        XCTAssertEqual(FileLinks.rewrite("файл <file:///home/u/a.pdf> готов", linked: false), "файл a.pdf готов")
        XCTAssertEqual(FileLinks.rewrite("<https://x.com> и <b>", linked: true), "<https://x.com> и <b>")
    }

    func testRewriteUnescapesDestination() {
        let out = FileLinks.rewrite(#"[x](/srv/x\_y.pdf)"#, linked: true)
        XCTAssertTrue(out.contains("ccremote-file:%2Fsrv%2Fx_y.pdf"), out)
    }

    func testWwwWithSlashIsASite() {
        XCTAssertNil(t("www.example.com/files/a.pdf"))
        XCTAssertNil(t("WWW.example.com/a.pdf"))
    }

    func testRewriteCRLFFenceClosesAndPrivateMessage() {
        let md = "```\r\n[x](/home/u/a.pdf)\r\n```\r\n[y](/home/u/b.pdf)"
        let out = FileLinks.rewrite(md, linked: true)
        XCTAssertTrue(out.contains("[x](/home/u/a.pdf)"), "внутри ограждения не трогаем")
        XCTAssertTrue(out.contains("[y](ccremote-file:"), "после закрытого ограждения ссылки живые: \(out)")
        XCTAssertEqual(FileLinks.message(for: ClientError.rpc(FileLinks.privateMachineMessage), path: "/a"),
                       FileLinks.privateMachineMessage)
    }

    // MARK: Chips

    func testChipPaths() {
        let text = """
        - [Конспект PDF](/home/agent/data/live/Конспект.pdf)
        Архив: `/srv/out/Исходники.zip`, видео output/clip.mp4.
        Картинка /tmp/a.png не чип, README.md тоже.
        """
        XCTAssertEqual(FileLinks.chipPaths(in: text),
                       ["/home/agent/data/live/Конспект.pdf", "/srv/out/Исходники.zip", "output/clip.mp4"])
        XCTAssertEqual(FileLinks.chipPaths(in: "см. https://x.com/a/b.pdf"), [])
        XCTAssertEqual(FileLinks.chipPaths(in: "прочитай report.pdf"), [], "голое имя — слово")
        XCTAssertEqual(FileLinks.chipPaths(in: "`/srv/my dir/Отчёт 1.docx`"), ["/srv/my dir/Отчёт 1.docx"])
    }

    func testPeekable() {
        XCTAssertTrue(FileLinks.isPeekable("/a/b.PNG"))
        XCTAssertTrue(FileLinks.isPeekable("x/y.md"))
        XCTAssertFalse(FileLinks.isPeekable("/a/b.pdf"))
    }

    // MARK: Errors

    func testErrorMessages() {
        func m(_ s: String) -> String { FileLinks.message(for: ClientError.rpc(s), path: "/srv/x/a.pdf") }
        let outside = "Файл вне папки проекта — из приложения его не открыть. Попросите агента выложить файл ссылкой."
        XCTAssertEqual(m("path escapes working directory"), outside)
        XCTAssertEqual(m("Read-only workspace access"), outside)
        XCTAssertEqual(m("outside this project"), outside)
        XCTAssertEqual(m("ENOENT: no such file"), "Файла уже нет: a.pdf")
        XCTAssertEqual(m("Not Found"), "Файла уже нет: a.pdf")
        XCTAssertEqual(m("EISDIR: illegal operation on a directory"), "Это папка, а не файл: /srv/x/a.pdf")
        XCTAssertEqual(m("is a directory"), "Это папка, а не файл: /srv/x/a.pdf")
        XCTAssertEqual(m("boom"), "Не удалось открыть файл: boom")
        XCTAssertEqual(FileLinks.message(for: FileDownloadError.tooLarge(70_000_000), path: "/a"),
                       "Файл больше 64 МБ — откройте его на компьютере или попросите агента выложить ссылкой.")
    }
}
