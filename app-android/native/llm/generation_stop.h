#pragma once

#include <cstdint>

// JNI stats slot 7. Keep values in sync with LlmEngine.StopReason.
enum class GenerationStop : int64_t {
    NOT_STARTED = 0,
    EOG = 1,
    MAX_TOKENS = 2,
    CANCELLED = 3,
    ERROR = 4,
    CONTEXT_LIMIT = 5,
};

// Reaching the budget is truncation: no further token was evaluated to prove natural EOG.
// Cancellation wins even if it arrives on the last budgeted token.
inline GenerationStop generation_stop_at_boundary(bool cancelled, int generated, int budget, bool eog) {
    if (cancelled) return GenerationStop::CANCELLED;
    if (generated >= budget) return GenerationStop::MAX_TOKENS;
    if (eog) return GenerationStop::EOG;
    return GenerationStop::NOT_STARTED;
}
