import Foundation

#if canImport(FoundationNetworking)
    import FoundationNetworking
#endif

/// A failed call. `status` is nil when no HTTP response was received.
///
/// `code` is the API's error code (invalid_request, rate_limited,
/// quota_exceeded...) or a client one: network, timeout, invalid_response,
/// http_error, invalid_argument (a refused argument, nothing was sent).
public struct RecapiError: Error, Sendable, CustomStringConvertible {
    public let code: String
    public let message: String
    public let status: Int?
    /// The Retry-After header in seconds, nil when absent or not seconds.
    public let retryAfter: Double?
    /// upsertItems' items the API refused (code invalid_request, status 200):
    /// `upserted` others were stored. Empty for any other failure.
    public internal(set) var rejected: [RejectedItem] = []
    public internal(set) var upserted = 0
    /// The errors page's section for this code, sent by the API: nil from an
    /// older server and on client codes. `description` ends with it; `message`
    /// stays the API's.
    public let docsURL: String?

    public init(code: String, message: String, status: Int? = nil, retryAfter: Double? = nil, docsURL: String? = nil) {
        self.code = code
        self.message = message
        self.status = status
        self.retryAfter = retryAfter
        self.docsURL = docsURL?.isEmpty == false ? docsURL : nil
    }

    /// An item upsertItems sent and the API refused: `index` is its position in the caller's list.
    public struct RejectedItem: Sendable, Equatable {
        public let index: Int
        public let error: String
    }

    static func invalid(_ message: String) -> RecapiError { RecapiError(code: "invalid_argument", message: message) }

    public var description: String {
        status.map { "recapi: \(code) (HTTP \($0)): \(messageAndFix)" } ?? "recapi: \(code): \(messageAndFix)"
    }

    /// The message, then ", see <docsURL>" when the API sent one: what the
    /// error and the library's lines print, so a log names the fix.
    var messageAndFix: String { docsURL.map { "\(message), see \($0)" } ?? message }

    /// Whether trying again later can succeed (quota_exceeded can't until it resets).
    public var isRetryable: Bool {
        if code == "network" || code == "timeout" { return true }
        if status == 429 { return code != "quota_exceeded" }
        return (status ?? 0) >= 500
    }

    /// Whether recapi couldn't answer in time or failed on its side.
    public var isOutage: Bool { code == "network" || code == "timeout" || (status ?? 0) >= 500 }

    /// Whether recommend and popular answer this failure with a list instead of
    /// throwing it. An outage, a limit or a revoked key can start on a live site
    /// with no deploy, and a page must not pay for it: stderr and the dashboard
    /// show it. What's left (a bad request, a reply that isn't the API's) can't
    /// start without a deploy, and a developer sees it on the first run.
    var spareThePage: Bool { isOutage || status == 429 || keyRefused }

    /// A key or shop recapi won't serve: any other call fails too.
    var keyRefused: Bool { status == 401 || status == 403 }
}

private let codeByStatus = [
    400: "invalid_request", 401: "unauthorized", 403: "forbidden", 404: "not_found", 413: "too_large",
    429: "rate_limited",
]

/// Refuses redirects: a 3xx (an http:// base URL sent on to https) fails like
/// a 4xx, or a DELETE would look done.
final class NoRedirects: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}

/// Percent-encodes everything but RFC 3986's unreserved characters.
func escape(_ s: String) -> String {
    var allowed = CharacterSet.alphanumerics.intersection(CharacterSet(charactersIn: Unicode.Scalar(0)..<Unicode.Scalar(128)))
    allowed.insert(charactersIn: "-._~")
    return s.addingPercentEncoding(withAllowedCharacters: allowed) ?? s
}

/// Only these literal HTTPS destinations may receive credentials.
struct FleetRoute {
    static let owners = ["https://api-a.recapi.io", "https://api-b.recapi.io"]
    var expires = DispatchTime.now()
    var refreshing = false
    var candidates: [(String, Double)] = []

