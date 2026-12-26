#include "LocalLLMBridge.h"
#include "llama.h"
#include <atomic>
#include <algorithm>
#include <chrono>
#include <cmath>
#include <cstdio>
#include <cstring>
#include <mutex>
#include <string>
#include <thread>
#include <vector>
#include <exception>

static const char *kJsonGrammar = R"(root ::= object
object ::= "{" ws (string ws ":" ws value ("," ws string ws ":" ws value)*)? "}" ws
array ::= "[" ws (value ("," ws value)*)? "]" ws
value ::= object | array | string ws | number ws | "true" ws | "false" ws | "null" ws
string ::= "\"" ([^"\\\x00-\x1F] | "\\" (["\\/bfnrt] | "u" [0-9a-fA-F] [0-9a-fA-F] [0-9a-fA-F] [0-9a-fA-F]))* "\""
number ::= "-"? ("0" | [1-9] [0-9]*) ("." [0-9]+)? ([eE] [+-]? [0-9]+)?
ws ::= [ \t\n\r]*
)";

static const char *kSpeculativeSchemaSeed =
    "{\"summary\":\"\",\"todos\":[{\"title\":\"\",\"due\":\"\",\"category\":\"work\",\"evidenceId\":1},{\"title\":\"\",\"due\":\"\",\"category\":\"personal\",\"evidenceId\":2},{\"title\":\"\",\"due\":\"\",\"category\":\"work\",\"evidenceId\":3}]}\n"
    "{\"edits\":[{\"segment\":1,\"before\":\"\",\"after\":\"\",\"kind\":\"word\",\"personId\":\"\",\"reason\":\"\"},{\"segment\":2,\"before\":\"\",\"after\":\"\",\"kind\":\"style\",\"personId\":\"\",\"reason\":\"\"}]}";

struct rh_llm {
    std::atomic<bool> cancelled{false};
    llama_model *model = nullptr;
    llama_context *context = nullptr;
    llama_batch_ext *batch = nullptr;
    llama_sampler *base_grammar = nullptr;
    std::vector<llama_token> schema_tokens;
    std::string error;
    std::string stats;
    std::string path;
    ~rh_llm() {
        if (base_grammar) llama_sampler_free(base_grammar);
        if (batch) llama_batch_ext_free(batch);
        if (context) llama_free(context);
        if (model) llama_model_free(model);
    }
};

extern "C" rh_llm *rh_llm_create(void) { return new (std::nothrow) rh_llm; }
extern "C" void rh_llm_cancel(rh_llm *h) { if (h) h->cancelled.store(true, std::memory_order_relaxed); }
extern "C" void rh_llm_destroy(rh_llm *h) { delete h; }
extern "C" const char *rh_llm_error(const rh_llm *h) { return h ? h->error.c_str() : "无法分配模型会话"; }
extern "C" const char *rh_llm_stats(const rh_llm *h) { return h ? h->stats.c_str() : ""; }

static int fail(rh_llm *h, const char *error) { h->error = error; return 2; }
static bool stopped(void *data) { return static_cast<rh_llm *>(data)->cancelled.load(std::memory_order_relaxed); }

