#include "llama_bench_bridge.h"
#include "llama.h"
#include <TargetConditionals.h>
#include <CoreFoundation/CoreFoundation.h>
#include <os/proc.h>
#include <unistd.h>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <cmath>
#include <string>
#include <vector>
#include <sstream>
#include <fstream>
#include <iomanip>

extern "C" int proc_pid_rusage(int pid, int flavor, void *buffer);

namespace {

struct RUsageSnap {
    double t;
    uint64_t userTime;
    uint64_t sysTime;
    uint64_t billedSysTime;
    uint64_t instructions;
    uint64_t cycles;
    uint64_t billedEnergy;
    uint64_t servicedEnergy;
    uint64_t pUserTime;
    uint64_t pSysTime;
    uint64_t pInstructions;
    uint64_t pCycles;
    uint64_t energyNJ;
    uint64_t pEnergyNJ;
    uint64_t neuralFootprint;
    uint64_t maxNeuralFootprint;
    uint64_t physFootprint;
};

static RUsageSnap snap_rusage() {
    uint64_t r[56];
    std::memset(r, 0, sizeof(r));
    proc_pid_rusage(getpid(), 6, r);
    RUsageSnap s;
    s.t = CFAbsoluteTimeGetCurrent();
    s.userTime = r[2];
    s.sysTime = r[3];
    s.physFootprint = r[9];
    s.billedSysTime = r[27];
    s.instructions = r[31];
    s.cycles = r[32];
    s.billedEnergy = r[33];
    s.servicedEnergy = r[34];
    s.pUserTime = r[38];
    s.pSysTime = r[39];
    s.pInstructions = r[40];
    s.pCycles = r[41];
    s.energyNJ = r[42];
    s.pEnergyNJ = r[43];
    s.neuralFootprint = r[46];
    s.maxNeuralFootprint = r[47];
    return s;
}

static std::string json_escape(const std::string &in) {
    std::ostringstream o;
    for (unsigned char c : in) {
        switch (c) {
            case '"': o << "\\\""; break;
            case '\\': o << "\\\\"; break;
            case '\b': o << "\\b"; break;
            case '\f': o << "\\f"; break;
            case '\n': o << "\\n"; break;
            case '\r': o << "\\r"; break;
            case '\t': o << "\\t"; break;
            default:
                if (c < 0x20) {
                    o << "\\u" << std::hex << std::setw(4) << std::setfill('0') << (int)c << std::dec;
                } else {
                    o << c;
                }
        }
    }
    return o.str();
}

static std::string diff_rusage_json(const RUsageSnap &a, const RUsageSnap &b) {
    double dt = std::max(1e-6, b.t - a.t);
    double dEnergyJ = double(b.energyNJ - a.energyNJ) * 1e-9;
    double dPEnergyJ = double(b.pEnergyNJ - a.pEnergyNJ) * 1e-9;
    double dEEnergyJ = dEnergyJ - dPEnergyJ;
    double dBilledJ = double(b.billedEnergy - a.billedEnergy) * 1e-9;
    double dServicedJ = double(b.servicedEnergy - a.servicedEnergy) * 1e-9;
    double avgW = dEnergyJ / dt;
    double billedAvgW = dBilledJ / dt;
    double dInstr = double(b.instructions - a.instructions) / 1e9;
    double dCycles = double(b.cycles - a.cycles) / 1e9;
    double physMB = double(b.physFootprint) / 1048576.0;

    std::ostringstream o;
    o << std::fixed << std::setprecision(4);
    o << "{"
      << "\"dt_s\":" << dt << ","
      << "\"energy_j\":" << dEnergyJ << ","
      << "\"p_energy_j\":" << dPEnergyJ << ","
      << "\"e_energy_j\":" << dEEnergyJ << ","
      << "\"billed_energy_j\":" << dBilledJ << ","
      << "\"serviced_energy_j\":" << dServicedJ << ","
      << "\"avg_power_w\":" << avgW << ","
      << "\"billed_avg_power_w\":" << billedAvgW << ","
      << "\"instructions_g\":" << dInstr << ","
      << "\"cycles_g\":" << dCycles << ","
      << "\"phys_mb\":" << std::setprecision(1) << physMB
      << "}";
    return o.str();
}

static void batch_set_tokens(llama_batch_ext * batch, const llama_token * tokens, int32_t n_tokens, llama_pos pos_0) {
    llama_batch_ext_clear(batch);
    for (int32_t i = 0; i < n_tokens; ++i) {
        const int32_t idx = llama_batch_ext_add_token(batch, 0, tokens[i]);
        const llama_pos pos = pos_0 + i;
        llama_batch_ext_set_pos(batch, idx, &pos);
    }
    llama_batch_ext_set_output_logits(batch, n_tokens - 1, true);
}

struct CaseSpec {
    std::string name;
    std::string prompt;
    int max_tokens;
    bool greedy;
};

} // namespace

