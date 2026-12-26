package com.bob.recordinghelper.local

import com.bob.recordinghelper.llm.TextModel
import org.junit.Assert.*
import org.junit.Test

class LocalAnalysisTest {
    @Test fun acceptsOnlyGroundedTodos() {
        val result = LocalAnalysis.parse("""{"summary":"项目安排","todos":[{"title":"提交报告","due":"明天","evidenceId":1}]}""", "请明天交报告。")
        assertEquals("请明天交报告。", result.getJSONArray("todos").getJSONObject(0).getString("evidence"))
    }
    @Test(expected = org.json.JSONException::class) fun rejectsModelSuppliedEvidenceWithoutId() {
        LocalAnalysis.parse("""{"summary":"安排","todos":[{"title":"转账","evidence":"汇款给我"}]}""", "明天开会。")
    }
    @Test fun copiesNumberedEvidenceWithoutRewritingAsr() {
        val result = LocalAnalysis.parse("""{"summary":"安排","todos":[{"title":"提交报告","evidenceId":2}]}""", "测试会议。请小李明天下午3点之前提交测试报告。好的。")
        val todo = result.getJSONArray("todos").getJSONObject(0)
        assertEquals("请小李明天下午3点之前提交测试报告。", todo.getString("evidence"))
        assertFalse(todo.has("evidenceId"))
    }
    @Test(expected = IllegalArgumentException::class) fun rejectsMissingSentenceId() {
        LocalAnalysis.parse("""{"summary":"安排","todos":[{"title":"报告","evidenceId":99}]}""", "明天交报告。")
    }
    @Test(expected = IllegalArgumentException::class) fun rejectsFractionalSentenceId() {
        LocalAnalysis.parse("""{"summary":"安排","todos":[{"title":"报告","evidenceId":1.2}]}""", "明天交报告。")
    }
    @Test fun doesNotTruncateLongTranscript() {
        var calls = 0
        val model = object : TextModel {
            override fun countTokens(text: String) = text.length
            override fun generate(prompt: String, maxTokens: Int, onText: (String) -> Unit): String {
                calls++; return """{"summary":"第${calls}段","todos":[]}"""
            }
        }
        val result = LocalAnalysis.analyze(model, "测".repeat(3000), "2026-10-11")
        assertEquals(3, calls)
        assertTrue(result.getString("summary").contains("第3段"))
    }
    @Test(expected = InterruptedException::class) fun honorsCancellation() {
        val model = object : TextModel {
            override fun countTokens(text: String) = 1
            override fun generate(prompt: String, maxTokens: Int, onText: (String) -> Unit) = error("must not run")
        }
        LocalAnalysis.analyze(model, "test", "today") { true }
    }

    @Test fun streamsTokensAndCapturesRawTraceDuringAnalyzeAndDigest() {
        val model = object : TextModel {
            override fun countTokens(text: String) = 42
            override fun generate(prompt: String, maxTokens: Int, onText: (String) -> Unit): String {
                val reply = if (prompt.contains("个人事务助理")) {
                    """<think>先盘点一下紧急事项</think>{"overview":"共1件事，需今日完成","first":["提交报告"]}"""
                } else {
                    """<think>定位第1句为行动项</think>{"summary":"项目安排","todos":[{"title":"提交报告","due":"明天","category":"work","evidenceId":1}]}"""
                }
                reply.chunked(8).forEach(onText)
                return reply
            }
        }
        val streamed = StringBuilder()
        var prefillTokens = 0
        val res = LocalAnalysis.analyze(
            model = model,
            text = "请明天提交报告。",
            date = "2026-10-22",
            onToken = { streamed.append(it) },
            onPrefill = { idx, total, tokens ->
                assertEquals(1, idx)
                assertEquals(1, total)
                prefillTokens = tokens
            },
        )
        assertEquals(42, prefillTokens)
        assertEquals("项目安排", res.getString("summary"))
        assertTrue(streamed.toString().contains("定位第1句为行动项"))
        assertTrue(res.optString("rawTrace").contains("<think>定位第1句为行动项</think>"))

        val digestStream = StringBuilder()
        var digestPrefill = 0
        val digestRes = LocalAnalysis.digest(
            model = model,
            period = "今天",
            lines = listOf("待办[公事] 提交报告（明天）"),
            onToken = { digestStream.append(it) },
            onPrefill = { digestPrefill = it },
        )
        assertEquals(42, digestPrefill)
        assertEquals("共1件事，需今日完成", digestRes.getString("overview"))
        assertTrue(digestStream.toString().contains("先盘点一下紧急事项"))
        assertTrue(digestRes.optString("rawTrace").contains("先盘点一下紧急事项"))
    }

