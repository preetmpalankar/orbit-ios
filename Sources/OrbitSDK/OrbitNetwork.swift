import Foundation
#if canImport(UIKit) && !os(watchOS)
import UIKit
#endif

/// Opt-in cost insights for the app's own HTTP calls (docs/COST_ADDONS_PROTOCOL.md section 3). Nothing here runs until
/// the app calls it, and it only observes: responses are never changed. Sent with the key passed to `Orbit.start`.
///
/// ```swift
/// let session = OrbitNetwork.session(configuration: .default)          // or, in your own URLSessionTaskDelegate:
/// func urlSession(_ s: URLSession, task: URLSessionTask, didFinishCollecting m: URLSessionTaskMetrics) {
///     OrbitNetwork.record(task: task, metrics: m)
/// }
/// ```
/// Only host, method, templated path, counts, bytes, latency buckets and AI token numbers leave the device.
public enum OrbitNetwork {
    static let shared = NetworkMeter { await Orbit.consent.postAppMetrics($0) }

    /// Call from `urlSession(_:task:didFinishCollecting:)`.
    public static func record(task: URLSessionTask, metrics: URLSessionTaskMetrics) { shared.record(task: task, metrics: metrics) }

    /// Adds AI token numbers for a non-streamed response from an AI provider (OpenAI, Azure OpenAI, Anthropic, Gemini,
    /// Bedrock). Reads `data` only; bodies over 1 MB are skipped.
    public static func observe(response: URLResponse, data: Data) { shared.observe(response: response, data: data) }

    /// A session that records every task. `delegate`, if given, still receives every callback.
    public static func session(configuration: URLSessionConfiguration, delegate: URLSessionDelegate? = nil, delegateQueue: OperationQueue? = nil) -> URLSession {
        URLSession(configuration: configuration, delegate: OrbitNetworkDelegate(wrapping: delegate), delegateQueue: delegateQueue)
    }

    /// Sends what is counted now, in the background. Otherwise sent at most once a minute and when the app goes to the background.
    public static func flush() { shared.flush() }
}

/// Records each task's metrics, then forwards every callback to the wrapped delegate.
public final class OrbitNetworkDelegate: NSObject, URLSessionTaskDelegate {
    public let wrapped: URLSessionDelegate?
    var meter = OrbitNetwork.shared

    public init(wrapping delegate: URLSessionDelegate? = nil) { wrapped = delegate }

    public func urlSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
        meter.record(task: task, metrics: metrics)
        (wrapped as? URLSessionTaskDelegate)?.urlSession?(session, task: task, didFinishCollecting: metrics)
    }

    // Every other delegate method (data, download, auth, redirects) goes straight to the wrapped delegate.
    public override func responds(to aSelector: Selector!) -> Bool { super.responds(to: aSelector) || (wrapped?.responds(to: aSelector) ?? false) }
    public override func forwardingTarget(for aSelector: Selector!) -> Any? { wrapped?.responds(to: aSelector) == true ? wrapped : nil }
}

/// Thread-safe per-window aggregation, one entry per host + method + path (+ model for AI token rows).
final class NetworkMeter: @unchecked Sendable {
    static let bounds: [Double] = [50, 100, 200, 300, 500, 750, 1000, 1500, 2000, 3000, 5000, 7500, 10000, 15000, 20000, 30000, 60000]
    static let maxEntries = 500

    struct Entry: Codable, Equatable {
        var host: String, method: String, path: String
        var calls = 0, s2xx = 0, s3xx = 0, s4xx = 0, s5xx = 0, failed = 0, rateLimited = 0, bytesOut = 0, bytesIn = 0, sized = 0
        var latencyMs = [Int](repeating: 0, count: NetworkMeter.bounds.count + 1)
        var provider: String?, model: String?
        var inputTokens: Int?, outputTokens: Int?, cacheReadTokens: Int?, cacheWriteTokens: Int?
    }
    struct Payload: Encodable { var platform = "ios"; let package: String; let versionName: String; let metrics: [Entry] }
    struct Sample { var url: URL; var method: String; var status: Int?; var bytesOut = 0; var bytesIn = 0; var ms: Double }
    struct Usage: Equatable { var model: String?; var input = 0, output = 0, cacheRead = 0, cacheWrite = 0 }

    private let lock = NSLock()
    private var entries: [String: Entry] = [:]
    private var stopped = false, sending = false, watching = false
    private var last: TimeInterval
    private let send: (Data) async -> (Int, Data)?
    private let now: () -> TimeInterval
    let package: String, versionName: String

    init(package: String = Bundle.main.bundleIdentifier ?? "unknown",
         versionName: String = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0",
         now: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
         send: @escaping (Data) async -> (Int, Data)?) {
        self.package = package; self.versionName = versionName; self.now = now; self.send = send
        last = now()
    }

    private func sync<T>(_ f: () -> T) -> T { lock.lock(); defer { lock.unlock() }; return f() }

    var isStopped: Bool { sync { stopped } }
    var snapshot: [Entry] { sync { entries.values.sorted { ($0.path, $0.model ?? "") < ($1.path, $1.model ?? "") } } }

    // MARK: recording