static int load(rh_llm *h, const char *path) {
    if (!h || !path) return 2;
    if (stopped(h)) return 1;
    h->error.clear();
    if (!h->model) {
        static std::once_flag initialized;
        std::call_once(initialized, [] { llama_backend_init(); });
        auto mp = llama_model_default_params();
        mp.n_gpu_layers = 999;
        mp.use_extra_bufts = false;
        h->model = llama_model_load_from_file(path, mp);
        if (!h->model) return fail(h, "GGUF 模型加载失败，未改用其他模型或在线服务");
        if (stopped(h)) return 1;
        h->path = path;
        char architecture[128] = {};
        llama_model_meta_val_str(h->model, "general.architecture", architecture, sizeof(architecture));
        if (std::strncmp(architecture, "qwen", 4) != 0) return fail(h, "此运行时仅支持 Qwen ChatML 模型");
        auto cp = llama_context_default_params();
        cp.n_ctx = 4096;
        cp.n_batch = 512;
        cp.n_ubatch = 512;
        cp.n_rs_seq = 8; // 8-slot recurrent state ring-buffer for zero-copy speculative decoding rollback
        cp.n_threads = 4; // Efficiency-core decode keeps sustained power low; actual wattage is not measured.
        cp.n_threads_batch = 6;
        cp.flash_attn_type = LLAMA_FLASH_ATTN_TYPE_ENABLED;
        cp.type_k = GGML_TYPE_Q8_0;
        cp.type_v = GGML_TYPE_Q8_0;
        cp.offload_kqv = true;
        cp.op_offload = true;
        cp.no_perf = false;
        cp.abort_callback = stopped;
        cp.abort_callback_data = h;
        h->context = llama_init_from_model(h->model, cp);
        if (!h->context) {
            cp.type_k = GGML_TYPE_F16;
            cp.type_v = GGML_TYPE_F16;
            h->context = llama_init_from_model(h->model, cp);
        }
        if (!h->context) return fail(h, "无法创建离线模型上下文，可能内存不足");
        h->batch = llama_batch_ext_init(h->context);
        const llama_vocab *vocab = llama_model_get_vocab(h->model);
        if (vocab) {
            h->base_grammar = llama_sampler_init_grammar(vocab, kJsonGrammar, "root");
            const int32_t seed_len = static_cast<int32_t>(std::strlen(kSpeculativeSchemaSeed));
            const int n_seed = -llama_tokenize(vocab, kSpeculativeSchemaSeed, seed_len, nullptr, 0, false, false);
            if (n_seed > 0) {
                h->schema_tokens.resize(n_seed);
                llama_tokenize(vocab, kSpeculativeSchemaSeed, seed_len, h->schema_tokens.data(), n_seed, false, false);
            }
        }
    }
    if (h->path != path || !h->context || !h->batch) return fail(h, "模型会话不可用，请重新发起整理");
    if (stopped(h)) return 1;
    return 0;
}

extern "C" int32_t rh_llm_validate(rh_llm *h, const char *path) {
    try {
        if (!h || !path) return 2;
        if (stopped(h)) return 1;
        static std::once_flag initialized;
        std::call_once(initialized, [] { llama_backend_init(); });
        auto mp = llama_model_default_params();
        mp.vocab_only = true;
        mp.n_gpu_layers = 0;
        llama_model *m = llama_model_load_from_file(path, mp);
        if (!m) return fail(h, "GGUF 模型加载失败，未改用其他模型或在线服务");
        char architecture[128] = {};
        llama_model_meta_val_str(m, "general.architecture", architecture, sizeof(architecture));
        const llama_vocab *vocab = llama_model_get_vocab(m);
        bool valid = std::strncmp(architecture, "qwen", 4) == 0 && vocab != nullptr;
        llama_model_free(m);
        if (!valid) return fail(h, "此运行时仅支持 Qwen ChatML 模型");
        return stopped(h) ? 1 : 0;
    } catch (const std::exception &) {
        return h ? fail(h, "模型不兼容或资源不足，原模型未更换") : 2;
    }
}

