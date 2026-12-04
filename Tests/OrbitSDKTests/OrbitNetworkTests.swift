import Foundation
import Testing
@testable import OrbitSDK

/// Records each send and answers with `reply`.
final class FakeSink: @unchecked Sendable {
    private let lock = NSLock()
    var reply: (Int, Data)? = (202, Data(#"{"accepted":true}"#.utf8))
    private(set) var bodies: [[String: Any]] = []
    var count: Int { lock.lock(); defer { lock.unlock() }; return bodies.count }
    func send(_ d: Data) -> (Int, Data)? {
        lock.lock(); defer { lock.unlock() }
        bodies.append((try? JSONSerialization.jsonObject(with: d)) as? [String: Any] ?? [:])
        return reply
    }
}

final class Clock: @unchecked Sendable { var t: TimeInterval = 1000 }

private func meter(_ sink: FakeSink, _ clock: Clock = Clock()) -> NetworkMeter {
    NetworkMeter(package: "com.acme.shop", versionName: "3.2.0", now: { clock.t }) { sink.send($0) }
}
private func u(_ s: String) -> URL { URL(string: s)! }

@Suite struct OrbitNetworkTests {
    @Test func templatesPaths() {
        #expect(NetworkMeter.template(u("https://a.com/v1/orders/12345?token=secret")) == "/v1/orders/{id}")
        #expect(NetworkMeter.template(u("https://a.com/u/3F2504E0-4F89-11D3-9A0C-0305E82C3301/x")) == "/u/{id}/x")
        #expect(NetworkMeter.template(u("https://a.com/f/deadbeefdeadbeef00")) == "/f/{id}")
        #expect(NetworkMeter.template(u("https://a.com/t/eyJhbGciOiJIUzI1NiJ9abc")) == "/t/{id}")
        #expect(NetworkMeter.template(u("https://a.com/p/a%40b.com")) == "/p/{id}")
        #expect(NetworkMeter.template(u("https://a.com/v1/chat/completions")) == "/v1/chat/completions")
        #expect(NetworkMeter.template(u("https://a.com")) == "/")
        #expect(NetworkMeter.host(u("https://API.Example.com:8443/x")) == "api.example.com:8443")
        #expect(NetworkMeter.host(u("ftp://a.com/x")) == nil)
    }

    @Test func latencyBuckets() {
        #expect(NetworkMeter.bucket(0) == 0)
        #expect(NetworkMeter.bucket(50) == 0)
        #expect(NetworkMeter.bucket(50.1) == 1)
        #expect(NetworkMeter.bucket(60000) == 16)
        #expect(NetworkMeter.bucket(60001) == 17)
    }

    @Test func aggregatesStatusClassesAndBytes() {
        let m = meter(FakeSink())
        for (status, ms) in [(200, 10.0), (204, 120), (304, 10), (404, 10), (429, 10), (503, 70000)] as [(Int, Double)] {
            m.add(.init(url: u("https://api.acme.com/v1/items/\(status)?q=x"), method: "get", status: status, bytesOut: 5, bytesIn: 100, ms: ms))
        }
        m.add(.init(url: u("https://api.acme.com/v1/items/9"), method: "GET", status: nil, bytesOut: 5, bytesIn: 0, ms: 10))
        let e = m.snapshot
        #expect(e.count == 1)
        #expect(e[0].host == "api.acme.com" && e[0].method == "GET" && e[0].path == "/v1/items/{id}")
        #expect([e[0].calls, e[0].s2xx, e[0].s3xx, e[0].s4xx, e[0].s5xx, e[0].failed, e[0].rateLimited] as [Int] == [7, 2, 1, 2, 1, 1, 1])
        #expect((e[0].bytesOut, e[0].bytesIn, e[0].sized) == (35, 600, 6))
        #expect(e[0].latencyMs.count == 18 && e[0].latencyMs[0] == 5 && e[0].latencyMs[2] == 1 && e[0].latencyMs[17] == 1)
    }

    @Test func capsEntries() {
        let m = meter(FakeSink())
        for i in 0..<600 { m.add(.init(url: u("https://a.com/p\(i)x"), method: "GET", status: 200, ms: 1)) }
        #expect(m.snapshot.count == NetworkMeter.maxEntries)
    }

    @Test func parsesAiUsage() {
        #expect(NetworkMeter.aiTarget(host: "api.openai.com", path: "/v1/models") == nil)
        #expect(NetworkMeter.aiTarget(host: "api.anthropic.com", path: "/v1/messages/count_tokens") == nil)
        #expect(NetworkMeter.aiTarget(host: "generativelanguage.googleapis.com", path: "/v1beta/models/gemini-2.0-flash:generateContent")
                == .init(provider: "google", pathModel: "gemini-2.0-flash"))
        #expect(NetworkMeter.aiTarget(host: "bedrock-runtime.us-east-1.amazonaws.com", path: "/model/anthropic.claude-v2%3A1/invoke")
                == .init(provider: "bedrock", pathModel: "anthropic.claude-v2:1"))

        #expect(NetworkMeter.usage("openai", ["model": "gpt-4.1-mini", "usage": ["prompt_tokens": 100, "completion_tokens": 20, "prompt_tokens_details": ["cached_tokens": 40]]])
                == .init(model: "gpt-4.1-mini", input: 60, output: 20, cacheRead: 40))
        #expect(NetworkMeter.usage("openai", ["usage": ["input_tokens": 10, "output_tokens": 3, "input_tokens_details": ["cached_tokens": 4]]])
                == .init(input: 6, output: 3, cacheRead: 4))
        #expect(NetworkMeter.usage("anthropic", ["model": "claude", "usage": ["input_tokens": 5, "output_tokens": 7, "cache_read_input_tokens": 2, "cache_creation_input_tokens": 3]])
                == .init(model: "claude", input: 5, output: 7, cacheRead: 2, cacheWrite: 3))
        #expect(NetworkMeter.usage("google", ["modelVersion": "g", "usageMetadata": ["promptTokenCount": 9, "candidatesTokenCount": 4, "cachedContentTokenCount": 3]])
                == .init(model: "g", input: 6, output: 4, cacheRead: 3))
        #expect(NetworkMeter.usage("openai", ["choices": []]) == nil)

        let m = meter(FakeSink())
        let body = Data(#"{"model":"gpt-4.1-mini","choices":[{"message":{"content":"secret"}}],"usage":{"prompt_tokens":12,"completion_tokens":3}}"#.utf8)
        m.observe(response: HTTPURLResponse(url: u("https://api.openai.com/v1/chat/completions"), statusCode: 200, httpVersion: nil, headerFields: nil)!, data: body)
        m.observe(response: HTTPURLResponse(url: u("https://bedrock-runtime.us-east-1.amazonaws.com/model/m1/invoke"), statusCode: 200, httpVersion: nil,
                                            headerFields: ["X-Amzn-Bedrock-Input-Token-Count": "8", "X-Amzn-Bedrock-Output-Token-Count": "2"])!, data: Data("not json".utf8))
        m.observe(response: HTTPURLResponse(url: u("https://example.com/v1/chat/completions"), statusCode: 200, httpVersion: nil, headerFields: nil)!, data: body)
        let e = m.snapshot
        #expect(e.count == 2)
        let oa = e.first { $0.provider == "openai" }, br = e.first { $0.provider == "bedrock" }
        #expect(oa?.model == "gpt-4.1-mini" && oa?.inputTokens == 12 && oa?.outputTokens == 3 && oa?.calls == 0 && oa?.method == "POST")
        #expect(br?.model == "m1" && br?.inputTokens == 8 && br?.outputTokens == 2)
    }

    @Test func payloadShapeAndMinuteThrottle() async {
        let sink = FakeSink(), clock = Clock()
        let m = meter(sink, clock)
        m.add(.init(url: u("https://api.acme.com/v1/items"), method: "GET", status: 200, bytesIn: 9, ms: 10))
        #expect(sink.count == 0) // under a minute: kept
        clock.t += 61
        m.add(.init(url: u("https://api.acme.com/v1/items"), method: "GET", status: 200, bytesIn: 9, ms: 10))
        for _ in 0..<100 where sink.count == 0 { try? await Task.sleep(nanoseconds: 10_000_000) }
        let b = sink.bodies.first ?? [:]
        #expect(b["platform"] as? String == "ios" && b["package"] as? String == "com.acme.shop" && b["versionName"] as? String == "3.2.0")
        let e = (b["metrics"] as? [[String: Any]])?.first ?? [:]
        #expect(Set(e.keys) == ["host", "method", "path", "calls", "s2xx", "s3xx", "s4xx", "s5xx", "failed", "rateLimited", "bytesOut", "bytesIn", "sized", "latencyMs"])
        #expect(e["calls"] as? Int == 2 && (e["latencyMs"] as? [Int])?.count == 18)
        #expect(m.snapshot.isEmpty)
    }

    @Test(arguments: [(404, "{}"), (400, "{}"), (202, #"{"accepted":false}"#)])
    func stopsUntilNextLaunch(code: Int, body: String) async {
        let sink = FakeSink(); sink.reply = (code, Data(body.utf8))
        let m = meter(sink)
        m.add(.init(url: u("https://a.com/x"), method: "GET", status: 200, ms: 1))
        await m.flush()?.value
        #expect(m.isStopped)
        m.add(.init(url: u("https://a.com/x"), method: "GET", status: 200, ms: 1))
        #expect(m.snapshot.isEmpty && m.flush() == nil && sink.count == 1)
    }

    @Test(arguments: [(500, "{}"), (202, #"{"accepted":true}"#)])
    func otherOutcomesDropWindowAndContinue(code: Int, body: String) async {
        let sink = FakeSink(); sink.reply = (code, Data(body.utf8))
        let m = meter(sink)
        m.add(.init(url: u("https://a.com/x"), method: "GET", status: 200, ms: 1))
        await m.flush()?.value
        #expect(!m.isStopped && m.snapshot.isEmpty)
        sink.reply = nil // network failure
        m.add(.init(url: u("https://a.com/x"), method: "GET", status: 200, ms: 1))
        await m.flush()?.value
        #expect(!m.isStopped && sink.count == 2)
    }

    @Test func delegateRecordsRealTaskAndForwards() async {
        final class Inner: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
            var completed = false
            func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) { completed = true }
        }
        let inner = Inner(), d = OrbitNetworkDelegate(wrapping: inner)
        d.meter = meter(FakeSink())
        let s = URLSession(configuration: .ephemeral, delegate: d, delegateQueue: nil)
        s.dataTask(with: u("http://127.0.0.1:9/nothing/42")).resume() // connection refused; delegate-only task
        for _ in 0..<100 where d.meter.snapshot.isEmpty || !inner.completed { try? await Task.sleep(nanoseconds: 10_000_000) }
        let e = d.meter.snapshot.first
        #expect(e?.host == "127.0.0.1:9" && e?.path == "/nothing/{id}" && e?.calls == 1 && e?.failed == 1)
        #expect(inner.completed)
        s.invalidateAndCancel()
    }

    @Test func postsToAppMetricsWithKey() async {
        final class T: OrbitTransport, @unchecked Sendable {
            var url: URL?
            func send(method: String, url: URL, body: Data?) async throws -> Int { 202 }
            func get(url: URL) async throws -> (Int, Data) { (500, Data()) }
            func exchange(method: String, url: URL, body: Data?) async throws -> (Int, Data) { self.url = url; return (202, Data()) }
        }
        let t = T()
        let c = OrbitConsent(store: MemoryStore(), transport: t, apiURL: "https://orbit.example/api/v1/", key: "pk_live_abcdefghijkl")
        #expect(await c.postAppMetrics(Data("{}".utf8))?.0 == 202)
        #expect(t.url?.absoluteString == "https://orbit.example/api/v1/c/v1/app-metrics?key=pk_live_abcdefghijkl")
        let inert = OrbitConsent(store: MemoryStore(), transport: t, apiURL: "https://orbit.example", key: "")
        #expect(await inert.postAppMetrics(Data()) == nil)
    }
}