    func record(task: URLSessionTask, metrics: URLSessionTaskMetrics) {
        guard let url = task.originalRequest?.url ?? task.currentRequest?.url else { return }
        let http = task.response as? HTTPURLResponse
        let tx = metrics.transactionMetrics
        add(Sample(url: url, method: task.originalRequest?.httpMethod ?? "GET", status: task.error == nil ? http?.statusCode : nil,
                   bytesOut: tx.reduce(0) { $0 + Int(clamping: $1.countOfRequestBodyBytesSent) },
                   bytesIn: tx.reduce(0) { $0 + Int(clamping: $1.countOfResponseBodyBytesReceived) },
                   ms: metrics.taskInterval.duration * 1000))
    }

    /// One finished call. `status` nil = network error, cancelled or no response (counted as failed).
    func add(_ s: Sample) {
        guard let host = Self.host(s.url) else { return }
        let method = s.method.uppercased()
        guard method.range(of: "^[A-Z]{3,10}$", options: .regularExpression) != nil else { return }
        update(host: host, method: method, path: Self.template(s.url), model: nil) { e in
            e.calls += 1
            switch s.status {
            case nil: e.failed += 1
            case let c? where (200..<300).contains(c): e.s2xx += 1
            case let c? where (300..<400).contains(c): e.s3xx += 1
            case let c? where (400..<500).contains(c): e.s4xx += 1; if c == 429 { e.rateLimited += 1 }
            case let c? where (500..<600).contains(c): e.s5xx += 1
            default: break
            }
            e.bytesOut += max(0, s.bytesOut)
            if s.status != nil { e.bytesIn += max(0, s.bytesIn); e.sized += 1 }
            e.latencyMs[Self.bucket(s.ms)] += 1
        }
    }