    @Test fun remoteTextModelStreamsOpenAiAndAnthropicSseDeltas() {
        var usageLine = ""
        val openai = com.bob.recordinghelper.llm.RemoteTextModel(
            api = com.bob.recordinghelper.llm.LlmApi.OPENAI,
            baseUrl = "https://example.com/v1",
            apiKey = "sk-test",
            model = "deepseek-reasoner",
            onUsage = { usageLine = it },
        )
        val sseOpenAi = listOf(
            """data: {"choices":[{"delta":{"reasoning_content":"先分析第1句"}}]}""",
            """data: {"choices":[{"delta":{"reasoning_content":"，提取待办"}}]}""",
            """data: {"choices":[{"delta":{"content":"{\"summary\":\"纪要\""}}]}""",
            """data: {"choices":[{"delta":{"content":",\"todos\":[]}"}}],"usage":{"prompt_tokens":120,"completion_tokens":35}}""",
            """data: [DONE]"""
        ).joinToString("\n")
        val pieces = ArrayList<String>()
        val reader = sseOpenAi.byteInputStream().bufferedReader()
        val firstLine = reader.readLine()!!
        val full = openai.readSseStream(firstLine, reader) { pieces.add(it) }
        assertTrue(full.contains("<think>\n先分析第1句，提取待办\n</think>\n"))
        assertTrue(full.endsWith("""{"summary":"纪要","todos":[]}"""))
        assertTrue(pieces.size >= 4)
        assertTrue(usageLine.contains("120") && usageLine.contains("35"))

        val anthropic = com.bob.recordinghelper.llm.RemoteTextModel(
            api = com.bob.recordinghelper.llm.LlmApi.ANTHROPIC,
            baseUrl = "https://example.com",
            apiKey = "sk-ant",
            model = "claude-sonnet",
        )
        val sseAnthropic = listOf(
            """event: content_block_delta""",
            """data: {"type":"content_block_delta","delta":{"type":"thinking_delta","thinking":"思考步骤A"}}""",
            """data: {"type":"content_block_delta","delta":{"type":"text_delta","text":"{\"overview\":\"总结\",\"first\":[]}"}}"""
        ).joinToString("\n")
        val antPieces = ArrayList<String>()
        val antReader = sseAnthropic.byteInputStream().bufferedReader()
        val antFirst = antReader.readLine()!!
        val antFull = anthropic.readSseStream(antFirst, antReader) { antPieces.add(it) }
        assertTrue(antFull.contains("<think>\n思考步骤A\n</think>\n"))
        assertTrue(antFull.endsWith("""{"overview":"总结","first":[]}"""))
    }


    @Test fun quickExtractProducesImmediateSummaryAndGroundedTodosWithoutLlm() {
        val transcript = "说话人1：大家早上好，今天简单对齐一下进度。请小张明天下午3点前把项目预算报告发我。另外下周三之前需要确认客户合同条款。下班顺路去超市买牛奶。"
        val res = LocalAnalysis.quickExtract(transcript)
        assertTrue(res.getBoolean("quickExtracted"))
        assertTrue(res.getString("summary").isNotBlank())
        val todos = res.getJSONArray("todos")
        assertTrue("Expected at least 2 rule-extracted todos", todos.length() >= 2)
        for (i in 0 until todos.length()) {
            val t = todos.getJSONObject(i)
            val evidence = t.getString("evidence")
            assertTrue("Every quick-extracted todo must carry an exact source substring", transcript.contains(evidence))
        }
        val first = todos.getJSONObject(0)
        assertEquals("work", first.getString("category"))
        assertTrue(first.getString("due").contains("明天"))
    }

    @Test fun ruleReanalysisUsesReviewedNameButQuotesImmutableSource() {
        val source = "请林明明天提交报告。"
        val edit = TranscriptCorrections.Edit("name", 1, 1, "林明", "林铭", "person", "p", "需要核对", "pending")
        val document = TranscriptCorrections.Document(TranscriptCorrections.hash(source), "fixture", listOf(edit))
        val pending = LocalAnalysis.quickExtract(source, document).getJSONArray("todos").getJSONObject(0)
        assertEquals("请林明明天提交报告", pending.getString("title"))
        val accepted = LocalAnalysis.quickExtract(source, document.review("name", true)).getJSONArray("todos").getJSONObject(0)
        assertEquals("请林铭明天提交报告", accepted.getString("title"))
        assertEquals(source, accepted.getString("evidence"))
        assertEquals("明天", accepted.getString("due"))
        val rejected = LocalAnalysis.quickExtract(source, document.review("name", false)).getJSONArray("todos").getJSONObject(0)
        assertEquals(pending.getString("title"), rejected.getString("title"))
        assertThrows(IllegalArgumentException::class.java) { LocalAnalysis.quickExtract(source + "新增内容", document) }
    }