    init(_ reply: JSONValue? = nil) {
        guard let origins = reply?["origins"]?.arrayValue else { return }
        let weights = reply?["weights"]?.arrayValue ?? []
        for (i, origin) in origins.enumerated() {
            guard let url = origin.stringValue, Self.owners.contains(url) else { continue }
            if weights.isEmpty {
                candidates.append((url, 1))
            } else if i < weights.count, case .number(let w) = weights[i], w >= 1, w < 1e19, w.rounded() == w {
                candidates.append((url, w))
            }
        }
        var ttl = 15.0
        if case .number(let seconds)? = reply?["ttl"] { ttl = min(15, max(1, seconds)) }
        expires = .now() + (candidates.isEmpty ? 2 : ttl)
    }

    func pick(_ draw: Double) -> String? {
        var point = candidates.reduce(0) { $0 + $1.1 } * draw
        for (origin, weight) in candidates {
            point -= weight
            if point < 0 { return origin }
        }
        return nil
    }
}

extension RecapiClient {
    private func fleetOwner(_ timeout: Double) async -> String? {
        // Concurrent requests can use the gateway during discovery.
        let refresh = lock.locked {
            guard !fleet.refreshing, fleet.expires <= .now() else { return false }
            fleet.refreshing = true
            return true
        }
        if refresh {
            let origin = FleetRoute.owners.randomElement()!
            let reply = try? await exchange(origin, "GET", "/fleet/route", query: [:], body: nil, timeout: min(0.4, timeout / 4))
            var placement = FleetRoute(reply)
            if placement.candidates.isEmpty { placement.expires = .now() + 2 }
            lock.locked { fleet = placement }
        }
        return lock.locked { fleet.refreshing ? nil : fleet.pick(random()) }
    }

    /// Sends one request within `timeout` seconds and returns a 2xx reply's
    /// JSON (nil for an empty body). Every failure is a RecapiError.
    func call(
        _ method: String, _ path: String, query: [String: String] = [:], body: JSONValue? = nil,
        timeout: Double
    ) async throws(RecapiError) -> JSONValue? {
        // The event sender assigns a stable UUID to every queued event.
        guard base == "https://api.recapi.io", ["/v1/recommendations", "/v1/popular", "/v1/events"].contains(path)
        else { return try await exchange(base, method, path, query: query, body: body, timeout: timeout) }
        let deadline = DispatchTime.now() + max(0, timeout)
        let left = { max(0, Double(Int64(deadline.uptimeNanoseconds) - Int64(DispatchTime.now().uptimeNanoseconds)) / 1e9) }
        if timeout > 0, let owner = await fleetOwner(timeout) {
            do {
                return try await exchange(owner, method, path, query: query, body: body, timeout: left() / 2)
            } catch {
                guard error.isOutage, error.status == nil || (error.status ?? 0) >= 500 else { throw error }
                lock.locked { fleet.expires = .now() }
            }
        }
        return try await exchange(base, method, path, query: query, body: body, timeout: left())
    }

