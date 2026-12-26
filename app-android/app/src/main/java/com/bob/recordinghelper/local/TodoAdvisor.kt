package com.bob.recordinghelper.local

import com.bob.recordinghelper.llm.TextModel
import com.bob.recordinghelper.ui.Ui
import org.json.JSONArray
import org.json.JSONObject
import java.time.Instant
import java.time.LocalDate
import java.time.ZoneId
import java.time.temporal.ChronoUnit

/**
 * Portfolio-level diagnosis and triage for open todos (aligned 1:1 with iOS `TodoAdvisor.swift`).
 * Groups open todos into 5 themes, identifies stale items (older than threshold or declined promotional calls)
 * and likely-done items (instant lookups or past relative deadlines), and optionally refines verdicts with LLM.
 */
object TodoAdvisor {
    enum class Verdict(val id: String, val label: String) {
        KEEP_ACTIVE("keep_active", "需继续推进"),
        LIKELY_DONE("likely_done", "疑似已完成"),
        STALE_IGNORE("stale_ignore", "久远/做不做无所谓");

        companion object {
            fun fromId(raw: String?): Verdict = when (raw?.trim()?.lowercase()) {
                "likely_done" -> LIKELY_DONE
                "stale_ignore" -> STALE_IGNORE
                else -> KEEP_ACTIVE
            }
        }
    }

    data class ItemAdvice(
        val todoId: String,
        val title: String,
        val theme: String,
        var verdict: Verdict,
        var reason: String,
        val ageDays: Int,
        val sourceTitle: String?,
    )

    data class ThemeGroup(
        val name: String,
        val icon: String,
        val items: List<ItemAdvice>,
    )

    data class Report(
        val generatedAtMs: Long,
        val totalOpen: Int,
        val staleThresholdDays: Int,
        val executiveSummary: String,
        val groups: List<ThemeGroup>,
        val staleItems: List<ItemAdvice>,
        val likelyDoneItems: List<ItemAdvice>,
        val keepItems: List<ItemAdvice>,
        val usedAI: Boolean,
        val aiModelLabel: String = "",
    )

    private val INSTANT_ACTION_WORDS = listOf(
        "查找", "查看", "发一下", "发给", "告知", "确认一下", "看一眼", "问一下", "密码", "登录信息", "复制", "核实"
    )
    private val PROMO_WORDS = listOf(
        "套餐", "流量", "优惠", "宽带", "促销", "活动", "退订", "客服", "回访", "推销"
    )
    private val DECLINED_WORDS = listOf(
        "不需要", "不用了", "算了", "不办", "暂不需要", "先不用", "不考虑"
    )

    fun buildInstantReport(
        todos: List<JSONObject>,
        recordingsById: Map<String, JSONObject>,
        nowMs: Long = System.currentTimeMillis(),
        staleThresholdDays: Int = 14,
    ): Report {
        val openTodos = todos.filter { !it.optBoolean("done") && !it.optBoolean("deleted") }
        val today = Instant.ofEpochMilli(nowMs).atZone(ZoneId.systemDefault()).toLocalDate()
        val advices = ArrayList<ItemAdvice>(openTodos.size)

        for (t in openTodos) {
            val id = t.optString("id")
            val title = t.optString("title")
            val rid = t.optString("recordingId")
            val rec = if (rid.isNotBlank()) recordingsById[rid] else null
            val recDate: LocalDate = rec?.optString("occurredAt")?.let { Ui.localDate(it) }
                ?: Instant.ofEpochMilli(t.optLong("createdAt", nowMs)).atZone(ZoneId.systemDefault()).toLocalDate()
            val ageDays = maxOf(0, ChronoUnit.DAYS.between(recDate, today).toInt())

            val recTitle = rec?.optString("title").orEmpty()
            val recSummary = rec?.optString("summary").orEmpty()
            val evidence = t.optString("evidence")
            val combined = "$title $evidence $recTitle $recSummary"
            val theme = classifyTheme(combined, t.optString("category"))
            val (verdict, reason) = evaluateVerdict(
                title = title,
                due = t.optString("due"),
                combined = combined,
                ageDays = ageDays,
                staleThresholdDays = staleThresholdDays,
            )
            advices.add(
                ItemAdvice(
                    todoId = id,
                    title = title,
                    theme = theme.name,
                    verdict = verdict,
                    reason = reason,
                    ageDays = ageDays,
                    sourceTitle = recTitle.ifBlank { null },
                )
            )
        }

        return assembleReport(
            advices = advices,
            totalOpen = openTodos.size,
            staleThresholdDays = staleThresholdDays,
            customSummary = null,
            usedAI = false,
            aiModelLabel = "",
            nowMs = nowMs,
        )
    }