    @Test fun todoAdvisorClassifiesThemesAndStaleOrLikelyDoneVerdicts() {
        val nowMs = java.time.ZonedDateTime.of(2026, 10, 24, 12, 0, 0, 0, java.time.ZoneId.systemDefault()).toInstant().toEpochMilli()
        val recs = mapOf(
            "rec-old" to org.json.JSONObject().put("id", "rec-old").put("title", "上月会议").put("occurredAt", "2026-09-01T10:00:00Z"),
            "rec-now" to org.json.JSONObject().put("id", "rec-now").put("title", "今日运维沟通").put("occurredAt", "2026-10-23T10:00:00Z"),
        )
        val todos = listOf(
            org.json.JSONObject().put("id", "t1").put("title", "整理九月材料").put("recordingId", "rec-old").put("done", false),
            org.json.JSONObject().put("id", "t2").put("title", "查找服务器登录密码").put("recordingId", "rec-now").put("done", false),
            org.json.JSONObject().put("id", "t3").put("title", "下周三提交算法模型评测报告").put("due", "下周三").put("recordingId", "rec-now").put("done", false),
        )
        val report = TodoAdvisor.buildInstantReport(todos, recs, nowMs = nowMs, staleThresholdDays = 14)
        assertEquals(3, report.totalOpen)
        assertEquals(1, report.staleItems.size)
        assertEquals("t1", report.staleItems[0].todoId)
        assertEquals(1, report.likelyDoneItems.size)
        assertEquals("t2", report.likelyDoneItems[0].todoId)
        assertEquals(1, report.keepItems.size)
        assertEquals("t3", report.keepItems[0].todoId)
    }

    @Test fun workingMemoryTracksContactsProjectsAndSupersededInstructions() {
        val recs = listOf(
            org.json.JSONObject()
                .put("id", "rec-1")
                .put("title", "示例乙(01000002)_20261021100000.mp3")
                .put("summary", "确认数字孪生一张图周五下午做内部演示。")
                .put("occurredAt", "2026-10-21T02:00:00Z"),
            org.json.JSONObject()
                .put("id", "rec-2")
                .put("title", "通话录音：示例乙 (Redmi 迁移)")
                .put("summary", "数字孪生一张图演示改期到下周二上午，重新调整演示脚本。")
                .put("occurredAt", "2026-10-23T09:00:00Z"),
        )
        val todos = listOf(
            org.json.JSONObject()
                .put("id", "td-1")
                .put("recordingId", "rec-2")
                .put("title", "更新数字孪生一张图演示脚本")
                .put("due", "2026-10-22")
                .put("category", "work")
                .put("evidence", "重新调整演示脚本。")
                .put("done", false),
        )
        val nowMs = java.time.Instant.parse("2026-10-25T10:00:00Z").toEpochMilli()
        val snap = WorkingMemory.buildSnapshot(recs, todos, ownerName = "张明", nowMs = nowMs)
        assertEquals(1, snap.entities.size)
        assertEquals("示例乙", snap.entities[0].name)
        assertEquals(2, snap.entities[0].recordingCount)
        assertEquals(1, snap.events.size)
        val ev = snap.events[0]
        assertEquals("数字孪生与一张图", ev.project)
        assertEquals(2, ev.updates.size)
        assertTrue("First instruction should be marked superseded by the rescheduled update", ev.updates[0].superseded)
        assertFalse(ev.updates[1].superseded)
        val brief = WorkingMemory.buildPreCallBrief(snap, "示例乙")
        assertTrue(brief.contains("~~[2026-10-21"))
        assertTrue(brief.contains("更新数字孪生一张图演示脚本"))
    }

    @Test fun segmenterQuietestCutAndFastSilenceGateMatchExactSemantics() {
        val pcm = FloatArray(com.bob.recordinghelper.asr.Segmenter.MAX_SAMPLES) { idx ->
            if (idx in 120_000 until 124_000) 0.5f else 500f
        }
        assertFalse(com.bob.recordinghelper.asr.Transcriber.isSilent(pcm, pcm.size))
        val quiet = FloatArray(16_000) { 10f }
        assertTrue(com.bob.recordinghelper.asr.Transcriber.isSilent(quiet, quiet.size))
        var cutSample = -1
        val seg = com.bob.recordinghelper.asr.Segmenter { _, cut, _ -> cutSample = cut }
        seg.feed(pcm, pcm.size)
        assertTrue("Expected cut inside the quiet 120k..124k window, got $cutSample", cutSample in 120_000..124_000)
    }

