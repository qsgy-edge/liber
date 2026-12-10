package tool.jsonpath

import com.google.gson.GsonBuilder
import io.legado.app.model.analyzeRule.AnalyzeByJSonPath
import java.io.File

private data class ListFixtures(
    val baseline: String,
    val library: String,
    val documents: Map<String, String>,
    val cases: List<Case>,
)

private data class ListRow(val stringList: List<String>, val list: List<Any?>?)
private data class SelectedGolden(val scalar: Map<String, Row>, val lists: Map<String, ListRow>)

private fun <T> observe(
    documents: Map<String, String>,
    cases: List<Case>,
    read: (AnalyzeByJSonPath, String) -> T,
): Map<String, T> {
    check(cases.map { it.name }.distinct().size == cases.size) { "duplicate case name" }
    return cases.associate { case ->
        val document = documents.getValue(case.document)
        val first = read(AnalyzeByJSonPath(document), case.rule)
        val second = read(AnalyzeByJSonPath(document), case.rule)
        check(first == second) { "${case.name} is not deterministic" }
        case.name to first
    }
}

fun main(args: Array<String>) {
    require(args.size == 3) { "usage: SelectedJsonPathOracleKt <scalar corpus> <list corpus> <output>" }
    val gson = GsonBuilder().setPrettyPrinting().disableHtmlEscaping().serializeNulls().create()
    val scalar = gson.fromJson(File(args[0]).readText(), Fixtures::class.java)
    val lists = gson.fromJson(File(args[1]).readText(), ListFixtures::class.java)
    check(scalar.cases.size == 85 && scalar.baseline == "14dd24945b2914ce2708b8abaa4ee67ceef892af")
    check(lists.baseline == "a7d37f1707a70a459ad708f4fe79341d1e42d716")
    check(lists.library == "com.jayway.jsonpath:json-path:3.0.0")
    val scalarRows = observe(scalar.documents, scalar.cases) { reader, rule ->
        val raw = runCatching { reader.getObject(rule) }
        Row(reader.getString(rule), raw.fold({ "ok" }, { "error:${it.javaClass.name}" }))
    }
    val listRows = observe(lists.documents, lists.cases) { reader, rule ->
        ListRow(reader.getStringList(rule), reader.getList(rule))
    }
    File(args[2]).writeText(gson.toJson(SelectedGolden(scalarRows, listRows)), Charsets.UTF_8)
    println("wrote ${scalarRows.size} scalar and ${listRows.size} paired list rows (each observed twice) from ${lists.baseline} (${lists.library})")
}
