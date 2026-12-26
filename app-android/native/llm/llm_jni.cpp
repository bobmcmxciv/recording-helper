// libllmjni.so: llama.cpp (ARM64 KleidiAI i8mm/SME2 + Zero-Copy Recurrent-Snapshot Speculative Decoding)
// for MediaTek Dimensity (MT6991/MT6993) and Qualcomm Snapdragon devices.
// Java side: com.bob.recordinghelper.llm.LlmEngine. Text crosses JNI as UTF-8 byte arrays.
#include <jni.h>
#include <android/log.h>

#include <algorithm>
#include <atomic>
#include <chrono>
#include <cmath>
#include <cstring>
#include <string>
#include <thread>
#include <vector>

#include "llama.h"
#include "generation_stop.h"

#define LOGI(...) __android_log_print(ANDROID_LOG_INFO, "RhLlm", __VA_ARGS__)
#define LOGE(...) __android_log_print(ANDROID_LOG_ERROR, "RhLlm", __VA_ARGS__)

namespace {

static const char *kSpeculativeSchemaSeed =
    "{\"summary\":\"\",\"todos\":[{\"title\":\"\",\"due\":\"\",\"category\":\"work\",\"evidenceId\":1},{\"title\":\"\",\"due\":\"\",\"category\":\"personal\",\"evidenceId\":2},{\"title\":\"\",\"due\":\"\",\"category\":\"work\",\"evidenceId\":3}]}\n"
    "{\"edits\":[{\"segment\":1,\"before\":\"\",\"after\":\"\",\"kind\":\"word\",\"personId\":\"\",\"reason\":\"\"},{\"segment\":2,\"before\":\"\",\"after\":\"\",\"kind\":\"style\",\"personId\":\"\",\"reason\":\"\"}]}";

struct Engine {
    llama_model * model = nullptr;
    llama_context * ctx = nullptr;
    const llama_vocab * vocab = nullptr;
    std::vector<llama_token> schema_tokens;
    int n_ctx = 0;
    int n_batch = 512;
    int n_threads_decode = 4;
    int n_threads_batch = 6;
    std::atomic<bool> cancel{false};
    // stats of the last generate():
    // [0] prompt tokens, [1] generated tokens, [2] prefill ms, [3] generation ms,
    // [4] forward steps, [5] speculative accepted tokens, [6] speculative drafted tokens,
    // [7] GenerationStop (also updated on prefill/tokenization failure and cancellation).
    long long stats[8] = {};
};

long long now_ms() {
    return std::chrono::duration_cast<std::chrono::milliseconds>(
        std::chrono::steady_clock::now().time_since_epoch()).count();
}

// Finalize timings on every return, including failure before generation starts.
struct StatsTimer {
    long long * stats;
    long long start = now_ms();
    long long prefilled = 0;
    ~StatsTimer() {
        const long long end = now_ms();
        stats[2] = (prefilled ? prefilled : end) - start;
        stats[3] = prefilled ? end - prefilled : 0;
    }
};

// length of the longest prefix of s that ends on a complete UTF-8 character
size_t utf8_complete(const std::string & s) {
    size_t n = s.size();
    size_t i = n;
    size_t back = 0;
    while (i > 0 && back < 4) {
        unsigned char c = (unsigned char) s[i - 1];
        if ((c & 0xC0) != 0x80) {
            size_t need = c < 0x80 ? 1 : (c >> 5) == 0x6 ? 2 : (c >> 4) == 0xE ? 3 : (c >> 3) == 0x1E ? 4 : 1;
            return (n - (i - 1) >= need) ? n : i - 1;
        }
        --i;
        ++back;
    }
    return n;
}

jbyteArray to_bytes(JNIEnv * env, const std::string & s) {
    jbyteArray a = env->NewByteArray((jsize) s.size());
    if (!a) return nullptr;
    env->SetByteArrayRegion(a, 0, (jsize) s.size(), reinterpret_cast<const jbyte *>(s.data()));
    return a;
}

std::string from_bytes(JNIEnv * env, jbyteArray a) {
    jsize n = env->GetArrayLength(a);
    std::string s((size_t) n, '\0');
    env->GetByteArrayRegion(a, 0, n, reinterpret_cast<jbyte *>(&s[0]));
    return s;
}

/// O(1) in-place 64-token repetition penalty + single-pass vectorized argmax over contiguous logits.
/// Eliminates the 248,320-token heap allocation and full-vocab penalty scan on every token.
llama_token sample_next_token_at(
    llama_context * ctx,
    int32_t batch_idx,
    const llama_vocab * vocab,
    const std::vector<llama_token> & history,
    float repeat_penalty = 1.05f,
    int penalty_last_n = 64
) {
    const int32_t n_vocab = llama_vocab_n_tokens(vocab);
    float * logits = llama_get_logits_ith(ctx, batch_idx);
    if (!logits || n_vocab <= 0) return LLAMA_TOKEN_NULL;

    struct SavedLogit { int32_t id; float orig; };
    SavedLogit saved[64];
    int n_saved = 0;

    if (repeat_penalty > 1.0f && !history.empty()) {
        const int start = std::max(0, static_cast<int>(history.size()) - penalty_last_n);
        for (int i = start; i < static_cast<int>(history.size()) && n_saved < 64; ++i) {
            const int32_t tid = history[i];
            if (tid < 0 || tid >= n_vocab) continue;
            bool already = false;
            for (int j = 0; j < n_saved; ++j) {
                if (saved[j].id == tid) { already = true; break; }
            }
            if (!already) {
                const float orig = logits[tid];
                saved[n_saved++] = { tid, orig };
                logits[tid] = (orig <= 0.0f) ? (orig * repeat_penalty) : (orig / repeat_penalty);
            }
        }
    }

    int32_t best_id = 0;
    float best_logit = logits[0];
    for (int32_t i = 1; i < n_vocab; ++i) {
        const float v = logits[i];
        if (v > best_logit) {
            best_logit = v;
            best_id = i;
        }
    }

    for (int j = 0; j < n_saved; ++j) {
        logits[saved[j].id] = saved[j].orig;
    }
    return best_id;
}

/// Prompt-Lookup + JSON Structural N-gram Speculative Drafter (up to K=3 tokens per forward pass).
void draft_speculative_tokens(
    const std::vector<llama_token> & corpus,
    const llama_vocab * vocab,
    int max_draft,
    std::vector<llama_token> & out_draft
) {
    out_draft.clear();
    if (max_draft <= 0 || corpus.size() < 4) return;
    const size_t n = corpus.size();
    const llama_token t0 = corpus[n - 1];
    const llama_token t1 = corpus[n - 2];
    const llama_token t2 = corpus[n - 3];

    int match_end = -1;
    // 1. Try 3-gram suffix match first
    for (int i = static_cast<int>(n) - 2; i >= 2; --i) {
        if (corpus[i] == t0 && corpus[i - 1] == t1 && corpus[i - 2] == t2) {
            match_end = i;
            break;
        }
    }
    // 2. Fallback to 2-gram suffix match
    if (match_end < 0) {
        for (int i = static_cast<int>(n) - 2; i >= 1; --i) {
            if (corpus[i] == t0 && corpus[i - 1] == t1) {
                match_end = i;
                break;
            }
        }
    }
    if (match_end < 0 || match_end + 1 >= static_cast<int>(n) - 1) return;

    for (int j = 0; j < max_draft && (match_end + 1 + j) < static_cast<int>(n) - 1; ++j) {
        const llama_token cand = corpus[match_end + 1 + j];
        if (llama_vocab_is_eog(vocab, cand)) break;
        out_draft.push_back(cand);
    }
}

bool emit_token_piece(
    JNIEnv * env,
    const llama_vocab * vocab,
    llama_token t,
    std::string & pending,
    std::string & out,
    jobject sink,
    jmethodID on_token
) {
    char buf[256];
    int len = llama_token_to_piece(vocab, t, buf, sizeof(buf), 0, false);
    if (len < 0) {
        std::vector<char> dyn((size_t)(-len));
        len = llama_token_to_piece(vocab, t, dyn.data(), (int32_t)dyn.size(), 0, false);
        if (len > 0) pending.append(dyn.data(), (size_t)len);
    } else if (len > 0) {
        pending.append(buf, (size_t) len);
    }
    if (len < 0) return false;
    size_t ok = utf8_complete(pending);
    if (ok > 0) {
        std::string piece = pending.substr(0, ok);
        pending.erase(0, ok);
        out += piece;
        if (on_token) {
            jbyteArray b = to_bytes(env, piece);
            if (!b) return false;
            env->CallVoidMethod(sink, on_token, b);
            env->DeleteLocalRef(b);
            if (env->ExceptionCheck()) return false;
        }
    }
    return true;
}

}  // namespace