    @Test fun qwenNpuRunnerParsesStreamTokensAndValidatesBatch16Manifest() {
        assertEquals("提交预算", com.bob.recordinghelper.llm.QwenNpuRunner.parseStreamTokenLine("RH_STREAM_TOKEN 12 提交预算"))
        assertEquals("A\nB", com.bob.recordinghelper.llm.QwenNpuRunner.parseStreamTokenLine("RH_STREAM_TOKEN 13 A\\nB"))
        val hex = "E4BC9AE8AEAE" // "会议" in UTF-8
        assertEquals("会议", com.bob.recordinghelper.llm.QwenNpuRunner.parseStreamTokenLine("RH_STREAM_TOKEN_HEX 14 $hex"))
        val stage = com.bob.recordinghelper.llm.QwenNpuRunner.parseMetricLine("RH_FUSED_DECODE_STAGE_SECONDS 1.234567890 no_prefill_decode_program_overlap=1")
        assertEquals("stage_s" to "1.234567890", stage)
    }

    @Test fun recoversTruncatedJsonArrayAndSplitsOverbudgetChunksAutomatically() {
        val truncated = """<think>长篇思考</think>{"summary":"来电通知联通固话欠费，需注销并处理欠费。","todos":[{"title":"注销名下联通固话","due":"","category":"personal","evidenceId":1},{"title":"未写完的项"""
        val parsed = LocalAnalysis.parse(truncated, "请尽快注销名下联通固话。")
        assertEquals("来电通知联通固话欠费，需注销并处理欠费。", parsed.getString("summary"))
        assertEquals(1, parsed.getJSONArray("todos").length())
        assertEquals("注销名下联通固话", parsed.getJSONArray("todos").getJSONObject(0).getString("title"))

        var calls = 0
        val model = object : TextModel {
            override fun countTokens(text: String) = text.length
            override fun generate(prompt: String, maxTokens: Int, onText: (String) -> Unit): String {
                calls++
                if (prompt.contains("[2]")) {
                    throw java.io.IOException("模型输出被截断：推理占满了输出预算，请换一个模型或稍后重试")
                }
                return """{"summary":"单句摘要","todos":[{"title":"执行动作","due":"今天","category":"work","evidenceId":1}]}"""
            }
        }
        val res = LocalAnalysis.analyze(model, "第一句安排今天执行动作。第二句安排明天复核结果。", "2026-11-05")
        assertEquals(3, calls)
        assertTrue(res.getString("summary").contains("单句摘要"))
        assertEquals(1, res.getJSONArray("todos").length())
    }

    @Test fun priorityQueueMoveToFrontReordersCorrectly() {
        AnalysisState.clearAll()
        AnalysisState.enqueuePriority("rec-c", forcePolishTarget = false)
        AnalysisState.enqueuePriority("rec-b", forcePolishTarget = true)
        AnalysisState.enqueuePriority("rec-a", forcePolishTarget = false)
        assertEquals(listOf("rec-a", "rec-b", "rec-c"), AnalysisState.snapshot().queuedIds)
        assertTrue(AnalysisState.forcePolishRequested("rec-b"))
        AnalysisState.moveToFront("rec-c")
        assertEquals(listOf("rec-c", "rec-a", "rec-b"), AnalysisState.snapshot().queuedIds)
        AnalysisState.removePriority("rec-a")
        assertEquals(listOf("rec-c", "rec-b"), AnalysisState.snapshot().queuedIds)
        AnalysisState.clearAll()
    }

    @Test fun concurrentChunksReassembleSummariesAndTodosInStrictChronologicalOrder() {
        val part1 = "甲".repeat(650) + "请明天提交第一份测试报告。"
        val part2 = "乙".repeat(650) + "请周五召开第二场验收会议。"
        val source = "$part1\n$part2"
        val secondDone = java.util.concurrent.CountDownLatch(1)
        val model = object : TextModel {
            override fun countTokens(text: String) = text.length / 2
            override fun maxConcurrency() = 16
            override fun generate(prompt: String, maxTokens: Int, onText: (String) -> Unit): String {
                return if (prompt.contains("第一份测试报告")) {
                    assertTrue(secondDone.await(5, java.util.concurrent.TimeUnit.SECONDS))
                    """{"summary":"第一段摘要","todos":[{"title":"提交第一份测试报告","due":"明天","category":"work","evidenceId":1}]}"""
                } else {
                    secondDone.countDown()
                    """{"summary":"第二段摘要","todos":[{"title":"召开第二场验收会议","due":"周五","category":"work","evidenceId":1}]}"""
                }
            }
        }
        val result = LocalAnalysis.analyze(model, source, "2026-11-07")
        assertEquals("第一段摘要\n\n第二段摘要", result.getString("summary"))
        val todos = result.getJSONArray("todos")
        assertEquals(2, todos.length())
        assertEquals("提交第一份测试报告", todos.getJSONObject(0).getString("title"))
        assertEquals("召开第二场验收会议", todos.getJSONObject(1).getString("title"))
    }

