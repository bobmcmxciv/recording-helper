package com.bob.recordinghelper.local

import net.sourceforge.pinyin4j.PinyinHelper
import org.json.JSONArray
import org.json.JSONObject

/** One portable catalog format; legacy entities never acquire confirmed aliases implicitly. */
data class PersonAlias(val value: String, val confirmed: Boolean = false)
data class KnownPerson(val id: String, val name: String, val type: String = "person", val notes: String = "", val aliases: List<PersonAlias> = emptyList())

class PeopleCatalog(val people: List<KnownPerson> = emptyList()) {
    init {
        require(people.size <= 500 && people.map { it.id }.distinct().size == people.size) { "人物数量超限或编号重复" }
        people.forEach { p ->
            require(p.id.length in 1..100 && p.name.length in 1..80 && p.name == p.name.trim() && p.notes.length <= 300 && p.type in setOf("person", "org", "term")) { "人物资料格式无效" }
            require(p.aliases.size <= 40 && p.aliases.all { it.value.length in 1..80 && it.value == it.value.trim() && it.value != p.name } && p.aliases.map { it.value }.distinct().size == p.aliases.size) { "别名无效或重复" }
        }
    }
    private val sounds by lazy { people.associate { p ->
        p.id to (listOf(p.name) + p.aliases.filter { it.confirmed }.map { it.value }).map(::pronunciation).distinct()
    } }
    private val fuzzySounds by lazy { sounds.mapValues { (_, values) -> values.map(::soundKey) } }

    fun candidates(text: String, title: String): List<KnownPerson> {
        val context = "$title\n$text"
        val spoken = pronunciation(context)
        val fuzzySpoken = soundKey(spoken)
        return people.map { p ->
            val exact = if (context.contains(p.name)) 8 else 0
            val alias = if (p.aliases.any { it.confirmed && context.contains(it.value) }) 6 else 0
            val phonetic = if (sounds.getValue(p.id).any { it.length >= 4 && spoken.contains(it) }) 4
                else if (fuzzySounds.getValue(p.id).any { it.length >= 4 && fuzzySpoken.contains(it) }) 1 else 0
            val role = if (roleMatches(p, context)) 2 else 0
            p to (exact + alias + phonetic + role)
        }.filter { it.second > 0 }.sortedWith(compareByDescending<Pair<KnownPerson, Int>> { it.second }.thenBy { it.first.id })
            .take(12).map { it.first }
    }

    fun automaticPerson(person: KnownPerson, before: String): Boolean {
        if (people.any { it.id != person.id && it.name == before }) return false
        val owners = people.filter { p -> p.name == before || p.aliases.any { it.value == before && it.confirmed } }
        return owners.size == 1 && owners.single().id == person.id
    }

    fun prompt(rows: List<KnownPerson>): String = JSONArray(rows.map { p ->
        JSONObject().put("id", p.id).put("name", p.name).put("type", p.type).put("notes", TranscriptCorrections.clip(p.notes, 80))
            .put("aliases", JSONArray(p.aliases.filter { it.confirmed }.take(4).map { JSONObject().put("value", it.value).put("confirmed", true) }))
    }).toString()

    fun encode(): String = JSONObject().put("schema", 1).put("people", JSONArray(people.map { p ->
        JSONObject().put("id", p.id).put("name", p.name).put("type", p.type).put("notes", p.notes)
            .put("aliases", JSONArray(p.aliases.map { JSONObject().put("value", it.value).put("confirmed", it.confirmed) }))
    })).toString()

    /** Imports merge by stable ID; never silently rename or downgrade an existing confirmed alias. */
    fun merge(incoming: PeopleCatalog): PeopleCatalog {
        val merged = people.associateByTo(linkedMapOf()) { it.id }
        for (p in incoming.people) {
            val old = merged[p.id]
            require(old == null || old.name == p.name && old.type == p.type) { "编号 ${p.id} 的名称或类型冲突，请先核对" }
            if (old == null) merged[p.id] = p
            else {
                val aliases = old.aliases.associateByTo(linkedMapOf()) { it.value }
                p.aliases.forEach { a -> aliases[a.value] = PersonAlias(a.value, a.confirmed || aliases[a.value]?.confirmed == true) }
                merged[p.id] = old.copy(notes = old.notes.ifBlank { p.notes }, aliases = aliases.values.toList())
            }
        }
        return PeopleCatalog(merged.values.toList())
    }

    companion object {
        /** Retrieval only: these confusions never establish identity or confirm an alias. */
        private fun soundKey(value: String): String = value.replace("zh", "z").replace("ch", "c").replace("sh", "s")
            .replace("ang", "an").replace("eng", "en").replace("ing", "in")
        fun pronunciation(text: String): String = buildString {
            for (ch in text.lowercase()) {
                val syllables = PinyinHelper.toHanyuPinyinStringArray(ch)
                if (!syllables.isNullOrEmpty()) append(syllables[0].trimEnd { it.isDigit() }.replace("u:", "v"))
                else if (ch.isLetterOrDigit()) append(ch)
            }
        }
        private fun roleMatches(p: KnownPerson, context: String): Boolean =
            p.notes.split(' ', '，', '、', '/', ';', '；', '\n').any { it.length in 2..20 && context.contains(it) }

        fun decode(body: String): PeopleCatalog {
            require(body.toByteArray(Charsets.UTF_8).size <= 1_048_576) { "人物清单超过 1 MiB" }
            val trimmed = body.trim()
            val objectValue = if (trimmed.startsWith("{")) JSONObject(trimmed) else null
            val portable = objectValue?.has("people") == true
            if (portable) require(objectValue!!.optInt("schema") == 1) { "人物清单版本不支持" }
            val rows = if (portable) objectValue!!.getJSONArray("people") else objectValue?.getJSONArray("entities") ?: JSONArray(trimmed)
            require(rows.length() <= 500) { "人物清单最多 500 条" }
            val mergedAliases = linkedMapOf<String, MutableList<String>>()
            val persons = mutableListOf<KnownPerson>()
            for (i in 0 until rows.length()) {
                val row = rows.getJSONObject(i)
                val id = if (portable) row.getString("id") else "legacy-${row.get("id")}" // old API IDs retain identity
                val name = row.getString("name").trim()
                val aliasRows = row.optJSONArray("aliases") ?: JSONArray()
                val aliases = (0 until aliasRows.length()).map { j ->
                    val item = aliasRows.get(j)
                    if (portable) (item as JSONObject).let { PersonAlias(it.getString("value").trim(), it.getBoolean("confirmed")) }
                    else PersonAlias(item.toString().trim(), false)
                }.filter { it.value.isNotEmpty() && it.value != name }.distinctBy { it.value }
                if (!portable && !row.isNull("merged_into") && row.has("merged_into")) {
                    mergedAliases.getOrPut("legacy-${row.get("merged_into")}") { mutableListOf() }.addAll(listOf(name) + aliases.map { it.value })
                } else persons.add(KnownPerson(id, name, row.optString("type", "person"), if (row.isNull("notes")) "" else row.optString("notes"), aliases))
            }
            for ((target, names) in mergedAliases) {
                val index = persons.indexOfFirst { it.id == target }
                require(index >= 0) { "合并人物的目标缺失；请导出未合并的完整人物清单" }
                val person = persons[index]
                persons[index] = person.copy(aliases = (person.aliases + names.filter { it != person.name }.map { PersonAlias(it) }).distinctBy { it.value })
            }
            return PeopleCatalog(persons)
        }
    }
}
