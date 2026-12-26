#ifndef LLAMA_BENCH_BRIDGE_H
#define LLAMA_BENCH_BRIDGE_H

#ifdef __cplusplus
extern "C" {
#endif

int run_gguf_bench_suite(
    const char * model_id,
    const char * model_path,
    const char * compute_unit,
    int n_threads,
    const char * out_json_path
);

#ifdef __cplusplus
}
#endif

#endif
