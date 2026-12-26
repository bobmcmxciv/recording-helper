package com.bob.recordinghelper.asr

/** A delegate's NaN/overflow must never become a successful blank CTC segment. */
internal class NonFiniteLogitsException : IllegalStateException("语音引擎输出非有限数值")

internal object LogitHealth {
    fun argmax(row: FloatArray): Int {
        require(row.isNotEmpty())
        var best = -1
        var bestValue = Float.NEGATIVE_INFINITY
        for (i in row.indices) {
            val value = row[i]
            if (value.isNaN() || value == Float.POSITIVE_INFINITY) throw NonFiniteLogitsException()
            // Negative infinity may be a valid mask, but a row needs at least one finite candidate.
            if (value > bestValue) {
                best = i
                bestValue = value
            }
        }
        if (best < 0) throw NonFiniteLogitsException()
        return best
    }
}
