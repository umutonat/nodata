/// Maps large batches on worker tasks in contiguous chunks, keeping input order; small batches stay serial.
enum ParallelMap {
    static func map<Input: Sendable, Output: Sendable>(
        _ inputs: [Input], minimumChunk: Int = 256, _ transform: @escaping @Sendable (Input) throws -> Output
    ) async throws -> [Output] {
        let workers = CandidateReads.workerCount
        guard workers > 1, inputs.count >= minimumChunk * 2 else { return try inputs.map(transform) }
        let chunk = max(minimumChunk, (inputs.count + workers - 1) / workers)
        return try await withThrowingTaskGroup(of: (Int, [Output]).self) { group in
            for start in stride(from: 0, to: inputs.count, by: chunk) {
                let slice = Array(inputs[start ..< min(start + chunk, inputs.count)])
                group.addTask { try (start, slice.map(transform)) }
            }
            var parts: [(Int, [Output])] = []
            for try await part in group {
                parts.append(part)
            }
            return parts.sorted { $0.0 < $1.0 }.flatMap(\.1)
        }
    }
}