static llama_token sample_next_token_at(llama_context *ctx, int32_t batch_idx, const llama_vocab *vocab, llama_sampler *grammar) {
    const int32_t n_vocab = llama_vocab_n_tokens(vocab);
    const float *logits = llama_get_logits_ith(ctx, batch_idx);
    if (!logits || n_vocab <= 0) return LLAMA_TOKEN_NULL;

    int32_t best_id = 0;
    float best_logit = logits[0];
    for (int32_t i = 1; i < n_vocab; ++i) {
        const float v = logits[i];
        if (v > best_logit) {
            best_logit = v;
            best_id = i;
        }
    }

    if (!grammar) {
        return best_id;
    }

    llama_token_data single = { best_id, best_logit, 0.0f };
    llama_token_data_array single_arr = { &single, 1, 0, true };
    llama_sampler_apply(grammar, &single_arr);
    if (single.logit != -INFINITY) {
        llama_sampler_accept(grammar, best_id);
        return best_id;
    }

    constexpr int TOP_K = 64;
    llama_token_data top_k[TOP_K];
    int count_k = 0;
    float min_top_logit = -INFINITY;
    int min_top_idx = 0;
    for (int32_t i = 0; i < n_vocab; ++i) {
        if (i == best_id) continue;
        const float v = logits[i];
        if (count_k < TOP_K) {
            top_k[count_k] = { i, v, 0.0f };
            if (count_k == 0 || v < min_top_logit) {
                min_top_logit = v;
                min_top_idx = count_k;
            }
            ++count_k;
        } else if (v > min_top_logit) {
            top_k[min_top_idx] = { i, v, 0.0f };
            min_top_logit = top_k[0].logit;
            min_top_idx = 0;
            for (int j = 1; j < TOP_K; ++j) {
                if (top_k[j].logit < min_top_logit) {
                    min_top_logit = top_k[j].logit;
                    min_top_idx = j;
                }
            }
        }
    }
    std::sort(top_k, top_k + count_k, [](const llama_token_data &a, const llama_token_data &b) {
        return a.logit > b.logit;
    });
    llama_token_data_array top_arr = { top_k, static_cast<size_t>(count_k), 0, true };
    llama_sampler_apply(grammar, &top_arr);
    for (int j = 0; j < count_k; ++j) {
        if (top_k[j].logit != -INFINITY) {
            llama_sampler_accept(grammar, top_k[j].id);
            return top_k[j].id;
        }
    }

    std::vector<llama_token_data> full(n_vocab);
    for (int32_t i = 0; i < n_vocab; ++i) {
        full[i] = { i, logits[i], 0.0f };
    }
    llama_token_data_array full_arr = { full.data(), full.size(), 0, false };
    llama_sampler_apply(grammar, &full_arr);
    int32_t fallback_id = 0;
    float fallback_logit = -INFINITY;
    for (int32_t i = 0; i < n_vocab; ++i) {
        if (full[i].logit > fallback_logit) {
            fallback_logit = full[i].logit;
            fallback_id = full[i].id;
        }
    }
    llama_sampler_accept(grammar, fallback_id);
    return fallback_id;
}

static void draft_speculative_tokens(
    const std::vector<llama_token> &corpus,
    const llama_vocab *vocab,
    llama_sampler *grammar,
    int max_draft,
    std::vector<llama_token> &out_draft
) {
    out_draft.clear();
    if (max_draft <= 0 || corpus.size() < 4) return;
    const size_t n = corpus.size();
    const llama_token t0 = corpus[n - 1];
    const llama_token t1 = corpus[n - 2];
    const llama_token t2 = corpus[n - 3];

    int match_end = -1;
    for (int i = static_cast<int>(n) - 2; i >= 2; --i) {
        if (corpus[i] == t0 && corpus[i - 1] == t1 && corpus[i - 2] == t2) {
            match_end = i;
            break;
        }
    }
    if (match_end < 0) {
        for (int i = static_cast<int>(n) - 2; i >= 1; --i) {
            if (corpus[i] == t0 && corpus[i - 1] == t1) {
                match_end = i;
                break;
            }
        }
    }
    if (match_end < 0 || match_end + 1 >= static_cast<int>(n) - 1) return;

    llama_sampler *tmp_g = grammar ? llama_sampler_clone(grammar) : nullptr;
    for (int j = 0; j < max_draft && (match_end + 1 + j) < static_cast<int>(n) - 1; ++j) {
        const llama_token cand = corpus[match_end + 1 + j];
        if (llama_vocab_is_eog(vocab, cand)) break;
        if (tmp_g) {
            llama_token_data td = { cand, 1.0f, 0.0f };
            llama_token_data_array ta = { &td, 1, 0, true };
            llama_sampler_apply(tmp_g, &ta);
            if (td.logit == -INFINITY) break;
            llama_sampler_accept(tmp_g, cand);
        }
        out_draft.push_back(cand);
    }
    if (tmp_g) llama_sampler_free(tmp_g);
}

