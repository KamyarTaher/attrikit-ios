import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest
@testable import AttriKitCore

/// The AppTransaction read's own first-open bound, and the ladder that retries a thrown read
/// (planning/audits/2026-12-01-storekit-receiptless/RESULTS.md).
@MainActor
final class AppTransactionBoundTests: XCTestCase {
    private let apiKey = String(repeating: "k", count: 20)

    private func firstOpen(
        evidence: PlatformEvidenceProviding,
        bound: Duration? = nil,
        diagnostics: DiagnosticLines
    ) async throws -> (request: URLRequest, body: [String: Any], waited: Duration) {
        let transport = StubTransport { _, _ in successResult() }
        let configuration = bound.map {
            makeTestConfiguration(transport: transport, evidence: evidence, diagnostic: { diagnostics.append($0) }, appTransactionBound: $0)
        } ?? makeTestConfiguration(transport: transport, evidence: evidence, diagnostic: { diagnostics.append($0) })
        let runtime = CoreRuntime(configuration: configuration)
        let clock = ContinuousClock()
        let started = clock.now
        await runtime.start(apiKey: apiKey, consent: .measurementGranted)
        let sent = await waitUntil(timeout: .seconds(8)) {
            await transport.requests().contains { $0.url?.path.hasSuffix("/v1/ingest/first-open") == true }
        }
        let waited = started.duration(to: clock.now)
        XCTAssertTrue(sent)
        let requests = await transport.requests()
        let request = try XCTUnwrap(requests.first { $0.url?.path.hasSuffix("/v1/ingest/first-open") == true })
        let data = try gunzipStored(XCTUnwrap(request.httpBody))
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        await runtime.shutdown()
        return (request, body, waited)
    }

    /// Runs on the PRODUCTION bounds, so it costs 2.5 s: it is what fails if the read goes back
    /// under the Apple Ads token's 2 s.
    func testAReadAnsweringAfterTwoSecondsReachesTheEnvelopeWhileTheAdsTokenStillTimesOut() async throws {
        XCTAssertEqual(CoreRuntime.appTransactionBound, .seconds(5))
        XCTAssertEqual(CoreRuntime.adServicesBound, .seconds(2))
        let diagnostics = DiagnosticLines()
        let sent = try await firstOpen(
            evidence: SlowTransactionEvidence(transactionDelay: .milliseconds(2_500), adToken: nil),
            diagnostics: diagnostics
        )

        XCTAssertEqual(sent.body["app_transaction_jws"] as? String, "slow-jws")
        XCTAssertNil(sent.body["asa_token"])
        let header = try XCTUnwrap(sent.request.value(forHTTPHeaderField: CoreRuntime.appleAdsTokenHeaderName))
        XCTAssertTrue(header.hasPrefix("outcome=timed_out;"), header)
        let latency = try XCTUnwrap(header.components(separatedBy: "latency_ms=").last.flatMap(Int.init))
        XCTAssertTrue((2_000..<2_500).contains(latency), "the token keeps its own 2 s bound, got \(latency) ms")
        let line = try XCTUnwrap(diagnostics.all.first { $0.contains("AppTransaction read") })
        XCTAssertTrue(line.contains("collected after 1 attempt(s), "), line)
        XCTAssertFalse(line.contains("slow-jws"), "the JWS is never logged")
    }

    func testAReadThatNeverAnswersIsLeftOutAndTheEnvelopeIsSentAtTheBound() async throws {
        let diagnostics = DiagnosticLines()
        let evidence = SlowTransactionEvidence(transactionDelay: .seconds(30), adToken: "ads-token")
        let sent = try await firstOpen(evidence: evidence, bound: .milliseconds(400), diagnostics: diagnostics)

        XCTAssertNil(sent.body["app_transaction_jws"])
        XCTAssertEqual(sent.body["asa_token"] as? String, "ads-token")
        XCTAssertGreaterThanOrEqual(sent.waited, .milliseconds(400))
        XCTAssertLessThan(sent.waited, .milliseconds(1_900))
        XCTAssertTrue(
            diagnostics.all.contains { $0.contains("AppTransaction read: timed_out after 1 attempt(s), ") },
            "\(diagnostics.all)"
        )
        let cancelled = await waitUntil { evidence.readWasCancelled }
        XCTAssertTrue(cancelled, "the read is cancelled at the bound, so the ladder stops there")
    }

    func testAThrownReadIsRetriedAndTheSecondAttemptsJWSIsKept() async {
        let script = ReadScript([.failure(ReadFailed()), .success(.verified("jws-2"))])
        let sleeps = Sleeps()
        let result = await appTransactionLadder(progress: AppTransactionProgress(), sleep: { sleeps.append($0) }) {
            try script.next()
        }
        XCTAssertEqual(result.jws, "jws-2")
        XCTAssertEqual(result.outcome, .collected)
        XCTAssertEqual(result.attempts, 2)
        XCTAssertEqual(sleeps.all, [.milliseconds(250)])
    }

