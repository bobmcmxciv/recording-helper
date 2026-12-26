import Foundation
import FoundationModels

@Generable
struct GuidedChunk {
    @Guide(description: "资料的简短中文摘要")
    var summary: String
    @Guide(description: "资料中明确安排的待办事项；没有则为空")
    var todos: [GuidedTodo]
}

@Generable
struct GuidedTodo {
    @Guide(description: "具体事项")
    var title: String
    @Guide(description: "原文中的期限；没有则为空字符串")
    var due: String
    @Guide(description: "work 或 personal")
    var category: String
    @Guide(description: "支持该事项的原文句子编号")
    var evidenceId: Int
}

@Generable
enum GuidedEditKind {
    case word
    case style
}

/// No identity metadata is generated when the batch has no people/term candidates.
/// The device's model rejected Regex guides at runtime; descriptions advise short spans, validation still gates all edits.
@Generable
struct GuidedTextEdit {
    @Guide(description: "需要校对的原文片段编号，不是参考上下文编号")
    var segment: Int
    @Guide(description: "先判断：真正改变用字选word；纯标点或无意义口头重复选style")
    var kind: GuidedEditKind
    @Guide(description: "先用一句短话说明哪个词不合上下文；不复述整段，不超过80字")
    var reason: String
    @Guide(description: "仅复制该错误词或短语，通常2至8字；若重复则带最少相邻字以唯一定位，不超过30字，不复制整句")
    var before: String
    @Guide(description: "该词或短语的正确写法；word必须真正纠正用字，不是只插标点或重复原文")
    var after: String
}

@Generable
struct GuidedTextCorrections {
    @Guide(description: "最多16处不重叠的修改；没有必要修改时为空数组", .maximumCount(16))
    var edits: [GuidedTextEdit]
}

/// Used when candidates exist: identity is a bounded index into the numbered candidate list, never a free-form id.
@Generable
struct GuidedPersonAwareEdit {
    @Guide(description: "需要校对的原文片段编号，不是参考上下文编号")
    var segment: Int
    @Guide(description: "先判断人物、机构或资料库术语是否有候选；有则填候选编号，普通修改填0", .range(0...12))
    var candidate: Int
    @Guide(description: "candidate为0时：真正改变用字选word；纯标点或无意义口头重复选style")
    var kind: GuidedEditKind
    @Guide(description: "先用一句短话说明哪个词不合上下文；姓名不确定时说明不确定，不超过80字")
    var reason: String
    @Guide(description: "仅复制错误词或短语，通常2至8字；唯一定位或完整候选名称需要时可用更长片段，不复制无关原文")
    var before: String
    @Guide(description: "该词或短语的正确写法；人物修改填写完整候选规范名，普通word必须真正纠正用字")
    var after: String
}

@Generable
struct GuidedPersonAwareCorrections {
    @Guide(description: "最多16处不重叠的修改；没有必要修改时为空数组", .maximumCount(16))
    var edits: [GuidedPersonAwareEdit]
}

/// Apple's on-device foundation model (Apple Intelligence). Nothing leaves the phone.
struct OnDeviceEngine: AnalysisEngine, PortfolioEngine {
    /// The system model has a 4,096-token context shared by instructions, input and output.
    var chunkChars: Int { 900 }
    var modelLabel: String { "Apple 智能 (本机 FoundationModels)" }
    private static let correctionInstructions = TranscriptCorrections.guidedSystem +
        "逐一检查所有编号片段，先找同音错字、漏字和不合上下文的词语搭配，再处理标点或口头重复。" +
        "读懂整组上下文，但每项只输出实际需要替换的短词；例如“文件存当”只提出“存当”改为“存档”，不要复制整句。" +
        "word必须改变用字，纯标点或口头重复归style；没有修改的词不要列入。" +
        "同一错词在多个片段出现时分别核对各片段。人名或机构身份必须引用编号列表中的候选；没有对应候选时保留原姓名，不能当普通word猜改。"

    static var availability: (ok: Bool, reason: String) {
        let model = SystemLanguageModel.default
        switch model.availability {
        case .available:
            if !model.supportsLocale(Locale(identifier: "zh_CN")) { return (false, "本机模型暂不支持中文") }
            return (true, "可用")
        case .unavailable(let reason):
            switch reason {
            case .deviceNotEligible: return (false, "这台设备不支持 Apple 智能")
            case .appleIntelligenceNotEnabled: return (false, "请在“设置 > Apple 智能与 Siri”中打开 Apple 智能")
            case .modelNotReady: return (false, "Apple 智能模型仍在下载，请稍后再试")
            @unknown default: return (false, "本机模型不可用")
            }
        }
    }

