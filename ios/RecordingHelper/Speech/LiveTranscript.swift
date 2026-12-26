import Foundation

/// Audio ranges, not string suffixes, identify revisions. Final ranges never regress to volatile text.
struct LiveTranscript {
    private struct Span {
        let start: Int64
        let end: Int64
        let text: String
        let final: Bool
        func overlaps(_ start: Int64, _ end: Int64) -> Bool { self.start < end && start < self.end }
    }
    private(set) var generation = 0
    private var spans: [Span] = []

    var text: String {
        spans.reduce(into: "") { result, span in
            guard !span.text.isEmpty else { return }
            if !result.isEmpty { result += "\n" }
            result += span.text
        }
    }

    mutating func reset() {
        generation &+= 1
        spans.removeAll(keepingCapacity: true)
    }

    @discardableResult
    mutating func update(_ text: String, start: Int64, end: Int64, final: Bool, generation: Int) -> Bool {
        guard generation == self.generation, start >= 0, end > start else { return false }
        guard !spans.contains(where: { $0.final && $0.overlaps(start, end) }) else { return false }
        spans.removeAll { !$0.final && $0.overlaps(start, end) }
        spans.append(Span(start: start, end: end, text: text.trimmingCharacters(in: .whitespacesAndNewlines), final: final))
        spans.sort { $0.start < $1.start }
        return true
    }
}
