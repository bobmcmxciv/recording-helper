#pragma once
#include <stdint.h>
#ifdef __cplusplus
extern "C" {
#endif
typedef struct rh_llm rh_llm;
typedef void (*rh_llm_sink)(const char *bytes, int32_t count, void *user);
rh_llm *rh_llm_create(void);
void rh_llm_cancel(rh_llm *handle);
int32_t rh_llm_validate(rh_llm *handle, const char *model_path);
void rh_llm_destroy(rh_llm *handle);
// 0: complete; 1: cancelled; other: error (no partial output may be committed).
int32_t rh_llm_generate(rh_llm *handle, const char *model_path, const char *prompt, int32_t prompt_bytes,
                        int32_t max_tokens, int32_t json_output, rh_llm_sink sink, void *user);
const char *rh_llm_error(const rh_llm *handle);
const char *rh_llm_stats(const rh_llm *handle);
#ifdef __cplusplus
}
#endif