    func observe(response: URLResponse, data: Data) {
        guard let http = response as? HTTPURLResponse, let url = http.url, let host = Self.host(url),
              let t = Self.aiTarget(host: host, path: url.path) else { return }
        var u: Usage?
        if t.provider == "bedrock", let i = http.value(forHTTPHeaderField: "x-amzn-bedrock-input-token-count").flatMap(Int.init) {
            u = Usage(input: max(0, i), output: max(0, http.value(forHTTPHeaderField: "x-amzn-bedrock-output-token-count").flatMap(Int.init) ?? 0))
        }
        if data.count <= 1 << 20, let j = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any], let b = Self.usage(t.provider, j) { u = b }
        guard let u else { return }
        let model = String((u.model ?? t.pathModel ?? "unknown").prefix(120))
        // AI provider calls are POSTs; token rows sit beside the call row (same path, own model), as the server merges them.
        update(host: host, method: "POST", path: Self.template(url), model: model) { e in
            e.provider = t.provider
            e.inputTokens = (e.inputTokens ?? 0) + u.input
            e.outputTokens = (e.outputTokens ?? 0) + u.output
            e.cacheReadTokens = (e.cacheReadTokens ?? 0) + u.cacheRead
            e.cacheWriteTokens = (e.cacheWriteTokens ?? 0) + u.cacheWrite
        }
    }

    private func update(host: String, method: String, path: String, model: String?, _ f: (inout Entry) -> Void) {
        let due: Bool = sync {
            if stopped { return false }
            let k = [host, method, path, model ?? ""].joined(separator: "\u{1}")
            if entries[k] == nil {
                if entries.count >= Self.maxEntries { return false }
                entries[k] = Entry(host: host, method: method, path: path, model: model)
            }
            f(&entries[k]!)
            if !watching { watching = true; watchBackground() }
            return now() - last >= 60
        }
        if due { flush() }
    }

    private func watchBackground() {
        #if canImport(UIKit) && !os(watchOS)
        NotificationCenter.default.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: nil) { [weak self] _ in self?.flush() }
        #endif
    }

    // MARK: sending

    /// Sends and clears the window. 400/404 or `{accepted:false}` stops sending until the next launch; other failures drop the window.
    @discardableResult func flush() -> Task<Void, Never>? {
        let body: Data? = sync {
            guard !stopped, !sending, !entries.isEmpty,
                  let b = try? JSONEncoder().encode(Payload(package: package, versionName: versionName, metrics: Array(entries.values))) else { return nil }
            entries = [:]; last = now(); sending = true
            return b
        }
        guard let body else { return nil }
        return Task.detached(priority: .utility) { [self] in
            let r = await send(body)
            let stop = r.map { code, data in
                code == 400 || code == 404 || ((200..<300).contains(code) && ((try? JSONSerialization.jsonObject(with: data)) as? [String: Any])?["accepted"] as? Bool == false)
            } ?? false
            sync { sending = false; if stop { stopped = true; entries = [:] } }
        }
    }

    // MARK: pure helpers

    static func bucket(_ ms: Double) -> Int { bounds.firstIndex { ms <= $0 } ?? bounds.count }

    /// Lower-cased host, with the port when one is given; nil for anything the server would reject (IPv6, odd schemes).
    static func host(_ url: URL) -> String? {
        guard let s = url.scheme?.lowercased(), s == "https" || s == "http", var h = url.host?.lowercased() else { return nil }
        if let p = url.port { h += ":\(p)" }
        return h.range(of: "^[a-z0-9.-]{1,253}(:[0-9]{1,5})?$", options: .regularExpression) != nil ? h : nil
    }

    /// Path with the query dropped and id-like segments (digits, UUIDs, long hex or base64-ish, emails) as `{id}`.
    static func template(_ url: URL) -> String {
        let raw = URLComponents(url: url, resolvingAgainstBaseURL: false)?.percentEncodedPath ?? url.path
        let p = raw.split(separator: "/", omittingEmptySubsequences: false)
            .map { s in isId(s.removingPercentEncoding ?? String(s)) ? "{id}" : String(s) }.joined(separator: "/")
        return p.isEmpty ? "/" : String(p.prefix(300))
    }

    static func isId(_ s: String) -> Bool {
        let tokenish = { (c: Character) in c.isASCII && (c.isLetter || c.isNumber || "-_=+".contains(c)) }
        guard !s.isEmpty else { return false }
        return s.contains("@")
            || s.allSatisfy { $0.isASCII && $0.isNumber }
            || UUID(uuidString: s) != nil
            || (s.count >= 16 && s.allSatisfy(\.isHexDigit))
            || (s.count >= 20 && s.allSatisfy(tokenish) && s.contains(where: \.isNumber))
    }

    struct AiTarget: Equatable { let provider: String; let pathModel: String? }

    /// The AI call this is, or nil (same hosts and paths as docs/AI_USAGE_PROTOCOL.md).
    static func aiTarget(host: String, path: String) -> AiTarget? {
        let openai = ["/chat/completions", "/responses", "/embeddings", "/completions"].contains { path.contains($0) }
        if host == "api.openai.com" { return openai ? AiTarget(provider: "openai", pathModel: nil) : nil }
        if host.hasSuffix(".openai.azure.com") { return openai ? AiTarget(provider: "azure_openai", pathModel: nil) : nil }
        if host == "api.anthropic.com" {
            return path.hasPrefix("/v1/messages") && !path.contains("/batches") && !path.contains("count_tokens") ? AiTarget(provider: "anthropic", pathModel: nil) : nil
        }
        if host == "generativelanguage.googleapis.com", let r = path.range(of: "/models/[^/:]+:(generateContent|streamGenerateContent)", options: .regularExpression) {
            let m = path[r].dropFirst("/models/".count).split(separator: ":").first.map(String.init)
            return AiTarget(provider: "google", pathModel: m)
        }
        if host.range(of: "^bedrock-runtime\\.[a-z0-9-]+\\.amazonaws\\.com$", options: .regularExpression) != nil,
           path.range(of: "^/model/[^/]+/(invoke|invoke-with-response-stream|converse|converse-stream)$", options: .regularExpression) != nil {
            return AiTarget(provider: "bedrock", pathModel: path.split(separator: "/")[1].removingPercentEncoding)
        }
        return nil
    }

    /// Token numbers from one non-streamed JSON response; nil when it carries no usage.
    static func usage(_ provider: String, _ o: [String: Any]) -> Usage? {
        func num(_ v: Any?) -> Int { guard let d = (v as? NSNumber)?.doubleValue, d.isFinite, d > 0 else { return 0 }; return Int(min(d, 1e15)) }
        func obj(_ v: Any?) -> [String: Any] { v as? [String: Any] ?? [:] }
        let model = o["model"] as? String ?? o["modelVersion"] as? String
        switch provider {
        case "anthropic":
            guard o["usage"] != nil else { return nil }
            let u = obj(o["usage"])
            return Usage(model: model, input: num(u["input_tokens"]), output: num(u["output_tokens"]), cacheRead: num(u["cache_read_input_tokens"]), cacheWrite: num(u["cache_creation_input_tokens"]))
        case "google":
            guard o["usageMetadata"] != nil else { return nil }
            let u = obj(o["usageMetadata"]), cached = num(u["cachedContentTokenCount"])
            return Usage(model: model, input: max(0, num(u["promptTokenCount"]) - cached), output: num(u["candidatesTokenCount"]), cacheRead: cached)
        case "bedrock":
            guard o["usage"] != nil else { return nil }
            let u = obj(o["usage"])
            return Usage(model: model, input: num(u["inputTokens"]), output: num(u["outputTokens"]), cacheRead: num(u["cacheReadInputTokens"]), cacheWrite: num(u["cacheWriteInputTokens"]))
        default: // openai, azure_openai: Responses API shape, then Chat Completions / Completions / Embeddings
            guard o["usage"] != nil else { return nil }
            let u = obj(o["usage"])
            if u["input_tokens"] != nil {
                let cached = num(obj(u["input_tokens_details"])["cached_tokens"])
                return Usage(model: model, input: max(0, num(u["input_tokens"]) - cached), output: num(u["output_tokens"]), cacheRead: cached)
            }
            let cached = num(obj(u["prompt_tokens_details"])["cached_tokens"])
            return Usage(model: model, input: max(0, num(u["prompt_tokens"]) - cached), output: num(u["completion_tokens"]), cacheRead: cached)
        }
    }
}
