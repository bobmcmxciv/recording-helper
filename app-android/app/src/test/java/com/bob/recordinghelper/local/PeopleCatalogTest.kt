package com.bob.recordinghelper.local

import org.junit.Assert.*
import org.junit.Test

class PeopleCatalogTest {
    @Test fun legacyAliasesRemainUnconfirmedAndMergedNamesKeepStableTarget() {
        val legacy = """{"entities":[{"id":1,"name":"林铭","type":"person","aliases":["林明"],"notes":null},{"id":2,"name":"小林","aliases":[],"merged_into":1}]}"""
        val catalog = PeopleCatalog.decode(legacy)
        val person = catalog.people.single()
        assertEquals("legacy-1", person.id)
        assertEquals(setOf("林明", "小林"), person.aliases.map { it.value }.toSet())
        assertTrue(person.aliases.none { it.confirmed })
        assertFalse(catalog.prompt(listOf(person)).contains("小林"))
        assertFalse(catalog.automaticPerson(person, "林明"))
    }
    @Test fun reimportPreservesConfirmationAndDoesNotDuplicateAliases() {
        val old = PeopleCatalog(listOf(KnownPerson("legacy-1", "林铭", aliases = listOf(PersonAlias("林明", true)))))
        val incoming = PeopleCatalog.decode("""[{"id":1,"name":"林铭","aliases":["林明","小林"]}]""")
        val result = old.merge(incoming).merge(incoming)
        assertEquals(2, result.people.single().aliases.size)
        assertTrue(result.people.single().aliases.single { it.value == "林明" }.confirmed)
        assertFalse(result.people.single().aliases.single { it.value == "小林" }.confirmed)
        assertEquals(result.encode(), PeopleCatalog.decode(result.encode()).encode())
    }
    @Test fun sameIdCannotSilentlyRenameSomeone() {
        val catalog = PeopleCatalog(listOf(KnownPerson("p", "林铭")))
        try { catalog.merge(PeopleCatalog(listOf(KnownPerson("p", "林敏")))); fail("Conflicting identity merged") }
        catch (_: IllegalArgumentException) {}
        assertEquals("林铭", catalog.people.single().name)
    }
    @Test fun phoneticRetrievalDoesNotPromoteUnconfirmedIdentity() {
        val person = KnownPerson("p", "林铭")
        val catalog = PeopleCatalog(listOf(person))
        assertEquals(listOf("p"), catalog.candidates("请林明提交报告。", "").map { it.id })
        assertFalse(catalog.automaticPerson(person, "林明"))
        val unknown = KnownPerson("q", "赵强", aliases = listOf(PersonAlias("预算对接人", false)))
        val withUnknown = PeopleCatalog(listOf(unknown))
        assertTrue(withUnknown.candidates("预算对接人已回复。", "").isEmpty())
    }
    @Test fun nearHomophonesAndConfirmedAliasPronunciationAreCandidatesNotIdentity() {
        val person = KnownPerson("p", "林铭", aliases = listOf(PersonAlias("林老师", true)))
        val catalog = PeopleCatalog(listOf(person))
        assertEquals(listOf("p"), catalog.candidates("请林民提交报告。", "").map { it.id })
        assertEquals(listOf("p"), catalog.candidates("请林老实提交报告。", "").map { it.id })
        assertFalse(catalog.automaticPerson(person, "林民"))
        assertFalse(catalog.automaticPerson(person, "林老实"))
    }

    @Test fun sharedConfirmedAliasIsAmbiguousAndCannotOverrideCanonicalName() {
        val a = KnownPerson("a", "林铭", aliases = listOf(PersonAlias("林老师", true)))
        val b = KnownPerson("b", "林敏", aliases = listOf(PersonAlias("林老师", true), PersonAlias("林铭", true)))
        val catalog = PeopleCatalog(listOf(a, b))
        assertFalse(catalog.automaticPerson(a, "林老师"))
        assertFalse(catalog.automaticPerson(b, "林铭"))
    }
}