    private func exchange(
        _ origin: String, _ method: String, _ path: String, query: [String: String], body: JSONValue?, timeout: Double
    ) async throws(RecapiError) -> JSONValue? {
        guard timeout > 0 else { throw RecapiError(code: "timeout", message: "request deadline passed") }
        var query = query
        var headers = ["Accept": "application/json", "User-Agent": "recapi-swift/\(RecapiClient.version)"]
        // A public key travels in the URL only on GETs (CDN caching); the API
        // refuses a secret key there.
        if method == "GET" && path != "/fleet/route" && key.hasPrefix(publicKeyPrefix) {
            query["key"] = key
        } else {
            headers["Authorization"] = "Bearer \(key)"
        }
        var target = origin + path
        if !query.isEmpty {
            target += "?" + query.keys.sorted().map { "\(escape($0))=\(escape(query[$0]!))" }.joined(separator: "&")
        }
        guard let url = URL(string: target) else {
            throw RecapiError(code: "invalid_request", message: "bad URL \(target)")
        }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
        request.httpMethod = method
        for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
        if let body {
            do {
                request.httpBody = try body.serialized()
            } catch {
                throw RecapiError(code: "invalid_request", message: "\(error)")
            }
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let (data, response) = try await send(request, timeout: timeout)
        guard let http = response as? HTTPURLResponse else {
            throw RecapiError(code: "network", message: "not an HTTP response")
        }
        // A reply cut mid-body can read as whole: its length tells.
        if http.expectedContentLength >= 0 && Int64(data.count) != http.expectedContentLength {
            throw RecapiError(
                code: "network", message: "reply cut short: \(data.count) of \(http.expectedContentLength) bytes")
        }
        guard (200..<300).contains(http.statusCode) else { throw httpError(http, data) }
        if data.isEmpty { return nil }
        do {
            return try JSONValue.parse(data)
        } catch {
            throw RecapiError(code: "invalid_response", message: "malformed JSON reply: \(error)")
        }
    }

    /// Linux's URLSession ignores timeoutInterval, so the deadline is the
    /// client's own: a timer races the request and cancels it.
    private func send(_ request: URLRequest, timeout: Double) async throws(RecapiError) -> (Data, URLResponse) {
        let result = await withCheckedContinuation { (c: CheckedContinuation<Result<(Data, URLResponse), RecapiError>, Never>) in
            let once = Once(c)
            let task = session.dataTask(with: request) { data, response, error in
                if let response, error == nil {
                    once.resume(.success((data ?? Data(), response)))
                } else if let error = error as? URLError, error.code == .timedOut {
                    once.resume(.failure(RecapiError(code: "timeout", message: "no answer in time: \(error)")))
                } else {
                    once.resume(.failure(RecapiError(code: "network", message: "\(error.map { "\($0)" } ?? "no response")")))
                }
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) {
                if once.resume(.failure(RecapiError(code: "timeout", message: "no answer within \(timeout) s"))) {
                    task.cancel()
                }
            }
            task.resume()
        }
        return try result.get()
    }
}

/// Resumes a continuation once: the first of a reply and its timer wins.
final class Once<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T, Never>?

    init(_ continuation: CheckedContinuation<T, Never>) { self.continuation = continuation }

    @discardableResult
    func resume(_ value: T) -> Bool {
        let c: CheckedContinuation<T, Never>? = lock.locked {
            defer { continuation = nil }
            return continuation
        }
        c?.resume(returning: value)
        return c != nil
    }
}

func httpError(_ response: HTTPURLResponse, _ data: Data) -> RecapiError {
    let payload = (try? JSONValue.parse(data))?["error"]
    let status = response.statusCode
    var code = payload?["code"]?.stringValue ?? ""
    if code.isEmpty { code = codeByStatus[status] ?? (status >= 500 ? "internal" : "http_error") }
    var message = payload?["message"]?.stringValue ?? ""
    if message.isEmpty { message = "HTTP \(status)" }
    var retryAfter: Double?
    if let header = response.value(forHTTPHeaderField: "Retry-After"),
        let seconds = Double(header.trimmingCharacters(in: .whitespaces)), seconds >= 0, seconds.isFinite
    {
        retryAfter = seconds
    }
    // Only a string: an older server sends none.
    let docsURL = payload?["docs_url"]?.stringValue
    return RecapiError(code: code, message: message, status: status, retryAfter: retryAfter, docsURL: docsURL)
}

/// Items of a recommendation or popular reply; nil when one has no id.
func parseItems(_ raw: [JSONValue], slot: String) -> [Item]? {
    var items: [Item] = []
    for e in raw {
        guard let id = e["item_id"]?.stringValue else { return nil }
        var score = 0.0
        if case .number(let n)? = e["score"] { score = n }
        let s = e["slot"]?.stringValue ?? ""
        let metadata = e["metadata"]?.objectValue
        items.append(
            Item(
                itemID: id, score: score, slot: s.isEmpty ? slot : s,
                metadata: metadata?.isEmpty == false ? metadata : nil, why: e["why"]?.stringValue))
    }
    return items
}