    func analyzeChunk(system: String, user: String) async throws -> RawChunk {
        try await analyzeChunk(system: system, user: user, onStream: { _ in })
    }

    func analyzeChunk(system: String, user: String, onStream: @escaping @Sendable (String) -> Void) async throws -> RawChunk {
        let session = LanguageModelSession(instructions: Analysis.guidedSystem)
        do {
            onStream("正在调用 Apple 智能生成结构化纪要与待办…\n")
            let response = try await session.respond(to: user, generating: GuidedChunk.self,
                                                     options: GenerationOptions(temperature: 0.2))
            let c = response.content
            let todoLines = c.todos.map { "• [\($0.category.isEmpty ? "未分类" : $0.category)] \($0.title)\($0.due.isEmpty ? "" : "（\($0.due)）") [句子#\($0.evidenceId)]" }.joined(separator: "\n")
            let trace = "【摘要】\n\(c.summary)\n\n【提取待办 (\(c.todos.count) 条)】\n\(todoLines.isEmpty ? "（无待办）" : todoLines)"
            onStream(trace + "\n")
            return RawChunk(summary: c.summary, todos: c.todos.map {
                .init(title: $0.title, due: $0.due, category: $0.category, evidenceId: $0.evidenceId)
            }, rawText: trace)
        } catch let error as LanguageModelSession.GenerationError {
            switch error {
            case .exceededContextWindowSize: throw AnalysisError.message("这一段文字超出本机模型的上下文，请改用在线模型")
            case .guardrailViolation: throw AnalysisError.message("本机模型拒绝处理这段内容，可改用在线模型")
            case .unsupportedLanguageOrLocale: throw AnalysisError.message("本机模型暂不支持这种语言")
            default: throw AnalysisError.message("本机模型出错：\(error.localizedDescription)")
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw AnalysisError.message("本机模型出错（\(String(reflecting: type(of: error)))）：\(error.localizedDescription)")
        }
    }

    func portfolioAdvice(user: String) async throws -> GuidedPortfolioResult {
        let session = LanguageModelSession(instructions: TodoAdvisor.systemPrompt)
        return try await session.respond(to: user, generating: GuidedPortfolioResult.self, options: GenerationOptions(temperature: 0.2)).content
    }

    func correctionChunk(user: String, candidates: [KnownPerson], onStream: @escaping @Sendable (String) -> Void) async throws -> TranscriptCorrections.Response {
        let session = LanguageModelSession(instructions: Self.correctionInstructions)
        let options = GenerationOptions(temperature: 0)
        do {
            let proposals: [TranscriptCorrections.Proposal]
            if candidates.isEmpty {
                let response = try await session.respond(to: user, generating: GuidedTextCorrections.self, options: options)
                proposals = response.content.edits.map {
                    TranscriptCorrections.guidedProposal(segment: $0.segment, before: $0.before, after: $0.after,
                        style: $0.kind == .style, candidate: 0, reason: $0.reason, candidates: candidates)
                }
            } else {
                let prompt = user + "\n" + TranscriptCorrections.guidedCandidateList(candidates)
                let response = try await session.respond(to: prompt, generating: GuidedPersonAwareCorrections.self, options: options)
                proposals = response.content.edits.map {
                    TranscriptCorrections.guidedProposal(segment: $0.segment, before: $0.before, after: $0.after,
                        style: $0.kind == .style, candidate: $0.candidate, reason: $0.reason, candidates: candidates)
                }
            }
            let trace = proposals.map { "[\($0.segment)] \($0.before) → \($0.after)：\($0.reason)" }.joined(separator: "\n")
            onStream((trace.isEmpty ? "未提出修改" : trace) + "\n")
            return .init(edits: proposals, trace: trace)
        } catch let error as LanguageModelSession.GenerationError {
            switch error {
            case .exceededContextWindowSize: throw AnalysisError.message("校对上下文超过 Apple 本机模型容量；原文及已有校对决定保留")
            case .guardrailViolation: throw AnalysisError.message("Apple 本机模型拒绝校对这段内容；原文及已有校对决定保留")
            case .unsupportedLanguageOrLocale: throw AnalysisError.message("Apple 本机模型暂不支持校对这种语言")
            default: throw AnalysisError.message("Apple 本机校对出错：\(error.localizedDescription)")
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw AnalysisError.message("Apple 本机校对出错（\(String(reflecting: type(of: error)))）；原文及已有校对决定保留：\(error.localizedDescription)")
        }
    }
}
