package net.hegai.code.core

import org.junit.Assert.*
import org.junit.Test

class NewProjectTest {
    @Test fun `capitals are folded and the form can say so`() {
        assertEquals("myapp", NewProject.folderName(" MyApp "))
        assertTrue(NewProject.foldsCase("MyApp")); assertFalse(NewProject.foldsCase("myapp"))
        assertNull(NewProject.blocker(true, "MyApp", ""))
    }
    @Test fun `every grey button has a reason`() {
        assertEquals("Выберите машину", NewProject.blocker(false, "x", ""))
        assertEquals("Введите имя папки", NewProject.blocker(true, "  ", ""))
        assertNotNull(NewProject.blocker(true, "проект", ""))
        assertNotNull(NewProject.blocker(true, "-x", ""))
        assertNotNull(NewProject.blocker(true, "x", "git@host:a/b.git"))
        assertNull(NewProject.blocker(true, "x", "https://host/a/b.git"))
    }
}
