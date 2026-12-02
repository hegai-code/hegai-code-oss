package net.hegai.code.core

import org.junit.Assert.*
import org.junit.Test
import java.io.ByteArrayOutputStream

/** Spec `.agent/SPEC.md` points 1, 3, 4: the same cases as web `fileLinkTarget` / ios FileLinks. */
class FileLinksTest {
    private fun t(s: String) = FileLinks.target(s)

    @Test fun fileUrlAndAbsolute() {
        assertEquals("/home/a/b.pdf", t("file:///home/a/b.pdf"))
        assertEquals("/home/a/Отчёт 1.pdf", t("file:///home/a/%D0%9E%D1%82%D1%87%D1%91%D1%82%201.pdf"))
        assertEquals("/home/agent/data/Конспект_текст.docx", t("/home/agent/data/Конспект_текст.docx"))
        assertEquals("/srv/x/a.md", t("/srv/x/a.md"))
        assertEquals("/Users/p/a.zip", t("/Users/p/a.zip"))
    }

    @Test fun hubRoutesAreNotFiles() {
        assertNull(t("/w/reports/12"))
        assertNull(t("/dl/app.apk"))
        assertNull(t("/api/x"))
    }

    @Test fun windowsAndHome() {
        assertEquals("C:\\Users\\a\\b.pdf", t("C:\\Users\\a\\b.pdf"))
        assertEquals("C:/x/b.pdf", t("C:/x/b.pdf"))
        assertNull(t("~/notes/a.md"))  // the agent does not expand ~
    }

    @Test fun relative() {
        assertEquals("content/README.md", t("content/README.md"))
        assertEquals("./x.pdf", t("./x.pdf"))
        assertEquals("output/a b/x.zip", t("output/a b/x.zip"))
        assertEquals("report.md", t("report.md"))
        assertEquals("out/dir", t("out/dir"))
        assertNull(t("README"))
        assertNull(t("word"))
        assertNull(t("www.example.com"))
    }

    @Test fun notFiles() {
        assertNull(t("https://example.com/a.pdf"))
        assertNull(t("http://example.com/a"))
        assertNull(t("mailto:a@b.c"))
        assertNull(t("tel:+7900"))
        assertNull(t("ccremote://connect?x=1"))
        assertNull(t("#anchor"))
        assertNull(t("?q=1"))
        assertNull(t("//host/a.pdf"))
        assertNull(t(""))
    }

    @Test fun lineTailsAndDecoding() {
        assertEquals("/home/a/m.mjs", t("/home/a/m.mjs:28"))
        assertEquals("/home/a/m.mjs", t("/home/a/m.mjs:28:3"))
        assertEquals("/home/a/m.mjs", t("/home/a/m.mjs#L28"))
        assertEquals("/home/a/m.mjs", t("/home/a/m.mjs#L28-L40"))
        assertEquals("C:\\x\\a.kt", t("C:\\x\\a.kt:12"))
        assertEquals("C:\\x\\a.kt", t("C:\\x\\a.kt"))
        assertEquals("/home/a/50%.pdf", t("/home/a/50%.pdf"))
        assertEquals("/home/a/a+b.pdf", t("/home/a/a+b.pdf"))
        assertEquals("/home/a/%zz.pdf", t("/home/a/%zz.pdf"))
        assertEquals("/home/a/%FF.pdf", t("/home/a/%FF.pdf"))
    }

    @Test fun reviewFixes() {
        assertNull(t("example.com")); assertNull(t("site.ru"))
        assertEquals("report.md", t("report.md")); assertEquals("f.mjs", t("f.mjs:28")); assertEquals("report.md", t("report.md:28:3"))
        assertEquals("README.md", t("README.md#install"))
        assertEquals("C:/x/a.pdf", t("file:///C:/x/a.pdf"))
        assertEquals("C:\\work\\a.docx", t("C:%5Cwork%5Ca.docx"))
        assertEquals("/home/a/b.pdf", t("/home/a/b.pdf#page=2")); assertEquals("/home/a/b.pdf", t("/home/a/b.pdf?x=1"))
        assertEquals("/home/a/b#1.pdf", t("/home/a/b%231.pdf")); assertEquals("/home/a/b?.pdf", t("/home/a/b%3F.pdf"))
        assertEquals("docs/Отчёт 1.md", t("docs/%D0%9E%D1%82%D1%87%D1%91%D1%82%201.md"))
    }

    @Test fun wwwIsASiteNotAFile() {
        assertNull(t("www.example.com/files/a.pdf"))
        assertNull(t("WWW.example.com/a.pdf"))
        assertEquals(emptyList<String>(), FileLinks.find("[PDF](www.example.com/files/a.pdf)"))
    }

    @Test fun encodedTailsStayInTheName() {
        assertEquals("/home/a/report.md#L12", t("/home/a/report.md%23L12"))
        assertEquals("/home/a/f.mjs:28", t("/home/a/f.mjs%3A28"))
        assertEquals("/home/a/f.mjs", t("/home/a/f.mjs:28"))
    }