    fun refineWithAi(
        model: TextModel,
        modelLabel: String,
        base: Report,
        onToken: (String) -> Unit = {},
    ): Report {
        if (base.totalOpen == 0) return base
        val allItems = (base.staleItems + base.likelyDoneItems + base.keepItems).take(30)
        val system = "你是个人效率与待办治理顾问。请审阅用户的未完成待办列表（含距今天数与来源录音），" +
            "用中文给出一句精炼的总体行动建议（executiveSummary，不超过100字），并判断每条事项属于：\n" +
            "- keep_active：近期有明确交付或跟进价值的事项\n" +
            "- likely_done：通话中顺手查信息/发密码/即时确认等大概率当时已做完的事项\n" +
            "- stale_ignore：距今超过 ${base.staleThresholdDays} 天、或营销推销已婉拒、做不做已无所谓的久远事项\n" +
            "只输出JSON：{\"executiveSummary\":\"总体建议\",\"decisions\":[{\"index\":1,\"verdict\":\"keep_active|likely_done|stale_ignore\",\"reason\":\"18字内简短理由\"}]}。"

        val lines = allItems.mapIndexed { idx, item ->
            "[${idx + 1}] 标题：${item.title} | 主题：${item.theme} | 距今：${item.ageDays}天 | 来源：${item.sourceTitle ?: "手动"} | 初判：${item.verdict.id}（${item.reason}）"
        }.joinToString("\n")

        val raw = model.chat(system, lines, 900) { piece ->
            if (piece.isNotEmpty()) onToken(piece)
        } ?: return base

        val o = JSONObject(LocalAnalysis.extractJson(raw))
        val summary = o.optString("executiveSummary").trim().takeIf { it.isNotEmpty() }
        val decisions = o.optJSONArray("decisions") ?: JSONArray()
        val decisionMap = HashMap<Int, Pair<Verdict, String>>()
        for (i in 0 until decisions.length()) {
            val d = decisions.optJSONObject(i) ?: continue
            val idx = d.optInt("index", -1)
            if (idx in 1..allItems.size) {
                val v = Verdict.fromId(d.optString("verdict"))
                val r = d.optString("reason").trim()
                decisionMap[idx] = v to r
            }
        }

        val updated = ArrayList<ItemAdvice>()
        val firstBatchIds = allItems.map { it.todoId }.toSet()
        for ((i, item) in allItems.withIndex()) {
            val dec = decisionMap[i + 1]
            if (dec != null) {
                updated.add(
                    item.copy(
                        verdict = dec.first,
                        reason = dec.second.ifBlank { item.reason },
                    )
                )
            } else {
                updated.add(item)
            }
        }
        // Keep any remaining items beyond the 30-item LLM window intact
        for (item in (base.staleItems + base.likelyDoneItems + base.keepItems)) {
            if (item.todoId !in firstBatchIds) updated.add(item)
        }

        return assembleReport(
            advices = updated,
            totalOpen = base.totalOpen,
            staleThresholdDays = base.staleThresholdDays,
            customSummary = summary,
            usedAI = true,
            aiModelLabel = modelLabel,
        )
    }

    private data class ThemeSpec(val name: String, val icon: String, val order: Int)

    private fun classifyTheme(text: String, category: String): ThemeSpec {
        val lower = text.lowercase()
        return when {
            listOf("服务器", "登录", "密码", "部署", "代码", "主机", "端口", "数据库", "ssh", "配置", "线上", "运维").any { lower.contains(it) } ->
                ThemeSpec("🖥️ 服务器与技术运维", "🖥️", 1)
            listOf("图像", "模型", "特征", "算法", "测试", "需求", "版本", "开发", "跑分", "转写", "接口").any { lower.contains(it) } ->
                ThemeSpec("🤖 AI 与产品研发", "🤖", 2)
            listOf("套餐", "流量", "话费", "宽带", "移动", "联通", "电信", "10086", "10000", "10010", "客服", "账单").any { lower.contains(it) } ->
                ThemeSpec("📞 运营商与账单通知", "📞", 3)
            category == "personal" || listOf("家里", "买", "医院", "快递", "孩子", "周末", "聚餐", "麻将", "超市", "牛奶", "机票", "酒店").any { lower.contains(it) } ->
                ThemeSpec("🏠 个人与家庭事务", "🏠", 4)
            else ->
                ThemeSpec("💼 综合工作与沟通", "💼", 5)
        }
    }

