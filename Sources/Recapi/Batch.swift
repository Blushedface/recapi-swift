/// One recipient in a recommendation job. Only ready rows carry a list.
public struct BatchResult: Sendable {
    public let userID: String
    public let recommendationID: String?
    public let status: String
    public let items: [Item]

    fileprivate init(_ row: JSONValue) throws(RecapiError) {
        guard let user = row["user_id"]?.stringValue, let state = row["status"]?.stringValue,
            let list = parseItems(row["items"]?.arrayValue ?? [], slot: "exploit"),
            row["items"] == nil || row["items"] == .null || row["items"]?.arrayValue != nil
        else { throw RecapiError(code: "invalid_response", message: "malformed batch result") }
        userID = user
        status = state
        recommendationID = row["recommendation_id"]?.stringValue
        items = list
    }
}

private let batchesPath = "/v1/recommendation-jobs"

extension RecapiClient {
    /// Queue a job on your server using a secret key. Save the batch ID to resume later.
    public func recommendBatch(userIDs: [String], placement: String, count: Int) async throws(RecapiError) -> Batch {
        let body = JSONValue.object([
            "user_ids": .strings(userIDs), "placement": .string(placement), "count": .number(Double(count)),
        ])
        let reply = try await call("POST", batchesPath, body: body, timeout: timeout)
        guard let id = reply?["job_id"]?.stringValue, let batch = try? getBatch(id) else {
            throw RecapiError(code: "invalid_response", message: "missing or invalid job_id")
        }
        return batch
    }

    /// Reopen a batch without submitting a new job.
    public func getBatch(_ id: String) throws(RecapiError) -> Batch {
        guard (1...80).contains(id.utf8.count),
            id.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") })
        else { throw RecapiError.invalid("invalid batch id") }
        return Batch(id: id, client: self)
    }
}

/// Iteration waits for the job to complete and reads one page at a time.
/// Starting a new iteration always starts at the first page.
public struct Batch: AsyncSequence, Sendable {
    public typealias Element = BatchResult
    public let id: String
    fileprivate let client: RecapiClient
    private var path: String { "\(batchesPath)/\(id)" }

    public func cancel() async throws(RecapiError) {
        _ = try await client.call("DELETE", path, timeout: client.timeout)
    }

    public func makeAsyncIterator() -> Iterator { Iterator(batch: self) }

    private func read(_ suffix: String = "", query: [String: String] = [:]) async throws -> JSONValue {
        try Task.checkCancellation()
        let reply = try await client.withRetry(untilClosed: false) {
            try await client.call("GET", path + suffix, query: query, timeout: client.timeout)
        }
        guard let reply else { throw RecapiError(code: "invalid_response", message: "empty batch response") }
        return reply
    }

    private func wait() async throws {
        var delay = 2.0
        while true {
            let state = try await read()["status"]?.stringValue
            switch state {
            case "completed": return
            case "queued", "running":
                if await client.sleep(delay, false) { throw CancellationError() }
                delay = Swift.min(delay * 2, 30)
            default:
                throw RecapiError(code: "batch_failed", message: "batch status: \(state ?? "unknown")")
            }
        }
    }

    public struct Iterator: AsyncIteratorProtocol {
        fileprivate let batch: Batch
        private var page: ArraySlice<JSONValue> = []
        private var offset: Int? = 0

        fileprivate init(batch: Batch) { self.batch = batch }

        public mutating func next() async throws -> BatchResult? {
            try Task.checkCancellation()
            while page.isEmpty {
                guard let start = offset else { return nil }
                if start == 0 { try await batch.wait() }
                let response = try await batch.read("/results", query: ["offset": String(start)])
                guard let rows = response["results"]?.arrayValue,
                    case .number(let n) = response["next_offset"] ?? .number(0),
                    let next = Int(exactly: n), next == 0 || next > start
                else { throw RecapiError(code: "invalid_response", message: "malformed batch page") }
                page = rows[...]
                offset = next == 0 ? nil : next
            }
            return try BatchResult(page.removeFirst())
        }
    }
}