    func testThreeThrownReadsEndTheLadder() async {
        let script = ReadScript([.failure(ReadFailed()), .failure(ReadFailed()), .failure(ReadFailed()), .success(.verified("never"))])
        let sleeps = Sleeps()
        let result = await appTransactionLadder(progress: AppTransactionProgress(), sleep: { sleeps.append($0) }) {
            try script.next()
        }
        XCTAssertNil(result.jws)
        XCTAssertEqual(result.outcome, .failed)
        XCTAssertEqual(result.attempts, 3)
        XCTAssertEqual(script.reads, 3)
        XCTAssertEqual(sleeps.all, [.milliseconds(250), .milliseconds(500)])
    }

    func testAnUnverifiedResultIsNeverRetried() async {
        let script = ReadScript([.success(.unverified), .success(.verified("never"))])
        let result = await appTransactionLadder(progress: AppTransactionProgress(), sleep: { _ in }) {
            try script.next()
        }
        XCTAssertNil(result.jws)
        XCTAssertEqual(result.outcome, .unverified)
        XCTAssertEqual(result.attempts, 1)
        XCTAssertEqual(script.reads, 1)
    }

    /// The injected sleep ignores cancellation, so only the ladder's own check can stop it.
    func testCancellationStopsTheLadder() async {
        let script = ReadScript([.failure(ReadFailed()), .success(.verified("never"))])
        let result = await Task {
            await appTransactionLadder(progress: AppTransactionProgress(), sleep: { _ in }) {
                withUnsafeCurrentTask { $0?.cancel() }
                return try script.next()
            }
        }.value
        XCTAssertNil(result.jws)
        XCTAssertEqual(result.attempts, 1)
        XCTAssertEqual(script.reads, 1)
    }

    func testCancellationDuringABackoffStopsTheLadder() async {
        let script = ReadScript([.failure(ReadFailed()), .success(.verified("never"))])
        let result = await appTransactionLadder(progress: AppTransactionProgress(), sleep: { _ in throw CancellationError() }) {
            try script.next()
        }
        XCTAssertNil(result.jws)
        XCTAssertEqual(result.attempts, 1)
        XCTAssertEqual(script.reads, 1)
    }
}

private struct ReadFailed: Error {}

private final class ReadScript: @unchecked Sendable {
    private let lock = NSLock()
    private var results: [Result<AppTransactionRead, Error>]
    private var count = 0

    init(_ results: [Result<AppTransactionRead, Error>]) { self.results = results }

    var reads: Int {
        lock.lock()
        defer { lock.unlock() }
        return count
    }

    func next() throws -> AppTransactionRead {
        lock.lock()
        defer { lock.unlock() }
        count += 1
        return try results.removeFirst().get()
    }
}

private final class Sleeps: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [Duration] = []

    var all: [Duration] {
        lock.lock()
        defer { lock.unlock() }
        return values
    }

    func append(_ value: Duration) {
        lock.lock()
        values.append(value)
        lock.unlock()
    }
}

private final class DiagnosticLines: @unchecked Sendable {
    private let lock = NSLock()
    private var lines: [String] = []

    var all: [String] {
        lock.lock()
        defer { lock.unlock() }
        return lines
    }

    func append(_ line: String) {
        lock.lock()
        lines.append(line)
        lock.unlock()
    }
}

/// AppTransaction answers after `transactionDelay`. A nil `adToken` means AdServices never answers.
private final class SlowTransactionEvidence: PlatformEvidenceProviding, @unchecked Sendable {
    private let transactionDelay: Duration
    private let adToken: String?
    private let lock = NSLock()
    private var cancelled = false

    init(transactionDelay: Duration, adToken: String?) {
        self.transactionDelay = transactionDelay
        self.adToken = adToken
    }

    var readWasCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }

    private func markCancelled() {
        lock.lock()
        cancelled = true
        lock.unlock()
    }

    func appTransactionJWS() async -> String? {
        do {
            try await Task.sleep(for: transactionDelay)
        } catch {
            markCancelled()
            return nil
        }
        return "slow-jws"
    }

    func adServicesToken() async -> String? {
        if let adToken { return adToken }
        try? await Task.sleep(for: .seconds(10))
        return nil
    }

    func coarseContext() -> CoarseContext {
        CoarseContext(countryCode: "CH", osMajor: "16.4", deviceClass: "phone", locale: "en-CH")
    }

    func appVersion() -> String { "1.2.3 (42)" }
}