    private fun evaluateVerdict(
        title: String,
        due: String,
        combined: String,
        ageDays: Int,
        staleThresholdDays: Int,
    ): Pair<Verdict, String> {
        if (PROMO_WORDS.any { combined.contains(it) } && DECLINED_WORDS.any { combined.contains(it) }) {
            return Verdict.STALE_IGNORE to "通话中已婉拒推销/套餐，无需跟进"
        }
        if (ageDays >= staleThresholdDays) {
            return Verdict.STALE_IGNORE to "来源距今已 $ageDays 天，时效已过，做不做无所谓"
        }
        val isInstant = INSTANT_ACTION_WORDS.any { title.contains(it) }
        if (isInstant && ageDays >= 1) {
            return Verdict.LIKELY_DONE to "属通话后即时查询/发送动作（$ageDays 天前），通常当时已处理"
        }
        if ((due.contains("今天") || due.contains("今日") || due.contains("今晚") || due.contains("明天")) && ageDays >= 2) {
            return Verdict.LIKELY_DONE to "原定期限为“$due”（距今 $ageDays 天），大概率已办结或已过期"
        }
        if (isInstant) {
            return Verdict.LIKELY_DONE to "属即时性查询/核对小事，若已顺手处理可直接勾完"
        }
        return Verdict.KEEP_ACTIVE to (if (due.isNotBlank()) "期限：$due，建议优先跟进" else "近期有效事项，建议保留跟进")
    }

    private fun assembleReport(
        advices: List<ItemAdvice>,
        totalOpen: Int,
        staleThresholdDays: Int,
        customSummary: String?,
        usedAI: Boolean,
        aiModelLabel: String,
        nowMs: Long = System.currentTimeMillis(),
    ): Report {
        val stale = advices.filter { it.verdict == Verdict.STALE_IGNORE }
        val likelyDone = advices.filter { it.verdict == Verdict.LIKELY_DONE }
        val keep = advices.filter { it.verdict == Verdict.KEEP_ACTIVE }

        val themeOrder = listOf(
            "🖥️ 服务器与技术运维" to "🖥️",
            "🤖 AI 与产品研发" to "🤖",
            "📞 运营商与账单通知" to "📞",
            "🏠 个人与家庭事务" to "🏠",
            "💼 综合工作与沟通" to "💼",
        )
        val grouped = advices.groupBy { it.theme }
        val groups = themeOrder.mapNotNull { (name, icon) ->
            val list = grouped[name].orEmpty()
            if (list.isEmpty()) null else ThemeGroup(name, icon, list)
        }

        val summary = customSummary ?: run {
            if (totalOpen == 0) {
                "当前没有未完成的待办事项，所有任务均已清空。"
            } else {
                val parts = ArrayList<String>()
                parts.add("共梳理 $totalOpen 项未完待办，归为 ${groups.size} 个主题分类。")
                if (stale.isNotEmpty()) {
                    parts.add("其中 ${stale.size} 项距今较久（≥${staleThresholdDays}天）或已无需再做，建议一键清理；")
                }
                if (likelyDone.isNotEmpty()) {
                    parts.add("${likelyDone.size} 项属于即时查发小事，疑似已办完，建议一键勾选完成；")
                }
                if (keep.isNotEmpty()) {
                    parts.add("剩余 ${keep.size} 项建议重点保留推进。")
                }
                parts.joinToString("")
            }
        }

        return Report(
            generatedAtMs = nowMs,
            totalOpen = totalOpen,
            staleThresholdDays = staleThresholdDays,
            executiveSummary = summary,
            groups = groups,
            staleItems = stale,
            likelyDoneItems = likelyDone,
            keepItems = keep,
            usedAI = usedAI,
            aiModelLabel = aiModelLabel,
        )
    }
}