    @Test fun resolveFromMarkdownFolder() {
        assertEquals("docs/api/guide.md", FileLinks.resolveFrom("docs/api/README.md", "guide.md"))
        assertEquals("docs/x.md", FileLinks.resolveFrom("docs/api/README.md", "../x.md"))
        assertEquals("guide.md", FileLinks.resolveFrom("README.md", "./guide.md"))
        assertEquals("../a.md", FileLinks.resolveFrom("README.md", "../a.md"))
        assertEquals("/srv/p/docs/b.md", FileLinks.resolveFrom("/srv/p/docs/a.md", "b.md"))
        assertEquals("/srv/q.md", FileLinks.resolveFrom("/srv/p/docs/a.md", "/srv/q.md"))
        assertEquals("/b.md", FileLinks.resolveFrom("/a.md", "../../b.md"))
    }

    @Test fun chipsFindFiles() {
        assertEquals(listOf("/home/a/x.pdf", "/home/a/b.docx"), FileLinks.find("[PDF](/home/a/x.pdf) и `/home/a/b.docx`."))
        assertEquals(listOf("/srv/my dir/Исходники.zip"), FileLinks.find("Архив: `/srv/my dir/Исходники.zip`"))
        assertEquals(emptyList<String>(), FileLinks.find("см. https://x.com/a/b.pdf и report.pdf"))
        assertEquals(emptyList<String>(), FileLinks.find("/srv/a/b.png"))
        assertEquals(listOf("out/x.csv"), FileLinks.find("вот out/x.csv"))
    }

    @Test fun errorTexts() {
        val outside = "Файл вне папки проекта — из приложения его не открыть. Попросите агента выложить файл ссылкой."
        assertEquals(outside, FileLinks.errorMessage("path escapes working directory", "/etc/x.pdf"))
        assertEquals(outside, FileLinks.errorMessage("Read-only workspace access", "/a/b.pdf"))
        assertEquals("Файла уже нет: b.pdf", FileLinks.errorMessage("ENOENT: no such file", "/a/b.pdf"))
        assertEquals("Файла уже нет: b.pdf", FileLinks.errorMessage("File Not Found", "/a/b.pdf"))
        assertEquals("Это папка, а не файл: /a/b", FileLinks.errorMessage("EISDIR: illegal operation on a directory", "/a/b"))
        assertEquals("Это папка, а не файл: /a/b", FileLinks.errorMessage("path is a directory", "/a/b"))
        assertEquals("Не удалось открыть файл: boom", FileLinks.errorMessage("boom", "/a/b.pdf"))
    }

    private fun win(offset: Long, data: ByteArray, size: Long, mtime: Double = 1.0, eof: Boolean) =
        DownloadWindow(offset, data.size, size, mtime, eof, data)

    @Test fun assemblerStitchesWindows() {
        val sink = ByteArrayOutputStream()
        val a = DownloadAssembler(sink, 100, 3)
        assertEquals(0L to 3, a.next())
        a.accept(win(0, byteArrayOf(1, 2, 3), 5, eof = false))
        assertFalse(a.done)
        assertEquals(3L to 3, a.next())
        a.accept(win(3, byteArrayOf(4, 5), 5, eof = true))
        assertTrue(a.done)
        assertArrayEquals(byteArrayOf(1, 2, 3, 4, 5), sink.toByteArray())
    }

    @Test fun assemblerRefusesChangedOversizeAndLies() {
        val a = DownloadAssembler(ByteArrayOutputStream(), 100, 3)
        a.accept(win(0, byteArrayOf(1, 2, 3), 5, eof = false))
        assertThrows(FileChangedException::class.java) { a.accept(win(3, byteArrayOf(4, 5), 5, mtime = 2.0, eof = true)) }
        val big = DownloadAssembler(ByteArrayOutputStream(), 4, 3)
        val e = assertThrows(DownloadException::class.java) { big.accept(win(0, byteArrayOf(1, 2, 3), 5, eof = false)) }
        assertEquals(FileLinks.TOO_LARGE, e.message)
        val liar = DownloadAssembler(ByteArrayOutputStream(), 100, 3)
        assertThrows(DownloadException::class.java) { liar.accept(win(1, byteArrayOf(1), 5, eof = false)) }
        // An empty file: one eof window of zero bytes is a finished download.
        val empty = DownloadAssembler(ByteArrayOutputStream(), 100, 3)
        empty.accept(win(0, byteArrayOf(), 0, eof = true))
        // An end before the advertised size, or a window past it, is never handed on as a file.
        val early = DownloadAssembler(ByteArrayOutputStream(), 100, 3)
        early.accept(win(0, byteArrayOf(1, 2, 3), 5, eof = false))
        assertThrows(DownloadException::class.java) { early.accept(win(3, byteArrayOf(4), 5, eof = true)) }
        val over = DownloadAssembler(ByteArrayOutputStream(), 100, 3)
        assertThrows(DownloadException::class.java) { over.accept(win(0, byteArrayOf(1, 2, 3), 2, eof = false)) }
        val notEnd = DownloadAssembler(ByteArrayOutputStream(), 100, 3)
        assertThrows(DownloadException::class.java) { notEnd.accept(win(0, byteArrayOf(1, 2, 3), 3, eof = false)) }
        assertTrue(empty.done)
    }

    @Test fun mimeByExtension() {
        assertEquals("application/pdf", FileLinks.mime("/a/B.PDF"))
        assertEquals("application/octet-stream", FileLinks.mime("/a/b.xyz"))
    }
}
