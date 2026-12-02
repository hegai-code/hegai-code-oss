package net.hegai.code

import net.hegai.code.core.FileLinks
import org.commonmark.node.AbstractVisitor
import org.commonmark.node.Link
import org.commonmark.parser.Parser
import org.junit.Assert.assertEquals
import org.junit.Test

/** Markwon hands `linkResolver` the commonmark destination: it must still classify as the file the agent wrote. */
class MarkdownLinksTest {
    private fun targets(md: String): List<String?> {
        val out = mutableListOf<String?>()
        Parser.builder().build().parse(md).accept(object : AbstractVisitor() {
            override fun visit(link: Link) { out += FileLinks.target(link.destination) }
        })
        return out
    }

    @Test fun destinationsSurvive() {
        assertEquals(listOf<String?>("C:\\x.docx"), targets("[a](C:\\x.docx)"))
        assertEquals(listOf<String?>("/home/a/b.pdf"), targets("[a](file:///home/a/b.pdf)"))
        assertEquals(listOf<String?>("f.mjs"), targets("[a](f.mjs:28)"))
        assertEquals(listOf<String?>("/home/agent/Конспект текст.docx"), targets("[a](</home/agent/Конспект текст.docx>)"))
        assertEquals(listOf<String?>("/home/agent/Конспект.docx"), targets("[a](/home/agent/Конспект.docx)"))
    }
}