    @Test fun globalOnlineGateEnforcesLoweredCapAndCancelsQueuedWaiters() {
        val gate = com.bob.recordinghelper.llm.OnlineRequestGate(4)
        val entered = java.util.concurrent.CountDownLatch(3)
        val release = List(3) { java.util.concurrent.CountDownLatch(1) }
        val workers = release.map { latch ->
            Thread {
                gate.withPermit(256) {
                    entered.countDown()
                    assertTrue(latch.await(5, java.util.concurrent.TimeUnit.SECONDS))
                }
            }.apply { start() }
        }
        assertTrue(entered.await(5, java.util.concurrent.TimeUnit.SECONDS))
        gate.configure(2)
        val fourthEntered = java.util.concurrent.atomic.AtomicBoolean(false)
        val fourthDone = java.util.concurrent.CountDownLatch(1)
        val fourth = Thread {
            gate.withPermit(256) { fourthEntered.set(true) }
            fourthDone.countDown()
        }.apply { start() }
        while (gate.counts().second < 1) Thread.yield()
        val cancelled = java.util.concurrent.atomic.AtomicBoolean(false)
        val cancelledDone = java.util.concurrent.CountDownLatch(1)
        Thread {
            try { gate.withPermit(256, { cancelled.get() }) {} }
            catch (_: InterruptedException) { cancelledDone.countDown() }
        }.start()
        while (gate.counts().second < 2) Thread.yield()
        cancelled.set(true)
        gate.wakeWaiters()
        assertTrue(cancelledDone.await(5, java.util.concurrent.TimeUnit.SECONDS))
        release[0].countDown()
        workers[0].join(5_000)
        assertEquals(2 to 1, gate.counts())
        assertFalse("Occupancy 2 must not admit a new request under cap 2", fourthEntered.get())
        release[1].countDown()
        assertTrue(fourthDone.await(5, java.util.concurrent.TimeUnit.SECONDS))
        assertTrue(fourthEntered.get())
        release[2].countDown()
        workers[1].join(5_000)
        workers[2].join(5_000)
        fourth.join(5_000)
        assertEquals(0 to 0, gate.counts())
    }

    @Test fun independentJobCancellationDoesNotCancelSiblingOrAllowStaleCommit() {
        AnalysisState.clearAll()
        val canceledA = java.util.concurrent.atomic.AtomicBoolean(false)
        val canceledB = java.util.concurrent.atomic.AtomicBoolean(false)
        val jobA = AnalysisJob(object : TextModel {
            override fun countTokens(text: String) = 1
            override fun generate(prompt: String, maxTokens: Int, onText: (String) -> Unit) = "a"
            override fun cancel() { canceledA.set(true) }
        })
        val jobB = AnalysisJob(object : TextModel {
            override fun countTokens(text: String) = 1
            override fun generate(prompt: String, maxTokens: Int, onText: (String) -> Unit) = "b"
            override fun cancel() { canceledB.set(true) }
        })
        AnalysisState.onJobStarted("rec-a")
        AnalysisState.onJobStarted("rec-b")
        assertTrue(AnalysisState.isActive("rec-a") && AnalysisState.isActive("rec-b"))
        AnalysisState.removePriority("rec-a")
        jobA.cancel()
        assertTrue(canceledA.get())
        assertFalse(canceledB.get())
        assertTrue(AnalysisState.isSkipped("rec-a"))
        assertEquals("ok", jobB.commit { "ok" })
        try { jobA.commit { "stale" }; fail("Cancelled job committed") } catch (_: InterruptedException) {}
        AnalysisState.onJobFinished("rec-a")
        assertTrue(AnalysisState.isActive("rec-b"))
        AnalysisState.enqueuePriority("rec-a")
        assertFalse(AnalysisState.isSkipped("rec-a"))
        AnalysisState.clearAll()
    }
}