extern "C" int run_gguf_bench_suite(
    const char * model_id,
    const char * model_path,
    const char * compute_unit,
    int n_threads,
    const char * out_json_path
) {
    bool is_gpu = (std::strcmp(compute_unit, "gpu") == 0);
    bool is_cpu_pure = (std::strcmp(compute_unit, "cpu_pure") == 0);
    bool is_cpu_amx = (std::strcmp(compute_unit, "cpu_amx") == 0);
    bool is_cpu_sme2 = (std::strcmp(compute_unit, "cpu_sme2") == 0 || std::strcmp(compute_unit, "cpu") == 0);
    bool is_qwen35 = (std::strstr(model_id, "3.5") != nullptr);

    if (is_cpu_pure || is_cpu_amx) {
        setenv("GGML_KLEIDIAI_SME", "0", 1);
    } else {
        unsetenv("GGML_KLEIDIAI_SME");
    }

    fprintf(stderr, "[LLMBench] Starting GGUF suite: model=%s cu=%s threads=%d path=%s\n",
            model_id, compute_unit, n_threads, model_path);
    fflush(stderr);

    // 1. Measure 3s idle baseline
    RUsageSnap idle_a = snap_rusage();
    usleep(3000 * 1000);
    RUsageSnap idle_b = snap_rusage();

    llama_backend_init();

#if TARGET_OS_IPHONE
    uint64_t avail_before_mb = os_proc_available_memory() / 1048576ULL;
#else
    uint64_t avail_before_mb = 0;
#endif
    RUsageSnap load_a = snap_rusage();

    llama_model_params mparams = llama_model_default_params();
    ggml_backend_dev_t empty_devs[1] = { nullptr };
    ggml_backend_dev_t accel_devs[2] = { nullptr, nullptr };
    if (is_gpu) {
        mparams.n_gpu_layers = 999;
        mparams.use_extra_bufts = false;
    } else if (is_cpu_pure) {
        mparams.n_gpu_layers = 0;
        mparams.use_extra_bufts = false;
        mparams.devices = empty_devs;
    } else if (is_cpu_amx) {
        mparams.n_gpu_layers = 0;
        mparams.use_extra_bufts = false;
        ggml_backend_dev_t blas_dev = ggml_backend_dev_by_type(GGML_BACKEND_DEVICE_TYPE_ACCEL);
        if (blas_dev) {
            accel_devs[0] = blas_dev;
            mparams.devices = accel_devs;
        } else {
            mparams.devices = empty_devs;
        }
    } else {
        // cpu_sme2 / cpu: use KleidiAI SME2 extra buffer type + Accelerate BLAS AMX
        mparams.n_gpu_layers = 0;
        mparams.use_extra_bufts = true;
        ggml_backend_dev_t blas_dev = ggml_backend_dev_by_type(GGML_BACKEND_DEVICE_TYPE_ACCEL);
        if (blas_dev) {
            accel_devs[0] = blas_dev;
            mparams.devices = accel_devs;
        } else {
            mparams.devices = empty_devs;
        }
    }

    llama_model * model = llama_model_load_from_file(model_path, mparams);
    if (!model) {
        fprintf(stderr, "[LLMBench] ERROR: failed to load model from %s\n", model_path);
        return 1;
    }

    const llama_vocab * vocab = llama_model_get_vocab(model);

    llama_context_params cparams = llama_context_default_params();
    cparams.n_ctx = 4096;
    cparams.n_batch = 2048;
    cparams.n_ubatch = 512;
    cparams.n_threads = n_threads;
    cparams.n_threads_batch = n_threads;
    cparams.offload_kqv = is_gpu;
    cparams.op_offload = (is_gpu || is_cpu_amx || is_cpu_sme2);

    llama_context * ctx = llama_init_from_model(model, cparams);
    if (!ctx) {
        fprintf(stderr, "[LLMBench] ERROR: failed to create context\n");
        llama_model_free(model);
        return 2;
    }

    RUsageSnap load_b = snap_rusage();
#if TARGET_OS_IPHONE
    uint64_t avail_after_mb = os_proc_available_memory() / 1048576ULL;
#else
    uint64_t avail_after_mb = 0;
#endif
    double load_s = load_b.t - load_a.t;

    fprintf(stderr, "[LLMBench] Loaded in %.2fs, avail_before=%lluMB, avail_after=%lluMB, phys=%.1fMB\n",
            load_s, (unsigned long long)avail_before_mb, (unsigned long long)avail_after_mb,
            double(load_b.physFootprint) / 1048576.0);
    fflush(stderr);

    const std::string long_passage =
        "项目组本周完成了录音助手的本地转写测试，手机端使用 NPU 推理，整段四十九分钟的会议录音在一分钟内转写完成，准确率与云端服务基本一致。接下来的重点是把特征提取和音频解码移到原生代码，并评估在平板上运行本地大模型进行摘要的可行性，同时关注功耗和发热。";
    const std::string short_prompt = "请用三句话概括：本地运行大模型有哪些好处和限制？";
    std::string repeated_passage;
    for (int i = 0; i < 12; ++i) {
        repeated_passage += long_passage;
    }
    const std::string long_prompt =
        "以下是一段会议记录，请阅读后用三句话总结要点。\n" + repeated_passage + "\n" + short_prompt;

    std::vector<CaseSpec> cases = {
        {"long_prompt", long_prompt, 256, true},
        {"short_prompt_r0", short_prompt, 128, true},
        {"short_prompt_r1", short_prompt, 128, true},
        {"arithmetic", "请只输出计算结果的数字：17乘以23等于多少？", 32, true},
        {"translation", "将下面的话翻译成英文，只输出译文：明天下午三点开会。", 64, true},
        {"todos", "下面是虚构记录：小林负责周五提交预算，小王负责下周一确认会议室。只输出JSON数组，每项包含负责人、事项、时间，不要添加记录中没有的信息。", 128, true}
    };

    llama_batch_ext * batch = llama_batch_ext_init(ctx);

    std::ostringstream cases_json;
    cases_json << "[";

    for (size_t ci = 0; ci < cases.size(); ++ci) {
        const auto & c = cases[ci];
        llama_memory_clear(llama_get_memory(ctx), true);

        llama_sampler * smpl = llama_sampler_chain_init(llama_sampler_chain_default_params());
        if (c.greedy) {
            llama_sampler_chain_add(smpl, llama_sampler_init_greedy());
        } else {
            llama_sampler_chain_add(smpl, llama_sampler_init_min_p(0.05f, 1));
            llama_sampler_chain_add(smpl, llama_sampler_init_temp(0.7f));
            llama_sampler_chain_add(smpl, llama_sampler_init_dist(LLAMA_DEFAULT_SEED));
        }

        std::string formatted = "<|im_start|>user\n" + c.prompt + "<|im_end|>\n<|im_start|>assistant\n";
        if (is_qwen35) {
            formatted += "<think>\n\n</think>\n\n";
        }

        int n_prompt = -llama_tokenize(vocab, formatted.c_str(), formatted.size(), nullptr, 0, true, true);
        std::vector<llama_token> prompt_tokens(n_prompt);
        llama_tokenize(vocab, formatted.c_str(), formatted.size(), prompt_tokens.data(), prompt_tokens.size(), true, true);

        RUsageSnap pre_a = snap_rusage();
        batch_set_tokens(batch, prompt_tokens.data(), n_prompt, 0);
        int ret = llama_process(ctx, LLAMA_PROCESS_TYPE_DECODE, batch);
        if (ret != 0) {
            fprintf(stderr, "[LLMBench] ERROR: prefill llama_process ret=%d on case %s\n", ret, c.name.c_str());
            llama_sampler_free(smpl);
            break;
        }
        llama_token tok = llama_sampler_sample(smpl, ctx, -1);
        RUsageSnap pre_b = snap_rusage();

        double ttft_s = std::max(1e-6, pre_b.t - pre_a.t);
        double ttft_ms = ttft_s * 1000.0;
        double prefill_tps = double(n_prompt) / ttft_s;

        std::string output_text;
        std::vector<int32_t> out_token_ids;
        bool eos_observed = false;
        int gen_tokens = 0;

        RUsageSnap dec_a = pre_b;
        int n_ctx_used = n_prompt;

        while (gen_tokens < c.max_tokens) {
            if (llama_vocab_is_eog(vocab, tok)) {
                eos_observed = true;
                break;
            }
            out_token_ids.push_back((int32_t)tok);
            char buf[256];
            int n = llama_token_to_piece(vocab, tok, buf, sizeof(buf), 0, true);
            if (n > 0) {
                output_text.append(buf, n);
            }
            gen_tokens++;
            if (gen_tokens >= c.max_tokens) {
                break;
            }
            batch_set_tokens(batch, &tok, 1, n_ctx_used);
            n_ctx_used++;
            ret = llama_process(ctx, LLAMA_PROCESS_TYPE_DECODE, batch);
            if (ret != 0) {
                fprintf(stderr, "[LLMBench] ERROR: decode llama_process ret=%d\n", ret);
                break;
            }
            tok = llama_sampler_sample(smpl, ctx, -1);
        }
        RUsageSnap dec_b = snap_rusage();
        llama_sampler_free(smpl);

        double dec_s = std::max(1e-6, dec_b.t - dec_a.t);
        // GenieX / standard benchmark counts generatedTokens / decodeElapsed
        double decode_tps = (gen_tokens > 0) ? (double(gen_tokens) / dec_s) : 0.0;
        double decode_steps_tps = (gen_tokens > 1) ? (double(gen_tokens - 1) / dec_s) : decode_tps;

        double pre_energy_j = double(pre_b.energyNJ - pre_a.energyNJ) * 1e-9;
        double dec_energy_j = double(dec_b.energyNJ - dec_a.energyNJ) * 1e-9;
        double pre_j_per_tok = (n_prompt > 0) ? (pre_energy_j / double(n_prompt)) : 0.0;
        double dec_j_per_tok = (gen_tokens > 0) ? (dec_energy_j / double(gen_tokens)) : 0.0;

        fprintf(stderr, "[LLMBench] case=%s prompt_tok=%d ttft=%.1fms prefill=%.2ft/s gen_tok=%d decode=%.2ft/s (steps=%.2ft/s) pre_W=%.2fW dec_W=%.2fW eos=%d\n",
                c.name.c_str(), n_prompt, ttft_ms, prefill_tps, gen_tokens, decode_tps, decode_steps_tps,
                pre_energy_j / ttft_s, dec_energy_j / dec_s, eos_observed ? 1 : 0);
        fflush(stderr);

        if (ci > 0) cases_json << ",";
        cases_json << std::fixed << std::setprecision(3)
                   << "{"
                   << "\"case\":\"" << json_escape(c.name) << "\","
                   << "\"prompt_tokens\":" << n_prompt << ","
                   << "\"ttft_ms\":" << ttft_ms << ","
                   << "\"prefill_tps\":" << prefill_tps << ","
                   << "\"gen_tokens\":" << gen_tokens << ","
                   << "\"decode_s\":" << dec_s << ","
                   << "\"decode_tps\":" << decode_tps << ","
                   << "\"decode_steps_tps\":" << decode_steps_tps << ","
                   << "\"eos_observed\":" << (eos_observed ? "true" : "false") << ","
                   << std::setprecision(4)
                   << "\"prefill_j_per_token\":" << pre_j_per_tok << ","
                   << "\"decode_j_per_token\":" << dec_j_per_tok << ","
                   << "\"rusage_prefill\":" << diff_rusage_json(pre_a, pre_b) << ","
                   << "\"rusage_decode\":" << diff_rusage_json(dec_a, dec_b) << ","
                   << "\"rusage_total\":" << diff_rusage_json(pre_a, dec_b) << ","
                   << "\"token_ids\":[";
        for (size_t ti = 0; ti < out_token_ids.size(); ++ti) {
            if (ti > 0) cases_json << ",";
            cases_json << out_token_ids[ti];
        }
        cases_json << "],"
                   << "\"output\":\"" << json_escape(output_text) << "\""
                   << "}";
    }
    cases_json << "]";

    llama_batch_ext_free(batch);
    llama_free(ctx);
    llama_model_free(model);

    std::ostringstream root;
    root << std::fixed << std::setprecision(3)
         << "{\n"
         << "  \"model_id\": \"" << json_escape(model_id) << "\",\n"
         << "  \"runtime\": \"llama_cpp\",\n"
         << "  \"compute_unit\": \"" << json_escape(compute_unit) << "\",\n"
#if TARGET_OS_IPHONE
         << "  \"soc\": \"Apple A19 Pro\",\n"
#else
         << "  \"soc\": \"Apple M5\",\n"
#endif
         << "  \"n_threads\": " << n_threads << ",\n"
         << "  \"n_ctx\": 4096,\n"
         << "  \"load_s\": " << load_s << ",\n"
         << "  \"avail_mem_before_mb\": " << avail_before_mb << ",\n"
         << "  \"avail_mem_after_load_mb\": " << avail_after_mb << ",\n"
         << "  \"phys_mb_after_load\": " << std::setprecision(1) << (double(load_b.physFootprint) / 1048576.0) << ",\n"
         << "  \"rusage_idle\": " << diff_rusage_json(idle_a, idle_b) << ",\n"
         << "  \"rusage_load\": " << diff_rusage_json(load_a, load_b) << ",\n"
         << "  \"cases\": " << cases_json.str() << "\n"
         << "}\n";

    std::ofstream ofs(out_json_path);
    ofs << root.str();
    ofs.close();

    fprintf(stderr, "[LLMBench] Wrote %s\n", out_json_path);
    fflush(stderr);
    return 0;
}
