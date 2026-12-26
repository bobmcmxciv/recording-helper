#include "generation_stop.h"
#include <cassert>

int main() {
    // No output is also a legitimate natural EOG when it was actually sampled.
    assert(generation_stop_at_boundary(false, 0, 8, true) == GenerationStop::EOG);
    assert(generation_stop_at_boundary(false, 0, 8, false) == GenerationStop::NOT_STARTED);
    assert(generation_stop_at_boundary(false, 7, 8, true) == GenerationStop::EOG);

    // A sampled next token cannot retroactively prove natural completion after consuming the budget.
    assert(generation_stop_at_boundary(false, 8, 8, false) == GenerationStop::MAX_TOKENS);
    assert(generation_stop_at_boundary(false, 8, 8, true) == GenerationStop::MAX_TOKENS);
    assert(generation_stop_at_boundary(false, 1, 1, false) == GenerationStop::MAX_TOKENS);

    // Speculative acceptance leaves room for the next token; it obeys the same boundary.
    for (int accepted = 0; accepted <= 3; ++accepted) {
        assert(generation_stop_at_boundary(false, 4 + accepted, 8, false) == GenerationStop::NOT_STARTED);
    }
    assert(generation_stop_at_boundary(false, 8, 8, false) == GenerationStop::MAX_TOKENS);

    // Cancellation before prefill, during decoding, and on the last token must not become success.
    assert(generation_stop_at_boundary(true, 0, 8, false) == GenerationStop::CANCELLED);
    assert(generation_stop_at_boundary(true, 4, 8, true) == GenerationStop::CANCELLED);
    assert(generation_stop_at_boundary(true, 8, 8, false) == GenerationStop::CANCELLED);
}