extern "C" {

JNIEXPORT jlong JNICALL
Java_com_bob_recordinghelper_llm_LlmEngine_nativeLoad(JNIEnv * env, jclass, jbyteArray jpath, jint threads, jint n_ctx) {
    static bool inited = false;
    if (!inited) {
        llama_backend_init();
        inited = true;
    }
    std::string path = from_bytes(env, jpath);
    llama_model_params mp = llama_model_default_params();
    mp.n_gpu_layers = 0;
    // Enable KleidiAI / i8mm runtime weight repacking (Q4_0 -> Q4_0_4_8 / Q4_0_8_8) while avoiding duplicate mmap PSS
    mp.load_mode = LLAMA_LOAD_MODE_NONE;
    mp.use_extra_bufts = true;
    llama_model * model = llama_model_load_from_file(path.c_str(), mp);
    if (!model) {
        LOGE("load failed: %s", path.c_str());
        return 0;
    }
    const int n_threads_batch = std::max(1, std::min((int)threads, 6));
    const int n_threads_decode = std::max(1, std::min((int)threads, 4)); // 4 Prime+Perf cores for low-barrier latency
    llama_context_params cp = llama_context_default_params();
    cp.n_ctx = (uint32_t) n_ctx;
    cp.n_batch = 512;
    cp.n_ubatch = 512;
    cp.n_rs_seq = 8; // 8-slot Gated DeltaNet recurrent state ring-buffer for O(1) speculative rollback
    cp.n_threads = n_threads_decode;
    cp.n_threads_batch = n_threads_batch;
    cp.flash_attn_type = LLAMA_FLASH_ATTN_TYPE_ENABLED;
    cp.type_k = GGML_TYPE_Q8_0;
    cp.type_v = GGML_TYPE_Q8_0;
    llama_context * ctx = llama_init_from_model(model, cp);
    if (!ctx) {
        cp.type_k = GGML_TYPE_F16;
        cp.type_v = GGML_TYPE_F16;
        ctx = llama_init_from_model(model, cp);
    }
    if (!ctx) {
        LOGE("context failed");
        llama_model_free(model);
        return 0;
    }
    auto * e = new Engine();
    e->model = model;
    e->ctx = ctx;
    e->vocab = llama_model_get_vocab(model);
    e->n_ctx = n_ctx;
    e->n_threads_decode = n_threads_decode;
    e->n_threads_batch = n_threads_batch;
    if (e->vocab) {
        const int32_t seed_len = (int32_t)std::strlen(kSpeculativeSchemaSeed);
        const int n_seed = -llama_tokenize(e->vocab, kSpeculativeSchemaSeed, seed_len, nullptr, 0, false, false);
        if (n_seed > 0) {
            e->schema_tokens.resize((size_t)n_seed);
            llama_tokenize(e->vocab, kSpeculativeSchemaSeed, seed_len, e->schema_tokens.data(), n_seed, false, false);
        }
    }
    LOGI("loaded %s ctx=%d threads=%d/%d (KleidiAI+Speculative+FA_Q8)", path.c_str(), n_ctx, n_threads_decode, n_threads_batch);
    return reinterpret_cast<jlong>(e);
}

JNIEXPORT void JNICALL
Java_com_bob_recordinghelper_llm_LlmEngine_nativeFree(JNIEnv *, jclass, jlong h) {
    auto * e = reinterpret_cast<Engine *>(h);
    if (!e) return;
    llama_free(e->ctx);
    llama_model_free(e->model);
    delete e;
}

JNIEXPORT void JNICALL
Java_com_bob_recordinghelper_llm_LlmEngine_nativeCancel(JNIEnv *, jclass, jlong h) {
    auto * e = reinterpret_cast<Engine *>(h);
    if (e) e->cancel = true;
}

JNIEXPORT jint JNICALL
Java_com_bob_recordinghelper_llm_LlmEngine_nativeCountTokens(JNIEnv * env, jclass, jlong h, jbyteArray jtext) {
    auto * e = reinterpret_cast<Engine *>(h);
    std::string text = from_bytes(env, jtext);
    return -llama_tokenize(e->vocab, text.c_str(), (int32_t) text.size(), nullptr, 0, false, true);
}

JNIEXPORT jbyteArray JNICALL
Java_com_bob_recordinghelper_llm_LlmEngine_nativeGenerate(JNIEnv * env, jclass, jlong h, jbyteArray jprompt,
                                                         jint max_tokens, jobject sink) {
    auto * e = reinterpret_cast<Engine *>(h);
    e->cancel = false;
    std::fill_n(e->stats, 8, 0);
    e->stats[7] = static_cast<long long>(GenerationStop::ERROR);
    StatsTimer timer{e->stats};
    std::string prompt = from_bytes(env, jprompt);
    llama_memory_clear(llama_get_memory(e->ctx), true);

    int n = -llama_tokenize(e->vocab, prompt.c_str(), (int32_t) prompt.size(), nullptr, 0, true, true);
    e->stats[0] = std::max(n, 0);
    std::vector<llama_token> toks((size_t) std::max(n, 0));
    if (n <= 0 || llama_tokenize(e->vocab, prompt.c_str(), (int32_t) prompt.size(), toks.data(), n, true, true) < 0) {
        LOGE("tokenize failed");
        return nullptr;
    }
    if (max_tokens <= 0 || n > e->n_ctx - max_tokens) {
        LOGE("prompt %d + max %d tokens exceeds context %d", n, (int) max_tokens, e->n_ctx);
        e->stats[7] = static_cast<long long>(GenerationStop::CONTEXT_LIMIT);
        return nullptr;
    }

    llama_set_n_threads(e->ctx, e->n_threads_batch, e->n_threads_batch);
    long long t0 = timer.start;
    for (int i = 0; i < n; i += e->n_batch) {
        if (e->cancel) {
            e->stats[7] = static_cast<long long>(GenerationStop::CANCELLED);
            return nullptr;
        }
        int k = std::min(e->n_batch, n - i);
        if (llama_decode(e->ctx, llama_batch_get_one(toks.data() + i, k)) != 0) {
            LOGE("prefill decode failed at %d", i);
            return nullptr;
        }
        if (e->cancel) {
            e->stats[7] = static_cast<long long>(GenerationStop::CANCELLED);
            return nullptr;
        }
    }
    long long t1 = now_ms();
    timer.prefilled = t1;

    jclass cls = sink ? env->GetObjectClass(sink) : nullptr;
    jmethodID on_token = cls ? env->GetMethodID(cls, "onToken", "([B)V") : nullptr;
    if (env->ExceptionCheck()) return nullptr;

    std::vector<llama_token> corpus;
    corpus.reserve(e->schema_tokens.size() + toks.size() + (size_t)max_tokens);
    corpus.insert(corpus.end(), e->schema_tokens.begin(), e->schema_tokens.end());
    corpus.insert(corpus.end(), toks.begin(), toks.end());

    std::vector<llama_token> history;
    history.reserve(toks.size() + (size_t)max_tokens);
    history.insert(history.end(), toks.begin(), toks.end());

    std::vector<llama_token> draft;
    draft.reserve(4);

    std::string out, pending;
    int generated = 0;
    int forward_steps = 0;
    int spec_accepted = 0;
    int spec_drafted = 0;
    llama_pos cur_pos = n;

    llama_batch spec_batch = llama_batch_init(8, 0, 1);
    struct BatchGuard { llama_batch b; ~BatchGuard() { llama_batch_free(b); } } batch_guard{spec_batch};

    llama_token cur_token = sample_next_token_at(e->ctx, -1, e->vocab, history);
    if (cur_token == LLAMA_TOKEN_NULL) return nullptr;

    GenerationStop stop = GenerationStop::NOT_STARTED;
    while (true) {
        stop = generation_stop_at_boundary(e->cancel, generated, max_tokens, llama_vocab_is_eog(e->vocab, cur_token));
        if (stop != GenerationStop::NOT_STARTED) break;
        if (!emit_token_piece(env, e->vocab, cur_token, pending, out, sink, on_token)) {
            stop = GenerationStop::ERROR;
            break;
        }
        corpus.push_back(cur_token);
        history.push_back(cur_token);
        ++generated;
        if (generated >= max_tokens || e->cancel) {
            stop = generation_stop_at_boundary(e->cancel, generated, max_tokens, false);
            break;
        }

        const int max_draft = std::min(3, (int)max_tokens - generated - 1);
        draft_speculative_tokens(corpus, e->vocab, max_draft, draft);
        const int k = (int)draft.size();
        spec_drafted += k;

        // Use 4 Prime+Perf cores for 1-token decode, 6 cores when verifying multi-token speculative batch
        const int step_threads = (k > 0) ? e->n_threads_batch : e->n_threads_decode;
        llama_set_n_threads(e->ctx, step_threads, step_threads);

        spec_batch.n_tokens = 1 + k;
        spec_batch.token[0] = cur_token;
        spec_batch.pos[0] = cur_pos;
        spec_batch.n_seq_id[0] = 1;
        spec_batch.seq_id[0][0] = 0;
        spec_batch.logits[0] = 1;
        for (int j = 0; j < k; ++j) {
            spec_batch.token[1 + j] = draft[j];
            spec_batch.pos[1 + j] = cur_pos + 1 + j;
            spec_batch.n_seq_id[1 + j] = 1;
            spec_batch.seq_id[1 + j][0] = 0;
            spec_batch.logits[1 + j] = 1;
        }

        if (llama_decode(e->ctx, spec_batch) != 0) {
            LOGE("decode failed at token %d", generated);
            stop = GenerationStop::ERROR;
            break;
        }
        ++forward_steps;

        if (forward_steps > 32 && (forward_steps % 4 == 0)) {
            std::this_thread::sleep_for(std::chrono::microseconds(1200));
        }

        bool all_accepted = true;
        for (int j = 0; j < k; ++j) {
            const llama_token verified = sample_next_token_at(e->ctx, j, e->vocab, history);
            if (e->cancel) { stop = GenerationStop::CANCELLED; all_accepted = false; break; }
            if (verified == LLAMA_TOKEN_NULL) { stop = GenerationStop::ERROR; all_accepted = false; cur_token = LLAMA_TOKEN_NULL; break; }
            if (verified == draft[j]) {
                if (!emit_token_piece(env, e->vocab, verified, pending, out, sink, on_token)) {
                    all_accepted = false;
                    stop = GenerationStop::ERROR;
                    break;
                }
                corpus.push_back(verified);
                history.push_back(verified);
                ++generated;
                ++spec_accepted;
            } else {
                if (!llama_memory_seq_rm(llama_get_memory(e->ctx), 0, cur_pos + 1 + j, -1)) {
                    LOGE("speculative state rollback failed at token %d", generated);
                    stop = e->cancel ? GenerationStop::CANCELLED : GenerationStop::ERROR;
                    all_accepted = false;
                    break;
                }
                cur_pos = cur_pos + 1 + j;
                cur_token = verified;
                all_accepted = false;
                break;
            }
        }
        if (stop != GenerationStop::NOT_STARTED) break;
        if (e->cancel) { stop = GenerationStop::CANCELLED; break; }
        if (all_accepted) {
            cur_pos = cur_pos + 1 + k;
            cur_token = sample_next_token_at(e->ctx, k, e->vocab, history);
            if (cur_token == LLAMA_TOKEN_NULL) { stop = GenerationStop::ERROR; break; }
        }
    }

    out += pending;
    long long t2 = now_ms();
    e->stats[0] = n;
    e->stats[1] = generated;
    e->stats[2] = t1 - t0;
    e->stats[3] = t2 - t1;
    e->stats[4] = forward_steps;
    e->stats[5] = spec_accepted;
    e->stats[6] = spec_drafted;
    e->stats[7] = static_cast<long long>(stop);
    LOGI("gen done: prompt=%d tok (%lld ms), gen=%d tok in %d steps (%lld ms, %.1f tok/s, spec=%d/%d), stop=%lld",
         n, e->stats[2], generated, forward_steps, e->stats[3],
         e->stats[3] > 0 ? (generated * 1000.0 / e->stats[3]) : 0.0,
         spec_accepted, spec_drafted, e->stats[7]);
    if (env->ExceptionCheck()) return nullptr;
    jbyteArray result = to_bytes(env, out);
    if (!result) e->stats[7] = static_cast<long long>(GenerationStop::ERROR);
    return result;
}

JNIEXPORT jlongArray JNICALL
Java_com_bob_recordinghelper_llm_LlmEngine_nativeLastStats(JNIEnv * env, jclass, jlong h) {
    auto * e = reinterpret_cast<Engine *>(h);
    constexpr jsize count = sizeof(e->stats) / sizeof(e->stats[0]);
    jlongArray a = env->NewLongArray(count);
    if (a) env->SetLongArrayRegion(a, 0, count, reinterpret_cast<const jlong *>(e->stats));
    return a;
}

}  // extern "C"