static bool emit_token_piece(const llama_vocab *vocab, llama_token token, std::vector<char> &piece, rh_llm_sink sink, void *user) {
    int bytes = llama_token_to_piece(vocab, token, piece.data(), static_cast<int32_t>(piece.size()), 0, false);
    if (bytes < 0) {
        piece.resize(-bytes);
        bytes = llama_token_to_piece(vocab, token, piece.data(), static_cast<int32_t>(piece.size()), 0, false);
    }
    if (bytes < 0) return false;
    if (bytes > 0 && sink) sink(piece.data(), bytes, user);
    return true;
}

static int generate(rh_llm *h, const char *path, const char *prompt, int32_t length,
                    int32_t max_tokens, bool json, rh_llm_sink sink, void *user) {
    if (!h || !path || !prompt || length <= 0 || length > 65536 || max_tokens < 1 || max_tokens > 2048) return 2;
    const int ready = load(h, path);
    if (ready != 0) return ready;
    const llama_vocab *vocab = llama_model_get_vocab(h->model);
    int count = -llama_tokenize(vocab, prompt, length, nullptr, 0, true, true);
    if (count <= 0 || count >= 4096 - 64) return fail(h, "输入超出离线模型上下文，未截断原文");
    int32_t effective_max = std::min<int32_t>(max_tokens, 4096 - count - 16);
    std::vector<llama_token> tokens(count);
    if (llama_tokenize(vocab, prompt, length, tokens.data(), count, true, true) != count) return fail(h, "模型分词失败");
    llama_memory_clear(llama_get_memory(h->context), true);
    llama_perf_context_reset(h->context);
    const auto t_prefill_start = std::chrono::steady_clock::now();
    for (int offset = 0; offset < count; offset += 512) {
        if (stopped(h)) return 1;
        const int n = std::min(512, count - offset);
        llama_batch_ext_clear(h->batch);
        for (int i = 0; i < n; ++i) {
            const auto index = llama_batch_ext_add_token(h->batch, 0, tokens[offset + i]);
            const llama_pos pos = offset + i;
            if (index < 0 || !llama_batch_ext_set_pos(h->batch, index, &pos)) return fail(h, "模型输入批次无效");
        }
        llama_batch_ext_set_output_logits(h->batch, n - 1, true);
        if (llama_process(h->context, LLAMA_PROCESS_TYPE_DECODE, h->batch) != 0) return stopped(h) ? 1 : fail(h, "离线模型预填充失败");
    }
    llama_sampler *grammar = nullptr;
    if (json) {
        grammar = h->base_grammar ? llama_sampler_clone(h->base_grammar) : llama_sampler_init_grammar(vocab, kJsonGrammar, "root");
        if (!grammar) return fail(h, "结构化输出约束初始化失败");
    }
    struct GrammarOwner { llama_sampler *p; ~GrammarOwner() { if (p) llama_sampler_free(p); } } owner{grammar};

    std::vector<llama_token> corpus;
    corpus.reserve(h->schema_tokens.size() + tokens.size() + effective_max);
    corpus.insert(corpus.end(), h->schema_tokens.begin(), h->schema_tokens.end());
    corpus.insert(corpus.end(), tokens.begin(), tokens.end());

    std::vector<char> piece(256);
    std::vector<llama_token> draft;
    draft.reserve(4);

    int n_generated = 0;
    int n_forward_steps = 0;
    int n_spec_accepted = 0;
    int n_spec_drafted = 0;
    llama_pos cur_pos = count;

    llama_token cur_token = sample_next_token_at(h->context, -1, vocab, grammar);
    const double t_prefill_ms = std::chrono::duration<double, std::milli>(std::chrono::steady_clock::now() - t_prefill_start).count();
    const auto t_decode_start = std::chrono::steady_clock::now();
    if (cur_token == LLAMA_TOKEN_NULL) return fail(h, "离线模型采样失败");

    while (n_generated < effective_max) {
        if (stopped(h)) return 1;
        if (llama_vocab_is_eog(vocab, cur_token)) {
            const double t_decode_ms = std::chrono::duration<double, std::milli>(std::chrono::steady_clock::now() - t_decode_start).count();
            const double prefill_tps = t_prefill_ms > 0.0 ? (count * 1000.0 / t_prefill_ms) : 0.0;
            const double decode_tps  = t_decode_ms > 0.0 ? (n_generated * 1000.0 / t_decode_ms) : 0.0;
            char buf[320];
            std::snprintf(buf, sizeof(buf),
                "A19 Pro Metal GPU/投机解码 · 预填充 %.1f tok/s (%d tok / %.0f ms) · 解码 %.1f tok/s (%d tok / %d 步 / %.0f ms, 投机命中 %d/%d)",
                prefill_tps, count, t_prefill_ms,
                decode_tps, n_generated, n_forward_steps, t_decode_ms,
                n_spec_accepted, n_spec_drafted);
            h->stats = buf;
            return 0;
        }
        if (!emit_token_piece(vocab, cur_token, piece, sink, user)) return fail(h, "模型字符解码失败");
        corpus.push_back(cur_token);
        ++n_generated;
        if (n_generated >= effective_max) break;

        const int max_draft = std::min(3, effective_max - n_generated - 1);
        draft_speculative_tokens(corpus, vocab, grammar, max_draft, draft);
        const int k = static_cast<int>(draft.size());
        n_spec_drafted += k;

        llama_batch_ext_clear(h->batch);
        {
            const auto idx0 = llama_batch_ext_add_token(h->batch, 0, cur_token);
            const llama_pos p0 = cur_pos;
            if (idx0 < 0 || !llama_batch_ext_set_pos(h->batch, idx0, &p0)) return fail(h, "模型输出位置无效");
            llama_batch_ext_set_output_logits(h->batch, idx0, true);
        }
        for (int j = 0; j < k; ++j) {
            const auto idxj = llama_batch_ext_add_token(h->batch, 0, draft[j]);
            const llama_pos pj = cur_pos + 1 + j;
            if (idxj < 0 || !llama_batch_ext_set_pos(h->batch, idxj, &pj)) return fail(h, "模型投机批次位置无效");
            llama_batch_ext_set_output_logits(h->batch, idxj, true);
        }

        if (llama_process(h->context, LLAMA_PROCESS_TYPE_DECODE, h->batch) != 0) {
            return stopped(h) ? 1 : fail(h, "离线模型生成失败");
        }
        ++n_forward_steps;

        // Thermal pacing on sustained bursts (>32 forward steps); actual power draw is not measured.
        if (n_forward_steps > 32 && (n_forward_steps % 4 == 0)) {
            std::this_thread::sleep_for(std::chrono::microseconds(1500));
        }

        bool all_accepted = true;
        for (int j = 0; j < k; ++j) {
            const llama_token verified = sample_next_token_at(h->context, j, vocab, grammar);
            if (verified == LLAMA_TOKEN_NULL) return fail(h, "离线模型采样失败");
            if (verified == draft[j]) {
                if (!emit_token_piece(vocab, verified, piece, sink, user)) return fail(h, "模型字符解码失败");
                corpus.push_back(verified);
                ++n_generated;
                ++n_spec_accepted;
            } else {
                llama_memory_seq_rm(llama_get_memory(h->context), 0, cur_pos + 1 + j, -1);
                cur_pos = cur_pos + 1 + j;
                cur_token = verified;
                all_accepted = false;
                break;
            }
        }
        if (all_accepted) {
            cur_pos = cur_pos + 1 + k;
            cur_token = sample_next_token_at(h->context, k, vocab, grammar);
            if (cur_token == LLAMA_TOKEN_NULL) return fail(h, "离线模型采样失败");
        }
    }
    return fail(h, "离线模型输出达到上限，未保存不完整结果");
}

extern "C" int32_t rh_llm_generate(rh_llm *h, const char *path, const char *prompt, int32_t length,
                                   int32_t max_tokens, int32_t json, rh_llm_sink sink, void *user) {
    try { return generate(h, path, prompt, length, max_tokens, json != 0, sink, user); }
    catch (const std::exception &) { return h ? fail(h, "离线模型运行失败，资源已保留，未切换服务") : 2; }
}
