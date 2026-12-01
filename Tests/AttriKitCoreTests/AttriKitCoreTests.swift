import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest
@_spi(AttriKitLinkToken) @testable import AttriKitCore

@MainActor
final class AttriKitCoreTests: XCTestCase {
    func testCorePrivacyManifestDeclaresLinkedNonTrackingDeviceID() throws {
        let packageRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let data = try Data(contentsOf: packageRoot.appendingPathComponent(
            "Sources/AttriKitCore/Resources/PrivacyInfo.xcprivacy"
        ))
        let plist = try XCTUnwrap(
            PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
        )
        let rows = try XCTUnwrap(plist["NSPrivacyCollectedDataTypes"] as? [[String: Any]])
        let deviceID = try XCTUnwrap(rows.first {
            $0["NSPrivacyCollectedDataType"] as? String == "NSPrivacyCollectedDataTypeDeviceID"
        })

        XCTAssertEqual(plist["NSPrivacyTracking"] as? Bool, false)
        XCTAssertEqual(plist["NSPrivacyTrackingDomains"] as? [String], [])
        XCTAssertEqual(deviceID["NSPrivacyCollectedDataTypeLinked"] as? Bool, true)
        XCTAssertEqual(deviceID["NSPrivacyCollectedDataTypeTracking"] as? Bool, false)
        XCTAssertEqual(Set(deviceID["NSPrivacyCollectedDataTypePurposes"] as? [String] ?? []), [
            "NSPrivacyCollectedDataTypePurposeAppFunctionality",
            "NSPrivacyCollectedDataTypePurposeAnalytics",
            "NSPrivacyCollectedDataTypePurposeDeveloperAdvertising",
        ])
    }

    func testReleaseEndpointShapeRejectsHTTP() throws {
        let packageRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let source = try String(
            contentsOf: packageRoot.appendingPathComponent("Sources/AttriKitCore/CoreRuntime.swift"),
            encoding: .utf8
        )
        let releaseShape = source.replacingOccurrences(
            of: #"(?s)\s*#if DEBUG.*?#endif"#,
            with: "",
            options: .regularExpression
        )

        let expression = try NSRegularExpression(
            pattern: #"(?s)private static func liveEndpoint\(\) -> URL \{.*?^    \}"#,
            options: [.anchorsMatchLines]
        )
        let range = NSRange(releaseShape.startIndex..., in: releaseShape)
        let match = try XCTUnwrap(expression.firstMatch(in: releaseShape, range: range))
        let endpointShape = String(releaseShape[Range(match.range, in: releaseShape)!])

        let expectedReleaseShape = #"""
private static func liveEndpoint() -> URL {
        if let raw = Bundle.main.object(forInfoDictionaryKey: "AttriKitEndpoint") as? String,
           let url = URL(string: raw), url.scheme == "https" {
            return url
        }
        // No valid endpoint: attribution is impossible for this process. Fail loudly — os_log(.fault)
        // plus a DEBUG trap — and then return the reserved .invalid host, so every request fails
        // fast instead of silently reaching a wrong server. The caller still has to survive a URL
        // that never resolves; this path does not throw or abort in a shipping build.
        #if canImport(os)
        os_log(
            .fault,
            "AttriKit: missing or invalid Info.plist 'AttriKitEndpoint' (must be an https URL); attribution is DISABLED for this build."
        )
        #endif
        // Trap in a host app's DEBUG build so a forgotten AttriKitEndpoint is caught before
        // shipping. Skipped under XCTest: the shared facade eagerly builds `.live` without a
        // host Info.plist, and every unit test overrides the runtime via configureForTesting.
        if NSClassFromString("XCTest") == nil {
            assertionFailure("AttriKit: missing or invalid Info.plist 'AttriKitEndpoint' (must be an https URL); attribution is disabled.")
        }
        return URL(string: "https://attrikit-endpoint-not-configured.invalid")
            ?? URL(fileURLWithPath: "/attrikit-endpoint-not-configured")
    }
"""#

        XCTAssertEqual(endpointShape, expectedReleaseShape)

        // The four assertions that used to sit here re-read the snapshot the line above had just
        // compared byte for byte: one `url.scheme`, one `return url`, contains https, no bare http.
        // Every one of them is entailed by that equality and could never fail on its own.
        //
        // What the equality genuinely cannot see is what it STRIPS. `releaseShape` deletes every
        // `#if DEBUG` block, and the block inside liveEndpoint is the only place this SDK ever
        // returns a non-https endpoint -- a debug build of a customer's app runs it. So count the
        // http acceptances against the loopback guards that must accompany them, in the UNSTRIPPED
        // source: a DEBUG escape widened to any host leaves the release shape identical.
        let fullExpression = try NSRegularExpression(
            pattern: #"(?s)private static func liveEndpoint\(\) -> URL \{.*?^    \}"#,
            options: [.anchorsMatchLines]
        )
        let fullRange = NSRange(source.startIndex..., in: source)
        let fullMatch = try XCTUnwrap(fullExpression.firstMatch(in: source, range: fullRange))
        let liveEndpointSource = String(source[Range(fullMatch.range, in: source)!])
        XCTAssertTrue(
            liveEndpointSource.contains("#if DEBUG"),
            "the DEBUG escape was not extracted, so the counts below would be vacuously equal"
        )
        XCTAssertEqual(
            liveEndpointSource.components(separatedBy: #"url.scheme == "http""#).count - 1,
            liveEndpointSource.components(
                separatedBy: #"["127.0.0.1", "localhost"].contains(url.host ?? "")"#
            ).count - 1,
            "every http endpoint liveEndpoint accepts must stay pinned to a loopback host"
        )
    }

    func testDeniedConsentMakesZeroNetworkRequestsViaURLProtocol() async {
        URLProtocolSpy.reset()
        let sessionConfiguration = URLSessionConfiguration.ephemeral
        sessionConfiguration.protocolClasses = [URLProtocolSpy.self]
        let transport = URLSessionTransport(session: URLSession(configuration: sessionConfiguration))
        await AttriKit.configureForTesting(makeTestConfiguration(transport: transport))

        AttriKit.start(apiKey: String(repeating: "k", count: 20), consent: .denied)
        AttriKit.track(try! AttriKitEvent("trial_started"))
        _ = await AttriKit.attribution(timeout: .milliseconds(50))
        try? await Task.sleep(for: .milliseconds(300))

        XCTAssertEqual(URLProtocolSpy.requests, 0)

        // Prove the spy and transport are live, so zero above means the denied path stayed quiet.
        URLProtocolSpy.reset()
        await AttriKit.configureForTesting(makeTestConfiguration(transport: transport))
        AttriKit.start(apiKey: String(repeating: "k", count: 20), consent: .measurementGranted)
        let observedAllowedRequest = await waitUntil { URLProtocolSpy.requests > 0 }
        XCTAssertTrue(observedAllowedRequest)
    }

    func testAcceptExplicitLinkTokenRejectsUnversionedRawToken() async {
        let transport = StubTransport { _, _ in successResult() }
        await AttriKit.configureForTesting(makeTestConfiguration(transport: transport))
        AttriKit.start(apiKey: String(repeating: "k", count: 20), consent: .trackingGranted)
        _ = await AttriKit.attribution(timeout: .milliseconds(50))
        let requestCountBeforeAcceptance = await transport.requests().count

        let result = await AttriKit.acceptExplicitLinkToken(String(repeating: "A", count: 43))
        let requestCountAfterAcceptance = await transport.requests().count

        XCTAssertEqual(result, .invalid)
        XCTAssertEqual(requestCountAfterAcceptance, requestCountBeforeAcceptance)
    }

    func testStartQueuesWorkWithoutWaitingForRuntimeCompletion() async {
        let evidence = GatedEvidence()
        let transport = StubTransport { _, _ in successResult() }
        await AttriKit.configureForTesting(makeTestConfiguration(
            transport: transport,
            evidence: evidence
        ))

        // The runtime parks inside first-open evidence collection. Reaching this assertion proves
        // start returned while its queued operation is still incomplete; no scheduler-sensitive
        // 50 ms wall-clock threshold is involved.
        AttriKit.start(apiKey: String(repeating: "k", count: 20), consent: .measurementGranted)
        let reachedSuspendedWork = await evidence.waitForCalls(1)
        XCTAssertTrue(reachedSuspendedWork, "the queued start never reached its suspended work")
        evidence.release(1)
        _ = await AttriKit.attribution(timeout: .seconds(1))
    }

    func testPreStartEventIsBufferedThenFlushed() async throws {
        let transport = StubTransport { request, _ in
            if request.url?.path.contains("events:batch") == true {
                return successResult(body: #"{"status":"accepted","inserted":1,"duplicates":0}"#)
            }
            return successResult()
        }
        await AttriKit.configureForTesting(makeTestConfiguration(transport: transport))
        AttriKit.track(try AttriKitEvent("trial_started"), properties: ["plan": "annual"])
        AttriKit.start(apiKey: String(repeating: "k", count: 20), consent: .measurementGranted)

        let flushed = await waitUntil {
            await transport.requests().contains { $0.url?.path.contains("events:batch") == true }
        }
        XCTAssertTrue(flushed)
        let request = await transport.requests().first { $0.url?.path.contains("events:batch") == true }
        let body = try gunzipStored(XCTUnwrap(request?.httpBody))
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
        let events = try XCTUnwrap(json["events"] as? [[String: Any]])
        XCTAssertEqual(events.first?["event_name"] as? String, "trial_started")
        XCTAssertEqual((events.first?["properties"] as? [String: Any])?["plan"] as? String, "annual")
    }

    func testAuthFailureDoesNotDeleteQueuedEvents() async throws {
        let storage = SDKStorage(
            defaults: .init(value: UserDefaults(suiteName: "AttriKitAuthRetry.\(UUID())")!),
            keychain: MemoryKeychain(),
            directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        )
        let transport = StubTransport { request, _ in
            if request.url?.path.contains("events:batch") == true {
                return successResult(status: 401, body: #"{"error":"unauthorized"}"#)
            }
            return successResult()
        }
        let runtime = CoreRuntime(configuration: AttriKitTestingConfiguration(
            baseURL: URL(string: "https://unit.test")!,
            transport: transport,
            storage: storage,
            evidence: StubEvidence(transaction: nil, adToken: nil),
            deviceEvidence: { DeviceEvidence(idfa: nil, idfv: nil) },
            now: { Date() }
        ))

        await runtime.start(apiKey: String(repeating: "k", count: 20), consent: .measurementGranted)
        await runtime.track(try AttriKitEvent("trial_started"), properties: [:])
        let attempted = await waitUntil {
            await transport.requests().contains { $0.url?.path.contains("events:batch") == true }
        }
        // The request being recorded is not the 401 being handled: give the runtime the flush's
        // own turn before shutdown, or the queue check runs against an unhandled response.
        try? await Task.sleep(for: .milliseconds(50))
        await runtime.shutdown()

        XCTAssertTrue(attempted)
        let queuedEventNames = try await storage.queuedEvents().map(\.eventName)
        XCTAssertEqual(queuedEventNames, ["trial_started"])
    }

    func testFirstOpenMatchesGoldenContractAndUnavailableTransactionStillSends() async throws {
        let transport = StubTransport { _, _ in successResult() }
        await AttriKit.configureForTesting(makeTestConfiguration(transport: transport, evidence: StubEvidence(transaction: nil, adToken: nil)))
        AttriKit.start(apiKey: String(repeating: "k", count: 20), consent: .measurementGranted)
        _ = await AttriKit.attribution(timeout: .seconds(1))

        let firstOpen = await transport.requests().first { $0.url?.path.hasSuffix("/v1/ingest/first-open") == true }
        XCTAssertNotNil(firstOpen)
        let body = try gunzipStored(XCTUnwrap(firstOpen?.httpBody))
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
        XCTAssertNil(json["app_transaction_jws"])
        XCTAssertEqual(json["schema_version"] as? Int, 1)
        XCTAssertNotNil(json["installation_id"] as? String)
        XCTAssertNotNil(json["install_epoch_id"] as? String)
        XCTAssertEqual(Set(json.keys), [
            "schema_version", "installation_id", "install_epoch_id", "occurred_at", "app_version",
            "coarse_context", "consent", "local_lineage_present", "local_epoch_present", "local_signals_conflict"
        ])
        XCTAssertEqual(firstOpen?.value(forHTTPHeaderField: "Content-Encoding"), "gzip")
        XCTAssertNotNil(firstOpen?.value(forHTTPHeaderField: "Idempotency-Key"))
        XCTAssertTrue(firstOpen?.value(forHTTPHeaderField: "X-AttriKit-Signature")?.hasPrefix("v1=") == true)
    }

    func testFunnelIdentityNormalizesAndHashesOnDevice() {
        let identity = FunnelIdentity(
            email: "  Person@Example.COM\n",
            phone: "+41 (79) 123-45-67"
        )

        XCTAssertEqual(identity.emailHash, "542d240129883c019e106e3b1b2d3f3cb3537c43c425364de8e951d5a3083345")
        XCTAssertEqual(identity.phoneHash, "1a08ef565c13a1e790d8501276243c2c7907e1f6d093cdaec4f23c87e4ea1303")
        // sha256("41791234567"): the same number without the "+".
        XCTAssertEqual(identity.phoneDigitsHash, "641b2674c7b3d41f0c5167c163c845f3d899639ebc622d0d3b4632abeb14e6b0")
    }

    func testPhoneDigitsHashDropsThe00PrefixAndIsNilForAnInvalidNumber() {
        XCTAssertEqual(
            FunnelIdentity(phone: "0041 79 123 45 67").phoneDigitsHash,
            "641b2674c7b3d41f0c5167c163c845f3d899639ebc622d0d3b4632abeb14e6b0"
        )
        for invalid in ["+41 79", "+0041791234567", "41+791234567", "+41 79 CALL ME", ""] {
            let identity = FunnelIdentity(phone: invalid, defaultCountryCode: "CH")
            XCTAssertNil(identity.phoneDigitsHash, invalid)
            XCTAssertNil(identity.phoneHash, invalid)
        }
        // Without a known country code, a local trunk-0 number cannot resolve to E.164.
        let unknownRegion = FunnelIdentity(phone: "079 123 45 67", defaultCountryCode: "ZZ")
        XCTAssertNil(unknownRegion.phoneDigitsHash)
        XCTAssertNil(unknownRegion.phoneHash)
        XCTAssertNil(FunnelIdentity(email: "person@example.com").phoneDigitsHash)
    }

    func testFirstOpenIncludesHashedPIIAndAvailableDeviceIdentifiers() async throws {
        let idfa = UUID(uuidString: "33333333-3333-4333-8333-33333333333a")!
        let idfv = UUID(uuidString: "44444444-4444-4444-8444-44444444444b")!
        let transport = StubTransport { _, _ in successResult() }
        await AttriKit.configureForTesting(makeTestConfiguration(
            transport: transport,
            deviceEvidence: DeviceEvidence(idfa: idfa, idfv: idfv)
        ))

        AttriKit.setFunnelIdentity(email: " Person@Example.COM ", phone: "0041 79 123 45 67")
        AttriKit.start(apiKey: String(repeating: "k", count: 20), consent: .trackingGranted)
        _ = await AttriKit.attribution(timeout: .seconds(1))

        let request = await transport.requests().first {
            $0.url?.path.hasSuffix("/v1/ingest/first-open") == true
        }
        let body = try gunzipStored(XCTUnwrap(request?.httpBody))
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
        let firstParty = try XCTUnwrap(json["web_first_party"] as? [String: String])
        XCTAssertEqual(firstParty["email_hash"], "542d240129883c019e106e3b1b2d3f3cb3537c43c425364de8e951d5a3083345")
        XCTAssertEqual(firstParty["phone_hash"], "1a08ef565c13a1e790d8501276243c2c7907e1f6d093cdaec4f23c87e4ea1303")
        XCTAssertEqual(firstParty["phone_digits_hash"], "641b2674c7b3d41f0c5167c163c845f3d899639ebc622d0d3b4632abeb14e6b0")
        XCTAssertEqual(json["idfa"] as? String, idfa.uuidString.lowercased())
        XCTAssertEqual(json["idfv"] as? String, idfv.uuidString.lowercased())
    }

    func testSubsequentIdentifyIncludesHashedPIIAndDeviceIdentifiers() async throws {
        let idfa = UUID(uuidString: "55555555-5555-4555-8555-555555555555")!
        let idfv = UUID(uuidString: "66666666-6666-4666-8666-666666666666")!
        let transport = StubTransport { request, _ in
            if request.url?.path.hasSuffix("/v1/ingest/identify") == true {
                return successResult(body: #"{"status":"accepted"}"#)
            }
            return successResult()
        }
        await AttriKit.configureForTesting(makeTestConfiguration(
            transport: transport,
            deviceEvidence: DeviceEvidence(idfa: idfa, idfv: idfv)
        ))
        AttriKit.start(apiKey: String(repeating: "k", count: 20), consent: .trackingGranted)
        _ = await AttriKit.attribution(timeout: .seconds(1))

        AttriKit.setFunnelIdentity(email: "person@example.com", phone: "+41791234567")
        let sent = await waitUntil {
            await transport.requests().contains { $0.url?.path.hasSuffix("/v1/ingest/identify") == true }
        }
        XCTAssertTrue(sent)
        let request = await transport.requests().last {
            $0.url?.path.hasSuffix("/v1/ingest/identify") == true
        }
        let body = try gunzipStored(XCTUnwrap(request?.httpBody))
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
        XCTAssertEqual(json["email_hash"] as? String, "542d240129883c019e106e3b1b2d3f3cb3537c43c425364de8e951d5a3083345")
        XCTAssertEqual(json["phone_hash"] as? String, "1a08ef565c13a1e790d8501276243c2c7907e1f6d093cdaec4f23c87e4ea1303")
        XCTAssertEqual(json["phone_digits_hash"] as? String, "641b2674c7b3d41f0c5167c163c845f3d899639ebc622d0d3b4632abeb14e6b0")
        XCTAssertEqual(json["idfa"] as? String, idfa.uuidString.lowercased())
        XCTAssertEqual(json["idfv"] as? String, idfv.uuidString.lowercased())
    }

    func testPreStartUserIDSendsOpaqueRevenueCatJoinAfterFirstOpen() async throws {
        let transport = StubTransport { request, _ in
            if request.url?.path.hasSuffix("/v1/ingest/identify") == true {
                return successResult(body: #"{"status":"accepted"}"#)
            }
            return successResult()
        }
        await AttriKit.configureForTesting(makeTestConfiguration(transport: transport))
        AttriKit.setUserID("customer-user-42")
        AttriKit.start(
            apiKey: String(repeating: "k", count: 20),
            consent: .measurementGranted
        )
        _ = await AttriKit.attribution(timeout: .seconds(1))

        let sent = await waitUntil {
            await transport.requests().contains {
                $0.url?.path.hasSuffix("/v1/ingest/identify") == true
            }
        }
        XCTAssertTrue(sent)
        let request = await transport.requests().last {
            $0.url?.path.hasSuffix("/v1/ingest/identify") == true
        }
        let body = try gunzipStored(XCTUnwrap(request?.httpBody))
        let json = try XCTUnwrap(
            JSONSerialization.jsonObject(with: body) as? [String: Any]
        )
        XCTAssertEqual(json["customer_user_id"] as? String, "customer-user-42")
        // AFTER the first open, as the name says: an identify before it has no install to join.
        let paths = await transport.requests().compactMap { $0.url?.path }
        let firstOpenAt = try XCTUnwrap(paths.firstIndex { $0.hasSuffix("/v1/ingest/first-open") })
        let identifyAt = try XCTUnwrap(paths.firstIndex { $0.hasSuffix("/v1/ingest/identify") })
        XCTAssertLessThan(firstOpenAt, identifyAt, "the identify join must follow the first open")
    }

    /// A relaunch must send the SAME first-open bytes as launch 1. The server hashes the whole
    /// envelope, so rebuilding with `occurredAt: configuration.now()` on every launch made
    /// launch 2 a 409 `idempotency_conflict` (handled as a registration, but needlessly); the
    /// persisted body makes the relaunch the clean `duplicate` it always was. The control is
    /// the clock: it advances one hour between launches, so a rebuild would betray itself in
    /// `occurred_at` even if the byte comparison were fooled.
    func testFirstOpenRelaunchResendsPersistedBodyByteForByte() async throws {
        let suite = UserDefaults(suiteName: "AttriKitTests.\(UUID())")!
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("AttriKitTests-\(UUID())")
        let keychain = MemoryKeychain()
        let clock = TestDateClock()
        let transport = StubTransport { _, _ in successResult() }
        let apiKey = String(repeating: "k", count: 20)

        let first = CoreRuntime(configuration: makeTestConfiguration(
            transport: transport, keychain: keychain, defaults: suite, directory: folder,
            now: { clock.now() }
        ))
        await first.start(apiKey: apiKey, consent: .measurementGranted)
        let sentFirst = await waitUntil {
            await transport.requests().contains { $0.url?.path.hasSuffix("/v1/ingest/first-open") == true }
        }
        await first.shutdown()
        XCTAssertTrue(sentFirst)
        let firstRequests = await transport.requests()
        let body1 = try gunzipStored(XCTUnwrap(
            firstRequests.last { $0.url?.path.hasSuffix("/v1/ingest/first-open") == true }?.httpBody
        ))

        clock.advance(by: 3_600)

        // Relaunch: a NEW runtime over the SAME storage. This is the shape the 360 audit's P0
        // regression came from — relaunch producing a conflict instead of a duplicate.
        let second = CoreRuntime(configuration: makeTestConfiguration(
            transport: transport, keychain: keychain, defaults: suite, directory: folder,
            now: { clock.now() }
        ))
        await second.start(apiKey: apiKey, consent: .measurementGranted)
        let sentSecond = await waitUntil {
            await transport.requests().filter { $0.url?.path.hasSuffix("/v1/ingest/first-open") == true }.count >= 2
        }
        await second.shutdown()
        XCTAssertTrue(sentSecond)
        let allRequests = await transport.requests()
        let body2 = try gunzipStored(XCTUnwrap(
            allRequests.last { $0.url?.path.hasSuffix("/v1/ingest/first-open") == true }?.httpBody
        ))

        XCTAssertEqual(body2, body1, "the relaunch rebuilt the envelope instead of resending the persisted body")
        // Non-vacuity: the relaunched body carries launch 1's occurred_at, NOT the advanced
        // clock's — without persistence it would carry the advanced one.
        let json2 = try XCTUnwrap(JSONSerialization.jsonObject(with: body2) as? [String: Any])
        let json1 = try XCTUnwrap(JSONSerialization.jsonObject(with: body1) as? [String: Any])
        XCTAssertEqual(json2["occurred_at"] as? String, json1["occurred_at"] as? String)
    }

    /// A persisted first-open without IDFA is still consent-bound. Replaying its bytes after a
    /// tracking downgrade would report tracking_granted and could replay other tracking evidence.
    func testFirstOpenRelaunchEvictsBodyProducedUnderDifferentConsentWithoutIDFA() async throws {
        let suite = UserDefaults(suiteName: "AttriKitTests.\(UUID())")!
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("AttriKitTests-\(UUID())")
        let keychain = MemoryKeychain()
        let firstTransport = StubTransport { request, _ in
            if request.url?.path.hasSuffix("/v1/ingest/first-open") == true {
                return successResult(status: 503, body: #"{"error":"offline"}"#)
            }
            return successResult()
        }
        let firstStorage = SDKStorage(
            defaults: .init(value: suite),
            keychain: keychain,
            directory: folder
        )
        let first = CoreRuntime(configuration: makeTestConfiguration(
            transport: firstTransport,
            keychain: keychain,
            defaults: suite,
            directory: folder,
            deviceEvidence: DeviceEvidence(idfa: nil, idfv: nil)
        ))

        await first.start(apiKey: String(repeating: "k", count: 20), consent: .trackingGranted)
        let firstSent = await waitUntil {
            await firstTransport.requests().contains {
                $0.url?.path.hasSuffix("/v1/ingest/first-open") == true
            }
        }
        XCTAssertTrue(firstSent)
        await first.shutdown()
        try await firstStorage.setRetryState(nil)

        let firstRequests = await firstTransport.requests()
        let firstBody = try gunzipStored(XCTUnwrap(
            firstRequests.last { $0.url?.path.hasSuffix("/v1/ingest/first-open") == true }?.httpBody
        ))
        let firstJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: firstBody) as? [String: Any])
        XCTAssertNil(firstJSON["idfa"], "precondition: the stale body must not rely on the IDFA invalidation rule")

        let secondTransport = StubTransport { _, _ in successResult() }
        let second = CoreRuntime(configuration: makeTestConfiguration(
            transport: secondTransport,
            keychain: keychain,
            defaults: suite,
            directory: folder,
            deviceEvidence: DeviceEvidence(idfa: nil, idfv: nil)
        ))
        await second.start(apiKey: String(repeating: "k", count: 20), consent: .measurementGranted)
        let secondSent = await waitUntil {
            await secondTransport.requests().contains {
                $0.url?.path.hasSuffix("/v1/ingest/first-open") == true
            }
        }
        XCTAssertTrue(secondSent)
        await second.shutdown()

        let secondRequests = await secondTransport.requests()
        let secondBody = try gunzipStored(XCTUnwrap(
            secondRequests.last { $0.url?.path.hasSuffix("/v1/ingest/first-open") == true }?.httpBody
        ))
        let secondJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: secondBody) as? [String: Any])
        let consent = try XCTUnwrap(secondJSON["consent"] as? [String: Any])
        XCTAssertEqual(
            consent["state"] as? String,
            AttriKitConsent.measurementGranted.rawValue,
            "a relaunch replayed the consent state that the user had downgraded"
        )
        XCTAssertNotEqual(secondBody, firstBody, "a consent mismatch must evict the stored bytes")
    }

    /// A consent flip can leave TWO first-open attempts alive: cancellation is cooperative and
    /// submitFirstOpen checks nothing. Measured without the re-read (adversarial review,
    /// 5bd2620): A persists+ sends bodyA (200), B wakes later, persists bodyB over it, and every
    /// relaunch resends bodyB — which the server has never seen — a 409 forever. The re-read
    /// before persist collapses the race into the duplicate it should have been. This test
    /// produces the exact race deterministically and emulates the server (sha256 of the body,
    /// 409 on same idempotency key with a different hash).
    func testFirstOpenConcurrentAttemptsCollapseToTheAcceptedBody() async throws {
        let evidence = GatedEvidence()
        let clock = TestDateClock()
        let server = FirstOpenServer()
        let transport = StubTransport { request, _ in
            guard request.url?.path.hasSuffix("/v1/ingest/first-open") == true,
                  let body = request.httpBody,
                  let key = request.value(forHTTPHeaderField: "Idempotency-Key") else {
                return successResult()
            }
            let decompressed = (try? gunzipStored(body)) ?? body
            return await server.register(idempotencyKey: key, body: decompressed)
        }
        let runtime = CoreRuntime(configuration: makeTestConfiguration(
            transport: transport, evidence: evidence, now: { clock.now() }
        ))
        let apiKey = String(repeating: "k", count: 20)

        // Attempt A suspends on its evidence wait.
        await runtime.start(apiKey: apiKey, consent: .measurementGranted)
        let aWaiting = await evidence.waitForCalls(1)
        XCTAssertTrue(aWaiting)

        // A consent flip re-enters beginMeasurement and spawns attempt B, which ALSO finds no
        // persisted body yet and suspends. A is cancelled, but cancellation is cooperative and
        // nothing in submitFirstOpen observes it.
        await runtime.setConsent(.unknown)
        await runtime.setConsent(.measurementGranted)
        let bWaiting = await evidence.waitForCalls(2)
        XCTAssertTrue(bWaiting)

        // A wins: persists its body and sends it. The server has it now.
        evidence.release(1)
        let firstSent = await waitUntil {
            await transport.requests().contains { $0.url?.path.hasSuffix("/v1/ingest/first-open") == true }
        }
        XCTAssertTrue(firstSent)

        clock.advance(by: 3_600)

        // B wakes an hour later. Without the re-read it builds at the new clock, persists bodyB
        // over bodyA and 409s — and every relaunch would 409 forever. With it, B adopts the
        // body the server accepted and the duplicate succeeds.
        evidence.release(2)
        let secondSent = await waitUntil {
            await transport.requests().filter { $0.url?.path.hasSuffix("/v1/ingest/first-open") == true }.count >= 2
        }
        await runtime.shutdown()
        XCTAssertTrue(secondSent)

        let statuses = await server.statuses()
        XCTAssertEqual(statuses, [200, 200],
                       "the superseded attempt corrupted the accepted body instead of adopting it")
        let allRequests = await transport.requests()
        let bodies = allRequests
            .filter { $0.url?.path.hasSuffix("/v1/ingest/first-open") == true }
            .compactMap(\.httpBody)
        guard bodies.count == 2 else { return XCTFail("Expected 2 first-open requests, got \(bodies.count)") }
        XCTAssertEqual(bodies[0], bodies[1],
                       "the two attempts sent different bytes for the same epoch — the relaunch would 409 forever")
    }

    /// The persisted body is scoped to its epoch: after a wipe (which rotates the epoch), the
    /// next first-open must be freshly built — replaying the old epoch's body would submit
    /// evidence for an install the server considers deleted.
    func testFirstOpenBodyIsNotReplayedAcrossAnEpochRotation() async throws {
        let suite = UserDefaults(suiteName: "AttriKitTests.\(UUID())")!
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("AttriKitTests-\(UUID())")
        let keychain = MemoryKeychain()
        let storage = SDKStorage(defaults: .init(value: suite), keychain: keychain, directory: folder)

        // Simulate a persisted body from a PREVIOUS epoch by hand: the storage layer is the
        // contract being tested here, and a hand-seeded body with the wrong epoch must be
        // discarded on read, never replayed.
        let staleBody = Data(#"{"stale":true}"#.utf8)
        let storedEpoch = UUID()
        try await storage.setFirstOpenBody(
            staleBody,
            installEpochID: storedEpoch,
            consent: .measurementGranted
        )
        // A read under the epoch it was NOT stored for must not replay it...
        let replayed = await storage.firstOpenBody(
            installEpochID: UUID(),
            consent: .measurementGranted
        )
        XCTAssertNil(replayed, "a body persisted under a different epoch was returned for replay")

        // ...and it must be GONE, not merely mismatched. The re-read is under the epoch the body
        // was ACTUALLY stored for, which is the only read that can tell the two apart: reading
        // under a third fresh UUID — as this case used to — returns nil for the mismatch alone, so
        // deleting `removeObject` from the guard's else branch left the whole suite green. A body
        // that survives a mismatched read is replayed the moment the epoch comes back around, which
        // for the consent-mismatch arm is simply the user restoring the consent it was built under.
        let reread = await storage.firstOpenBody(
            installEpochID: storedEpoch,
            consent: .measurementGranted
        )
        XCTAssertNil(reread, "the mismatched read did not evict the stored body, so it can be replayed")
    }

    /// The consent half of the same guard, which the epoch case cannot reach: a body built under one
    /// consent and read under another is evicted too, so restoring the original consent does not
    /// resurrect it. Both arms share one `removeObject`, and both are now measured.
    func testFirstOpenBodyIsEvictedOnAConsentMismatchNotJustRefused() async throws {
        let suite = UserDefaults(suiteName: "AttriKitTests.\(UUID())")!
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("AttriKitTests-\(UUID())")
        let storage = SDKStorage(defaults: .init(value: suite), keychain: MemoryKeychain(), directory: folder)
        let epoch = UUID()

        try await storage.setFirstOpenBody(
            Data(#"{"built-under":"tracking"}"#.utf8),
            installEpochID: epoch,
            consent: .trackingGranted
        )
        let mismatched = await storage.firstOpenBody(installEpochID: epoch, consent: .measurementGranted)
        XCTAssertNil(mismatched, "a body built under tracking consent was replayed under measurement consent")
        let restored = await storage.firstOpenBody(installEpochID: epoch, consent: .trackingGranted)
        XCTAssertNil(
            restored,
            "the consent mismatch refused the body without evicting it, so restoring the original consent replays it"
        )
    }

    func testFirstOpenDoesNotAwaitSuspendedEvidencePastDeadline() async {
        let evidence = SuspendedEvidence()
        let transport = StubTransport { _, _ in successResult() }
        let runtime = CoreRuntime(configuration: makeTestConfiguration(
            transport: transport,
            evidence: evidence,
            appTransactionBound: .seconds(1)
        ))
        let start = ContinuousClock().now

        await runtime.start(apiKey: String(repeating: "k", count: 20), consent: .measurementGranted)
        let sent = await waitUntil(timeout: .seconds(3)) {
            await transport.requests().contains { $0.url?.path.hasSuffix("/v1/ingest/first-open") == true }
        }
        let elapsed = start.duration(to: ContinuousClock().now)
        evidence.release()
        await runtime.shutdown()

        XCTAssertTrue(sent)
        XCTAssertLessThan(elapsed, .seconds(3))
    }

    func testDeterministicFirstOpenEnvelopeEqualsGoldenJSON() throws {
        let date = ISO8601DateFormatter().date(from: "2026-07-14T10:00:00Z")!
        let envelope = FirstOpenEnvelope(
            installationID: UUID(uuidString: "11111111-1111-4111-8111-111111111111")!,
            installEpochID: UUID(uuidString: "22222222-2222-4222-8222-222222222222")!,
            occurredAt: date,
            appVersion: "1.2.3 (42)",
            coarseContext: CoarseContext(countryCode: "CH", osMajor: "16.4", deviceClass: "phone", locale: "en-CH"),
            consent: ConsentPayload(state: .measurementGranted, policyVersion: 1),
            appTransactionJWS: "verified-jws-value",
            asaToken: "asa-token-value",
            exactTokenReference: ExactTokenReference(
                token: "ak1_0123456789012345678901234567890123456789012",
                kind: "owned_deferred",
                clipboardOptIn: nil
            ),
            webFirstParty: nil,
            idfa: nil,
            idfv: nil,
            localLineagePresent: true,
            localEpochPresent: false
        )
        let goldenURL = try XCTUnwrap(Bundle.module.url(forResource: "first-open", withExtension: "json", subdirectory: "Fixtures"))
        XCTAssertEqual(try attriKitJSONEncoder().encode(envelope), try Data(contentsOf: goldenURL))
    }

    func testAttributionSuspendsUntilResolvedThenCaches() async {
        let transport = StubTransport { request, count in
            if request.httpMethod == "GET", count >= 3 {
                return successResult(body: #"{"method":"deterministic","network":"apple_ads","campaign_id":"c1","finality":"provisional","policy_version":1,"version":1}"#, headers: ["etag": "\"v1\""])
            }
            return successResult(status: 202, body: #"{"receipt_id":"r","status":"pending","retry_after_ms":10}"#)
        }
        await AttriKit.configureForTesting(makeTestConfiguration(transport: transport))
        AttriKit.start(apiKey: String(repeating: "k", count: 20), consent: .measurementGranted)
        let result = await AttriKit.attribution(timeout: .seconds(2))
        guard case .attributed(let attribution) = result else { return XCTFail("Expected attributed, got \(result)") }
        XCTAssertEqual(attribution.campaignID, "c1")
        let requestCount = await transport.requests().count
        let cached = await AttriKit.attribution(timeout: .zero)
        XCTAssertEqual(cached, result)
        let cachedRequestCount = await transport.requests().count
        XCTAssertEqual(cachedRequestCount, requestCount)
    }

    func testAttributionPendingResponseWithETagDoesNotStallSubsequentPollOn304() async {
        let getCounter = TestPollCounter()
        let transport = StubTransport { request, _ in
            guard request.httpMethod == "GET" else {
                return successResult(status: 202, body: #"{"receipt_id":"r","status":"pending","retry_after_ms":10}"#)
            }
            if request.value(forHTTPHeaderField: "If-None-Match") != nil {
                return successResult(status: 304, body: "")
            }
            if getCounter.next() == 1 {
                return successResult(
                    status: 202,
                    body: #"{"receipt_id":"r","status":"pending","retry_after_ms":10}"#,
                    headers: ["etag": "\"pending-v1\""]
                )
            }
            return successResult(
                body: #"{"method":"deterministic","network":"apple_ads","campaign_id":"c_etag_pending","finality":"provisional","policy_version":1,"version":1}"#,
                headers: ["etag": "\"v1\""]
            )
        }
        await AttriKit.configureForTesting(makeTestConfiguration(transport: transport))
        AttriKit.start(apiKey: String(repeating: "k", count: 20), consent: .measurementGranted)
        let result = await AttriKit.attribution(timeout: .seconds(2))
        guard case .attributed(let attribution) = result else {
            return XCTFail("Expected attributed result, but got \(result)")
        }
        XCTAssertEqual(attribution.campaignID, "c_etag_pending")
    }

    /// When consent revocation and re-grant rotates the install epoch, any retained attribution
    /// validator from the previous epoch must be cleared. If kept, the new epoch's first poll sends
    /// `If-None-Match: "v1"`. If the new epoch's attribution record is also version 1, the server
    /// returns 304 Not Modified which is ignored, leaving `attributionCache` nil and timing out.
    func testConsentRevocationAndRegrantClearsAttributionETagSoNewEpochDoesNotStallOn304() async {
        final class ServerState: @unchecked Sendable {
            private let lock = NSLock()
            private var firstEpochPath: String?

            func handle(request: URLRequest) -> HTTPResult {
                lock.lock()
                defer { lock.unlock() }

                guard request.httpMethod == "GET" else {
                    return successResult(status: 202, body: #"{"receipt_id":"r","status":"pending","retry_after_ms":10}"#)
                }
                let path = request.url?.path ?? ""
                if firstEpochPath == nil {
                    firstEpochPath = path
                }
                if path == firstEpochPath {
                    return successResult(
                        body: #"{"method":"deterministic","network":"apple_ads","campaign_id":"c1","finality":"provisional","policy_version":1,"version":1}"#,
                        headers: ["etag": "\"v1\""]
                    )
                }
                // Next epoch poll:
                if request.value(forHTTPHeaderField: "If-None-Match") != nil {
                    return successResult(status: 304, body: "")
                }
                return successResult(
                    body: #"{"method":"deterministic","network":"apple_ads","campaign_id":"c2","finality":"provisional","policy_version":1,"version":1}"#,
                    headers: ["etag": "\"v1\""]
                )
            }
        }

        let server = ServerState()
        let transport = StubTransport { request, _ in
            server.handle(request: request)
        }

        await AttriKit.configureForTesting(makeTestConfiguration(transport: transport))
        AttriKit.start(apiKey: String(repeating: "k", count: 20), consent: .measurementGranted)

        let firstResult = await AttriKit.attribution(timeout: .seconds(2))
        guard case .attributed(let attribution1) = firstResult else {
            return XCTFail("Expected first epoch attributed result, but got \(firstResult)")
        }
        XCTAssertEqual(attribution1.campaignID, "c1")

        AttriKit.setConsent(.revoked)
        AttriKit.setConsent(.measurementGranted)

        let secondResult = await AttriKit.attribution(timeout: .seconds(2))
        guard case .attributed(let attribution2) = secondResult else {
            return XCTFail("Expected second epoch attributed result, but got \(secondResult)")
        }
        XCTAssertEqual(attribution2.campaignID, "c2")
    }

    func testOmittingQueueBoundReproducesLegacyBehaviorIncludingZeroTimeout() async {
        let transport = StubTransport { request, count in
            if request.httpMethod == "GET", count >= 2 {
                return successResult(body: #"{"method":"deterministic","network":"apple_ads","campaign_id":"c_legacy","finality":"provisional","policy_version":1,"version":1}"#, headers: ["etag": "\"v1\""])
            }
            return successResult(status: 202, body: #"{"receipt_id":"r","status":"pending","retry_after_ms":10}"#)
        }
        await AttriKit.configureForTesting(makeTestConfiguration(transport: transport))
        AttriKit.start(apiKey: String(repeating: "k", count: 20), consent: .measurementGranted)
        let resolved = await AttriKit.attribution(timeout: .seconds(2))
        guard case .attributed(let attribution) = resolved else { return XCTFail("Expected attributed, got \(resolved)") }
        XCTAssertEqual(attribution.campaignID, "c_legacy")

        // Enqueue a delayed background operation. Omitting the queue bound must drain the queue
        // first, then evaluate the operation and return the cached attribution for timeout: .zero.
        let flag = TestFlag()
        AttriKit.enqueueForTesting { _ in
            try? await Task.sleep(for: .milliseconds(30))
            flag.set()
        }
        let cached = await AttriKit.attribution(timeout: .zero)
        XCTAssertTrue(flag.isSet, "omitting queue bound must drain enqueued operations before evaluating")
        XCTAssertEqual(cached, resolved)

        // Placement parameters must also succeed with timeout: .zero when the queue bound is omitted.
        AttriKit.enqueueForTesting { _ in
            try? await Task.sleep(for: .milliseconds(30))
        }
        let params = await AttriKit.placementParameters(timeout: .zero)
        XCTAssertFalse(params.isEmpty)
        XCTAssertEqual(params["attrkit_campaign_id"], "c_legacy")

        // Explicit nil must behave identically to omitting the argument.
        let explicitNilFlag = TestFlag()
        AttriKit.enqueueForTesting { _ in
            try? await Task.sleep(for: .milliseconds(30))
            explicitNilFlag.set()
        }
        let explicitNil = await AttriKit.attribution(timeout: .zero, queueTimeout: nil)
        XCTAssertTrue(explicitNilFlag.isSet, "explicit nil queueTimeout must drain enqueued operations before evaluating")
        XCTAssertEqual(explicitNil, resolved)
    }

    // The same contract as the `flag.isSet` assertion inside
    // testAttributionSuspendsUntilResolvedThenCaches, isolated. There, a mutant that removes the
    // drain reddens the ENCLOSING guard ("Expected attributed, got notStarted") before the drain
    // assertion is ever reached, so that case cannot show a mutant reddening exactly this claim.
    // Here nothing but the drain is asserted, so a mutant that skips it can fail nothing else.
    func testOmittingTheQueueBoundDrainsEnqueuedWorkBeforeEvaluating() async {
        let transport = StubTransport { _, _ in
            successResult(status: 202, body: #"{"receipt_id":"r","status":"pending","retry_after_ms":10}"#)
        }
        await AttriKit.configureForTesting(makeTestConfiguration(transport: transport))
        AttriKit.start(apiKey: String(repeating: "k", count: 20), consent: .measurementGranted)

        let flag = TestFlag()
        AttriKit.enqueueForTesting { _ in
            try? await Task.sleep(for: .milliseconds(30))
            flag.set()
        }

        _ = await AttriKit.attribution(timeout: .zero)
        XCTAssertTrue(flag.isSet, "omitting the queue bound must drain enqueued operations before evaluating")
    }

    func testQueueBoundBoundsSlowQueueDrain() async {
        let transport = StubTransport { _, _ in
            successResult(status: 202, body: #"{"receipt_id":"r","status":"pending","retry_after_ms":10}"#)
        }
        await AttriKit.configureForTesting(makeTestConfiguration(transport: transport))
        AttriKit.start(apiKey: String(repeating: "k", count: 20), consent: .measurementGranted)

        // Enqueue a slow operation onto the facade queue using a gate.
        let gate = TestQueueGate()
        AttriKit.enqueueForTesting { _ in
            await gate.enter()
        }
        await gate.waitStarted()

        let clock = ContinuousClock()

        // 1. attribution(timeout:queueTimeout:) times out waiting for the queue and returns .timedOut.
        let startAttr = clock.now
        let attrResult = await AttriKit.attribution(timeout: .seconds(2), queueTimeout: .milliseconds(40))
        let attrElapsed = clock.now - startAttr

        XCTAssertEqual(attrResult, .timedOut)
        XCTAssertLessThan(attrElapsed, .milliseconds(400), "attribution must not block for the slow queue drain")

        // 2. placementParameters(timeout:queueTimeout:) returns empty dictionary within the bound.
        let startParams = clock.now
        let paramsResult = await AttriKit.placementParameters(timeout: .seconds(2), queueTimeout: .milliseconds(40))
        let paramsElapsed = clock.now - startParams

        XCTAssertEqual(paramsResult, [:])
        XCTAssertLessThan(paramsElapsed, .milliseconds(400), "placementParameters must not block for the slow queue drain")

        // 3. queueBound alias behaves identically.
        let startAlias = clock.now
        let aliasResult = await AttriKit.attribution(timeout: .seconds(2), queueBound: .milliseconds(40))
        let aliasElapsed = clock.now - startAlias

        XCTAssertEqual(aliasResult, .timedOut)
        XCTAssertLessThan(aliasElapsed, .milliseconds(400), "queueBound alias must not block for the slow queue drain")

        gate.release()
    }

    func testQueueBoundSucceedsWhenQueueDrainsWithinBound() async {
        let transport = StubTransport { request, count in
            if request.httpMethod == "GET", count >= 2 {
                return successResult(body: #"{"method":"deterministic","network":"apple_ads","campaign_id":"c_fast","finality":"provisional","policy_version":1,"version":1}"#, headers: ["etag": "\"v1\""])
            }
            return successResult(status: 202, body: #"{"receipt_id":"r","status":"pending","retry_after_ms":10}"#)
        }
        await AttriKit.configureForTesting(makeTestConfiguration(transport: transport))
        AttriKit.start(apiKey: String(repeating: "k", count: 20), consent: .measurementGranted)
        let resolved = await AttriKit.attribution(timeout: .seconds(2))
        guard case .attributed(let attribution) = resolved else { return XCTFail("Expected attributed, got \(resolved)") }
        XCTAssertEqual(attribution.campaignID, "c_fast")

        // Enqueue a fast 10ms operation; bound is 400ms. The queue drain finishes within bound.
        AttriKit.enqueueForTesting { _ in
            try? await Task.sleep(for: .milliseconds(10))
        }
        let cached = await AttriKit.attribution(timeout: .zero, queueTimeout: .milliseconds(400))
        XCTAssertEqual(cached, resolved)
    }

    func testQueueDrainCancellationReturnsBeforeQueueRelease() async {
        let transport = StubTransport { _, _ in
            successResult(status: 202, body: #"{"receipt_id":"r","status":"pending","retry_after_ms":10}"#)
        }
        await AttriKit.configureForTesting(makeTestConfiguration(transport: transport))

        let gate = TestQueueGate()
        let queueReleased = TestFlag()
        AttriKit.enqueueForTesting { _ in
            await gate.enter()
            queueReleased.set()
        }
        await gate.waitStarted()

        let callerTask = Task {
            await AttriKit.attribution(timeout: .seconds(5), queueTimeout: .seconds(5))
        }

        let registered = await waitUntil {
            AttriKit.registeredWaitersCountForTesting() == 1
        }
        XCTAssertTrue(registered, "waiter must be registered")

        let initialTimeouts = AttriKit.resolveTimeoutCountForTesting()
        XCTAssertEqual(initialTimeouts, 0, "fresh configuration must have 0 timeouts")

        let cancellationClock = ContinuousClock()
        let cancelledAt = cancellationClock.now
        callerTask.cancel()
        let result = await callerTask.value
        XCTAssertLessThan(cancelledAt.duration(to: cancellationClock.now), .seconds(1),
                          "cancellation must finish before the five-second queue timeout")

        XCTAssertEqual(result, .failed)
        XCTAssertFalse(queueReleased.isSet, "cancellation must return before queue is released")
        try? await Task.sleep(for: .seconds(5) + .milliseconds(100))
        XCTAssertEqual(AttriKit.resolveTimeoutCountForTesting(), initialTimeouts, "cancelled timer task must not invoke resolveTimeout")

        gate.release()
    }

    func testRepeatedTimeoutsAndCancelsLeaveZeroRegisteredWaitersWhileBlocked() async {
        let transport = StubTransport { _, _ in
            successResult(status: 202, body: #"{"receipt_id":"r","status":"pending","retry_after_ms":10}"#)
        }
        await AttriKit.configureForTesting(makeTestConfiguration(transport: transport))

        let gate = TestQueueGate()
        AttriKit.enqueueForTesting { _ in
            await gate.enter()
        }
        await gate.waitStarted()

        // Repeated timeouts while queue is blocked
        for _ in 0..<3 {
            let result = await AttriKit.attribution(timeout: .seconds(2), queueTimeout: .milliseconds(20))
            XCTAssertEqual(result, .timedOut)
        }

        // Repeated cancels while queue is blocked
        for _ in 0..<3 {
            let callerTask = Task {
                await AttriKit.attribution(timeout: .seconds(5), queueTimeout: .seconds(5))
            }
            let registered = await waitUntil {
                AttriKit.registeredWaitersCountForTesting() == 1
            }
            XCTAssertTrue(registered)
            callerTask.cancel()
            let result = await callerTask.value
            XCTAssertEqual(result, .failed)
        }

        // Narrow test seam assertion while still blocked:
        XCTAssertEqual(
            AttriKit.registeredWaitersCountForTesting(),
            0,
            "repeated timeouts and cancels must leave 0 registered waiters while queue is blocked"
        )

        gate.release()
    }

    func testQueueDrainCancellationBeforeRegistrationReturnsFailedWhileQueueHeld() async {
        let transport = StubTransport { _, _ in
            successResult(status: 202, body: #"{"receipt_id":"r","status":"pending","retry_after_ms":10}"#)
        }
        await AttriKit.configureForTesting(makeTestConfiguration(transport: transport))

        let gate = TestQueueGate()
        let queueReleased = TestFlag()
        AttriKit.enqueueForTesting { _ in
            await gate.enter()
            queueReleased.set()
        }
        await gate.waitStarted()

        // 1. attribution(timeout:queueTimeout:) cancelled before registration
        let clock = ContinuousClock()
        let startAttr = clock.now
        let taskAttr = Task { () -> AttributionResult in
            withUnsafeCurrentTask { $0?.cancel() }
            return await AttriKit.attribution(timeout: .seconds(5), queueTimeout: .seconds(5))
        }
        let resultAttr = await taskAttr.value
        let elapsedAttr = clock.now - startAttr
        XCTAssertEqual(resultAttr, .failed, "cancellation before registration must return .failed")
        XCTAssertLessThan(elapsedAttr, .seconds(1), "must return in less than one second for five-second budget")
        XCTAssertEqual(AttriKit.registeredWaitersCountForTesting(), 0, "waiter must not be registered")
        XCTAssertFalse(queueReleased.isSet, "queue must still be held")

        // 2. attribution(timeout:queueBound:) alias cancelled before registration
        let startAlias = clock.now
        let taskAlias = Task { () -> AttributionResult in
            withUnsafeCurrentTask { $0?.cancel() }
            return await AttriKit.attribution(timeout: .seconds(5), queueBound: .seconds(5))
        }
        let resultAlias = await taskAlias.value
        let elapsedAlias = clock.now - startAlias
        XCTAssertEqual(resultAlias, .failed, "queueBound alias cancellation before registration must return .failed")
        XCTAssertLessThan(elapsedAlias, .seconds(1), "must return in less than one second for five-second budget")
        XCTAssertEqual(AttriKit.registeredWaitersCountForTesting(), 0, "waiter must not be registered")
        XCTAssertFalse(queueReleased.isSet, "queue must still be held")

        // 3. placementParameters(timeout:queueTimeout:) cancelled before registration
        let startParams = clock.now
        let taskParams = Task { () -> [String: String] in
            withUnsafeCurrentTask { $0?.cancel() }
            return await AttriKit.placementParameters(timeout: .seconds(5), queueTimeout: .seconds(5))
        }
        let resultParams = await taskParams.value
        let elapsedParams = clock.now - startParams
        XCTAssertTrue(resultParams.isEmpty, "placement parameters must be empty when cancelled before registration")
        XCTAssertLessThan(elapsedParams, .seconds(1), "must return in less than one second for five-second budget")
        XCTAssertEqual(AttriKit.registeredWaitersCountForTesting(), 0, "waiter must not be registered")
        XCTAssertFalse(queueReleased.isSet, "queue must still be held")

        // 4. placementParameters(timeout:queueBound:) alias cancelled before registration
        let startAliasParams = clock.now
        let taskAliasParams = Task { () -> [String: String] in
            withUnsafeCurrentTask { $0?.cancel() }
            return await AttriKit.placementParameters(timeout: .seconds(5), queueBound: .seconds(5))
        }
        let resultAliasParams = await taskAliasParams.value
        let elapsedAliasParams = clock.now - startAliasParams
        XCTAssertTrue(resultAliasParams.isEmpty, "alias placement parameters must be empty when cancelled before registration")
        XCTAssertLessThan(elapsedAliasParams, .seconds(1), "must return in less than one second for five-second budget")
        XCTAssertEqual(AttriKit.registeredWaitersCountForTesting(), 0, "waiter must not be registered")
        XCTAssertFalse(queueReleased.isSet, "queue must still be held")

        gate.release()
    }

    func testBoundedDrainCancelledBeforeCallOnAlreadyDrainedQueueReturnsFailedWithZeroWaiters() async {
        let transport = StubTransport { request, _ in
            if request.httpMethod == "GET" {
                return successResult(body: #"{"method":"deterministic","network":"apple_ads","campaign_id":"c_drained_cancel","finality":"provisional","policy_version":1,"version":1}"#, headers: ["etag": "\"v1\""])
            }
            return successResult(status: 202, body: #"{"receipt_id":"r","status":"pending","retry_after_ms":10}"#)
        }
        await AttriKit.configureForTesting(makeTestConfiguration(transport: transport))
        AttriKit.start(apiKey: String(repeating: "k", count: 20), consent: .measurementGranted)

        // Ensure queue is drained and attribution would succeed if not cancelled
        let resolved = await AttriKit.attribution(timeout: .seconds(2))
        guard case .attributed = resolved else {
            return XCTFail("Expected attribution to succeed")
        }

        // Queue is drained: completedGeneration >= enqueueGeneration
        let clock = ContinuousClock()
        let start = clock.now
        let task = Task { () -> AttributionResult in
            withUnsafeCurrentTask { $0?.cancel() }
            return await AttriKit.attribution(timeout: .seconds(5), queueTimeout: .seconds(5))
        }
        let result = await task.value
        let elapsed = clock.now - start

        XCTAssertEqual(result, .failed, "cancelled call on drained queue must return .failed")
        XCTAssertEqual(AttriKit.registeredWaitersCountForTesting(), 0, "waiter must not be registered")
        XCTAssertLessThan(elapsed, .milliseconds(500), "must return immediately without wait")
    }

    func testHeldQueueCancellationWinsOverZeroQueueTimeout() async {
        let transport = StubTransport { _, _ in
            successResult(status: 202, body: #"{"receipt_id":"r","status":"pending","retry_after_ms":10}"#)
        }
        await AttriKit.configureForTesting(makeTestConfiguration(transport: transport))

        let gate = TestQueueGate()
        let queueReleased = TestFlag()
        AttriKit.enqueueForTesting { _ in
            await gate.enter()
            queueReleased.set()
        }
        await gate.waitStarted()

        // 1. attribution(timeout:queueTimeout: .zero) cancelled before call
        let clock = ContinuousClock()
        let startTimeout = clock.now
        let taskTimeout = Task { () -> AttributionResult in
            withUnsafeCurrentTask { $0?.cancel() }
            return await AttriKit.attribution(timeout: .seconds(5), queueTimeout: .zero)
        }
        let resultTimeout = await taskTimeout.value
        let elapsedTimeout = clock.now - startTimeout
        XCTAssertEqual(resultTimeout, .failed, "pre-cancelled call with queueTimeout .zero must return .failed")
        XCTAssertEqual(AttriKit.registeredWaitersCountForTesting(), 0, "waiter must not be registered")
        XCTAssertLessThan(elapsedTimeout, .milliseconds(500), "must return immediately without wait")
        XCTAssertFalse(queueReleased.isSet, "queue must still be held")

        // 2. attribution(timeout:queueBound: .zero) alias cancelled before call
        let startBound = clock.now
        let taskBound = Task { () -> AttributionResult in
            withUnsafeCurrentTask { $0?.cancel() }
            return await AttriKit.attribution(timeout: .seconds(5), queueBound: .zero)
        }
        let resultBound = await taskBound.value
        let elapsedBound = clock.now - startBound
        XCTAssertEqual(resultBound, .failed, "pre-cancelled call with queueBound .zero alias must return .failed")
        XCTAssertEqual(AttriKit.registeredWaitersCountForTesting(), 0, "waiter must not be registered")
        XCTAssertLessThan(elapsedBound, .milliseconds(500), "must return immediately without wait")
        XCTAssertFalse(queueReleased.isSet, "queue must still be held")

        gate.release()
    }

    func testQueueDrainCancellationAndTimeoutForAliasAndPlacement() async {
        let transport = StubTransport { _, _ in
            successResult(status: 202, body: #"{"receipt_id":"r","status":"pending","retry_after_ms":10}"#)
        }
        await AttriKit.configureForTesting(makeTestConfiguration(transport: transport))

        let gate = TestQueueGate()
        let queueReleased = TestFlag()
        AttriKit.enqueueForTesting { _ in
            await gate.enter()
            queueReleased.set()
        }
        await gate.waitStarted()

        // 1. attribution(timeout:queueBound:) cancelled while registered
        let callerTaskAlias = Task {
            await AttriKit.attribution(timeout: .seconds(5), queueBound: .seconds(5))
        }
        let registered1 = await waitUntil {
            AttriKit.registeredWaitersCountForTesting() == 1
        }
        XCTAssertTrue(registered1, "waiter must be registered")
        let clock = ContinuousClock()
        let cancelledAt1 = clock.now
        callerTaskAlias.cancel()
        let resultAlias = await callerTaskAlias.value
        XCTAssertLessThan(cancelledAt1.duration(to: clock.now), .seconds(1),
                          "cancellation must finish before the five-second queue timeout")
        XCTAssertEqual(resultAlias, .failed, "cancellation must return .failed")
        XCTAssertFalse(queueReleased.isSet, "queue must still be held")
        XCTAssertEqual(AttriKit.registeredWaitersCountForTesting(), 0)

        // 2. placementParameters(timeout:queueBound:) cancelled while registered
        let callerTaskParams = Task {
            await AttriKit.placementParameters(timeout: .seconds(5), queueBound: .seconds(5))
        }
        let registered2 = await waitUntil {
            AttriKit.registeredWaitersCountForTesting() == 1
        }
        XCTAssertTrue(registered2, "waiter must be registered")
        let cancelledAt2 = clock.now
        callerTaskParams.cancel()
        let resultParams = await callerTaskParams.value
        XCTAssertLessThan(cancelledAt2.duration(to: clock.now), .seconds(1),
                          "cancellation must finish before the five-second queue timeout")
        XCTAssertTrue(resultParams.isEmpty, "cancelled placementParameters must return empty dictionary")
        XCTAssertFalse(queueReleased.isSet, "queue must still be held")
        XCTAssertEqual(AttriKit.registeredWaitersCountForTesting(), 0)

        gate.release()
        AttriKit.start(apiKey: String(repeating: "k", count: 20), consent: .measurementGranted)

        // The measurements below pass queueTimeout: nil, so each one first drains the facade queue
        // in full -- the released gate operation, start()'s submit and its disk writes. Draining it
        // HERE, with a call whose own elapsed time nothing asserts, is what makes the two bounds
        // below measure the 40 ms deadline branch alone instead of the deadline plus an unbounded
        // drain (which is what a 400 ms bound could not have held).
        _ = await AttriKit.attribution(timeout: .zero)
        XCTAssertEqual(AttriKit.registeredWaitersCountForTesting(), 0, "the queue must be drained before the deadline is measured")

        // 3. Real deadline expiration independently returns .timedOut and empty dictionary
        let startTimeoutAttr = clock.now
        let timeoutAttrResult = await AttriKit.attribution(timeout: .milliseconds(40))
        let elapsedTimeoutAttr = clock.now - startTimeoutAttr
        XCTAssertEqual(timeoutAttrResult, .timedOut, "deadline expiry must return .timedOut")
        XCTAssertLessThan(elapsedTimeoutAttr, .milliseconds(400))

        let startTimeoutParams = clock.now
        let timeoutParamsResult = await AttriKit.placementParameters(timeout: .milliseconds(40))
        let elapsedTimeoutParams = clock.now - startTimeoutParams
        XCTAssertTrue(timeoutParamsResult.isEmpty, "deadline expiry placementParameters must be empty")
        XCTAssertLessThan(elapsedTimeoutParams, .milliseconds(400))
    }

    func testBoundedDrainResumedByRuntimeReplacementExecutesAgainstNewRuntime() async {
        let oldTransport = StubTransport { request, _ in
            if request.httpMethod == "GET" {
                return successResult(body: #"{"method":"deterministic","network":"apple_ads","campaign_id":"c_old_runtime","finality":"provisional","policy_version":1,"version":1}"#, headers: ["etag": "\"v1\""])
            }
            return successResult(status: 202, body: #"{"receipt_id":"r","status":"pending","retry_after_ms":10}"#)
        }
        await AttriKit.configureForTesting(makeTestConfiguration(transport: oldTransport))
        AttriKit.start(apiKey: String(repeating: "k", count: 20), consent: .measurementGranted)

        // Ensure old runtime has resolved attribution
        let resolved = await AttriKit.attribution(timeout: .seconds(2))
        guard case .attributed(let oldAttribution) = resolved else {
            return XCTFail("Expected old runtime to resolve attribution, got \(resolved)")
        }
        XCTAssertEqual(oldAttribution.campaignID, "c_old_runtime")

        let gate = TestQueueGate()
        AttriKit.enqueueForTesting { _ in
            await gate.enter()
        }
        await gate.waitStarted()

        let callerTask = Task {
            await AttriKit.attribution(timeout: .seconds(2), queueTimeout: .seconds(5))
        }

        let registered = await waitUntil {
            AttriKit.registeredWaitersCountForTesting() == 1
        }
        XCTAssertTrue(registered, "waiter must be registered")

        let newTransport = StubTransport { _, _ in
            successResult(status: 202, body: #"{"receipt_id":"r","status":"pending","retry_after_ms":10}"#)
        }

        await AttriKit.configureForTesting(makeTestConfiguration(transport: newTransport))

        let result = await callerTask.value
        XCTAssertEqual(result, .notStarted, "resumed attribution must execute against the replaced new runtime (.notStarted), not the decommissioned old runtime (.attributed)")
    }

    func testNilBoundDrainResumedByRuntimeReplacementExecutesAgainstNewRuntime() async {
        let oldTransport = StubTransport { request, _ in
            if request.httpMethod == "GET" {
                return successResult(body: #"{"method":"deterministic","network":"apple_ads","campaign_id":"c_old_runtime_nil","finality":"provisional","policy_version":1,"version":1}"#, headers: ["etag": "\"v1\""])
            }
            return successResult(status: 202, body: #"{"receipt_id":"r","status":"pending","retry_after_ms":10}"#)
        }
        await AttriKit.configureForTesting(makeTestConfiguration(transport: oldTransport))
        AttriKit.start(apiKey: String(repeating: "k", count: 20), consent: .measurementGranted)

        // Ensure old runtime has resolved attribution
        let resolved = await AttriKit.attribution(timeout: .seconds(2))
        guard case .attributed(let oldAttribution) = resolved else {
            return XCTFail("Expected old runtime to resolve attribution, got \(resolved)")
        }
        XCTAssertEqual(oldAttribution.campaignID, "c_old_runtime_nil")

        let gate = TestQueueGate()
        AttriKit.enqueueForTesting { _ in
            await gate.enter()
        }
        await gate.waitStarted()

        let callerTask = Task {
            await AttriKit.attribution(timeout: .seconds(2), queueTimeout: nil)
        }
        // Allow callerTask to enter withRuntime and suspend on await tail.value
        try? await Task.sleep(for: .milliseconds(50))

        let newTransport = StubTransport { _, _ in
            successResult(status: 202, body: #"{"receipt_id":"r","status":"pending","retry_after_ms":10}"#)
        }

        await AttriKit.configureForTesting(makeTestConfiguration(transport: newTransport))
        gate.release()

        let result = await callerTask.value
        XCTAssertEqual(result, .notStarted, "resumed nil-bound attribution must execute against the replaced new runtime (.notStarted), not the decommissioned old runtime (.attributed)")
    }

    func testCompletedGenerationResumesOnce() async {
        let transport = StubTransport { request, count in
            if request.httpMethod == "GET", count >= 2 {
                return successResult(body: #"{"method":"deterministic","network":"apple_ads","campaign_id":"c_resumes_once","finality":"provisional","policy_version":1,"version":1}"#, headers: ["etag": "\"v1\""])
            }
            return successResult(status: 202, body: #"{"receipt_id":"r","status":"pending","retry_after_ms":10}"#)
        }
        await AttriKit.configureForTesting(makeTestConfiguration(transport: transport))
        AttriKit.start(apiKey: String(repeating: "k", count: 20), consent: .measurementGranted)
        let resolved = await AttriKit.attribution(timeout: .seconds(2))
        guard case .attributed = resolved else { return XCTFail("Expected attributed result") }

        let gate = TestQueueGate()
        AttriKit.enqueueForTesting { _ in
            await gate.enter()
        }
        await gate.waitStarted()

        var tasks: [Task<AttributionResult, Never>] = []
        for _ in 0..<5 {
            tasks.append(Task {
                await AttriKit.attribution(timeout: .seconds(2), queueTimeout: .seconds(2))
            })
        }

        let allRegistered = await waitUntil {
            AttriKit.registeredWaitersCountForTesting() == 5
        }
        XCTAssertTrue(allRegistered, "all 5 waiters must be registered")

        gate.release()

        for task in tasks {
            let result = await task.value
            XCTAssertEqual(result, resolved)
        }

        XCTAssertEqual(AttriKit.registeredWaitersCountForTesting(), 0)
    }

    func testLaterEnqueuesDoNotDelayCapturedGeneration() async {
        let transport = StubTransport { request, count in
            if request.httpMethod == "GET", count >= 2 {
                return successResult(body: #"{"method":"deterministic","network":"apple_ads","campaign_id":"c_later_enqueues","finality":"provisional","policy_version":1,"version":1}"#, headers: ["etag": "\"v1\""])
            }
            return successResult(status: 202, body: #"{"receipt_id":"r","status":"pending","retry_after_ms":10}"#)
        }
        await AttriKit.configureForTesting(makeTestConfiguration(transport: transport))
        AttriKit.start(apiKey: String(repeating: "k", count: 20), consent: .measurementGranted)
        let resolved = await AttriKit.attribution(timeout: .seconds(2))
        guard case .attributed = resolved else { return XCTFail("Expected attributed result") }

        let gate1 = TestQueueGate()
        AttriKit.enqueueForTesting { _ in
            await gate1.enter()
        }
        await gate1.waitStarted()

        let callerTask = Task {
            await AttriKit.attribution(timeout: .seconds(2), queueTimeout: .seconds(2))
        }

        let waiterRegistered = await waitUntil {
            AttriKit.registeredWaitersCountForTesting() == 1
        }
        XCTAssertTrue(waiterRegistered, "waiter must be registered for generation 1")

        // Enqueue later work (generation 2) that blocks indefinitely
        let gate2 = TestQueueGate()
        let gen2Released = TestFlag()
        AttriKit.enqueueForTesting { _ in
            await gate2.enter()
            gen2Released.set()
        }

        // Release generation 1
        gate1.release()

        // The caller task only captured generation 1; it must resume without waiting for generation 2
        let result = await callerTask.value
        XCTAssertEqual(result, resolved)
        XCTAssertFalse(gen2Released.isSet, "later enqueued work must not delay earlier captured generation")

        // Clean up generation 2
        gate2.release()
    }

    func testCompletedGenerationWithZeroBoundSucceedsAndRefusesPending() async {
        let transport = StubTransport { request, count in
            if request.httpMethod == "GET", count >= 2 {
                return successResult(body: #"{"method":"deterministic","network":"apple_ads","campaign_id":"c_zero_bound","finality":"provisional","policy_version":1,"version":1}"#, headers: ["etag": "\"v1\""])
            }
            return successResult(status: 202, body: #"{"receipt_id":"r","status":"pending","retry_after_ms":10}"#)
        }
        await AttriKit.configureForTesting(makeTestConfiguration(transport: transport))
        AttriKit.start(apiKey: String(repeating: "k", count: 20), consent: .measurementGranted)
        let resolved = await AttriKit.attribution(timeout: .seconds(2))
        guard case .attributed = resolved else { return XCTFail("Expected attributed result") }

        // 1. Pending work with zero bound refuses
        let gate = TestQueueGate()
        AttriKit.enqueueForTesting { _ in
            await gate.enter()
        }
        await gate.waitStarted()

        let pendingAttr = await AttriKit.attribution(timeout: .seconds(2), queueTimeout: .zero)
        XCTAssertEqual(pendingAttr, .timedOut, "zero bound must refuse pending operations")

        let pendingParams = await AttriKit.placementParameters(timeout: .seconds(2), queueTimeout: .zero)
        XCTAssertTrue(pendingParams.isEmpty, "zero bound must refuse pending operations for placementParameters")

        let pendingAlias = await AttriKit.attribution(timeout: .seconds(2), queueBound: .zero)
        XCTAssertEqual(pendingAlias, .timedOut, "zero queueBound must refuse pending operations")

        gate.release()

        // Wait for the queue to drain completely
        _ = await AttriKit.attribution(timeout: .seconds(2))

        // 2. Completed queue with zero bound succeeds
        let completedAttr = await AttriKit.attribution(timeout: .zero, queueTimeout: .zero)
        XCTAssertEqual(completedAttr, resolved, "zero bound must succeed when queue generation is already completed")

        let completedParams = await AttriKit.placementParameters(timeout: .zero, queueTimeout: .zero)
        XCTAssertFalse(completedParams.isEmpty, "zero bound must succeed for placementParameters when completed")
        XCTAssertEqual(completedParams["attrkit_campaign_id"], "c_zero_bound")

        let completedAlias = await AttriKit.attribution(timeout: .zero, queueBound: .zero)
        XCTAssertEqual(completedAlias, resolved, "zero queueBound must succeed when completed")
    }

    func testZeroQueueBoundRacesDrainedSnapshotToDrainCoordinatorZeroBranch() async {
        let transport = StubTransport { request, count in
            if request.httpMethod == "GET", count >= 2 {
                return successResult(body: #"{"method":"deterministic","network":"apple_ads","campaign_id":"c_zero_branch","finality":"provisional","policy_version":1,"version":1}"#, headers: ["etag": "\"v1\""])
            }
            return successResult(status: 202, body: #"{"receipt_id":"r","status":"pending","retry_after_ms":10}"#)
        }
        await AttriKit.configureForTesting(makeTestConfiguration(transport: transport))
        AttriKit.start(apiKey: String(repeating: "k", count: 20), consent: .measurementGranted)
        let resolved = await AttriKit.attribution(timeout: .seconds(2))
        guard case .attributed = resolved else { return XCTFail("Expected attributed result") }

        let gate = TestQueueGate()
        AttriKit.enqueueForTesting { _ in
            await gate.enter()
        }
        await gate.waitStarted()

        let initialTimeouts = AttriKit.resolveTimeoutCountForTesting()

        // With work held in the queue, withRuntime observes isDrained == false and calls drainGeneration.
        // In DrainCoordinator.run, registerWaiter succeeds, entering the zero branch (timeout <= .zero)
        // which resolves immediately via facade.resolveTimeout.
        let pendingAttr = await AttriKit.attribution(timeout: .seconds(2), queueTimeout: .zero)
        XCTAssertEqual(pendingAttr, .timedOut, "zero bound with pending queue must report timeout")
        XCTAssertEqual(AttriKit.resolveTimeoutCountForTesting(), initialTimeouts + 1, "DrainCoordinator zero branch must resolve through facade.resolveTimeout")
        XCTAssertEqual(AttriKit.registeredWaitersCountForTesting(), 0, "waiter must be cleanly resolved and removed")

        gate.release()
    }

    func testRuntimeReplacementAwaitsInFlightOperationBeforeShutdown() async {
        let transport = StubTransport { _, _ in
            successResult(status: 202, body: #"{"receipt_id":"r","status":"pending","retry_after_ms":10}"#)
        }
        await AttriKit.configureForTesting(makeTestConfiguration(transport: transport))

        let opGate = TestQueueGate()
        let opFinished = TestFlag()

        // withRuntime holds a lease on the CURRENT runtime for the whole call. Parking inside the
        // operation is the interleaving F-13379 names: the caller is running against old.1, not
        // suspended on the queue tail, so nothing else records that the runtime is still in use.
        let opTask = Task {
            await AttriKit.withRuntimeForTesting { _ in
                await opGate.enter()
                opFinished.set()
            }
        }
        await opGate.waitStarted()

        let replaceFinished = TestFlag()
        let newTransport = StubTransport { _, _ in successResult() }
        let replaceTask = Task {
            await AttriKit.configureForTesting(makeTestConfiguration(transport: newTransport))
            replaceFinished.set()
        }

        // replace() clears the tail and swaps the runtime under its own lock, so without
        // awaitOperations it reaches old.1.shutdown() here, under a live operation.
        try? await Task.sleep(for: .milliseconds(200))
        XCTAssertFalse(opFinished.isSet, "precondition: the operation must still be parked in withRuntime")
        XCTAssertFalse(replaceFinished.isSet, "replace must await the in-flight operation before shutting the runtime down")

        opGate.release()
        await opTask.value
        XCTAssertTrue(opFinished.isSet, "operation must complete")

        await replaceTask.value
        XCTAssertTrue(replaceFinished.isSet, "replace must complete once the in-flight operation finishes")
    }

    func testConsumerCallShapesAndFunctionReferencesCompileAndRun() async {
        let transport = StubTransport { _, _ in
            successResult(status: 202, body: #"{"receipt_id":"r","status":"pending","retry_after_ms":10}"#)
        }
        await AttriKit.configureForTesting(makeTestConfiguration(transport: transport))

        // Old 1-arg function references (unambiguous resolution)
        let oldAttrRef: (Duration) async -> AttributionResult = AttriKit.attribution(timeout:)
        let oldParamsRef: (Duration) async -> [String: String] = AttriKit.placementParameters(timeout:)

        // New 2-arg function references (unambiguous resolution)
        let newAttrQueueTimeoutRef: (Duration, Duration?) async -> AttributionResult = AttriKit.attribution(timeout:queueTimeout:)
        let newAttrQueueBoundRef: (Duration, Duration?) async -> AttributionResult = AttriKit.attribution(timeout:queueBound:)
        let newParamsQueueTimeoutRef: (Duration, Duration?) async -> [String: String] = AttriKit.placementParameters(timeout:queueTimeout:)
        let newParamsQueueBoundRef: (Duration, Duration?) async -> [String: String] = AttriKit.placementParameters(timeout:queueBound:)

        // Direct zero-argument calls
        let attrZeroArg = await AttriKit.attribution()
        XCTAssertEqual(attrZeroArg, .notStarted)
        let paramsZeroArg = await AttriKit.placementParameters()
        XCTAssertTrue(paramsZeroArg.isEmpty)

        // Direct one-argument calls
        let attrOneArg = await AttriKit.attribution(timeout: .zero)
        XCTAssertEqual(attrOneArg, .notStarted)
        let paramsOneArg = await AttriKit.placementParameters(timeout: .zero)
        XCTAssertTrue(paramsOneArg.isEmpty)

        // Direct explicit nil calls
        let attrExplicitNil = await AttriKit.attribution(timeout: .zero, queueTimeout: nil)
        XCTAssertEqual(attrExplicitNil, .notStarted)
        let attrExplicitNilOnly = await AttriKit.attribution(queueTimeout: nil)
        XCTAssertEqual(attrExplicitNilOnly, .notStarted)
        let paramsExplicitNil = await AttriKit.placementParameters(timeout: .zero, queueTimeout: nil)
        XCTAssertTrue(paramsExplicitNil.isEmpty)
        let paramsExplicitNilOnly = await AttriKit.placementParameters(queueTimeout: nil)
        XCTAssertTrue(paramsExplicitNilOnly.isEmpty)

        // Direct queueBound calls
        let attrQueueBoundNil = await AttriKit.attribution(timeout: .zero, queueBound: nil)
        XCTAssertEqual(attrQueueBoundNil, .notStarted)
        let attrQueueBoundNilOnly = await AttriKit.attribution(queueBound: nil)
        XCTAssertEqual(attrQueueBoundNilOnly, .notStarted)
        let attrQueueBoundVal = await AttriKit.attribution(timeout: .zero, queueBound: .milliseconds(50))
        XCTAssertEqual(attrQueueBoundVal, .notStarted)
        let attrQueueBoundValOnly = await AttriKit.attribution(queueBound: .milliseconds(50))
        XCTAssertEqual(attrQueueBoundValOnly, .notStarted)

        let paramsQueueBoundNil = await AttriKit.placementParameters(timeout: .zero, queueBound: nil)
        XCTAssertTrue(paramsQueueBoundNil.isEmpty)
        let paramsQueueBoundNilOnly = await AttriKit.placementParameters(queueBound: nil)
        XCTAssertTrue(paramsQueueBoundNilOnly.isEmpty)
        let paramsQueueBoundVal = await AttriKit.placementParameters(timeout: .zero, queueBound: .milliseconds(50))
        XCTAssertTrue(paramsQueueBoundVal.isEmpty)
        let paramsQueueBoundValOnly = await AttriKit.placementParameters(queueBound: .milliseconds(50))
        XCTAssertTrue(paramsQueueBoundValOnly.isEmpty)

        // Invocation through function references
        let attrFromOldRef = await oldAttrRef(.zero)
        XCTAssertEqual(attrFromOldRef, .notStarted)
        let paramsFromOldRef = await oldParamsRef(.zero)
        XCTAssertTrue(paramsFromOldRef.isEmpty)

        let attrFromNewQueueTimeoutRef = await newAttrQueueTimeoutRef(.zero, nil)
        XCTAssertEqual(attrFromNewQueueTimeoutRef, .notStarted)
        let attrFromNewQueueBoundRef = await newAttrQueueBoundRef(.zero, nil)
        XCTAssertEqual(attrFromNewQueueBoundRef, .notStarted)
        let paramsFromNewQueueTimeoutRef = await newParamsQueueTimeoutRef(.zero, nil)
        XCTAssertTrue(paramsFromNewQueueTimeoutRef.isEmpty)
        let paramsFromNewQueueBoundRef = await newParamsQueueBoundRef(.zero, nil)
        XCTAssertTrue(paramsFromNewQueueBoundRef.isEmpty)
    }

    /// `.failed` is TERMINAL for the process: nothing clears `attributionCache` until relaunch, so
    /// the host app shows "attribution failed" for the rest of the session. Every 4xx used to land
    /// there. A 403 is what a `disabled_app_key` looks like during a billing lapse the customer then
    /// fixes, and a 401 is an app key rotated between launches — both recover on the next poll, and
    /// both used to poison the session instead.
    ///
    /// Asserted through the RECOVERY rather than through the absence of `.failed`: the poll after
    /// the 403 succeeds, and the only way that success can be observed is if the 403 did not write
    /// a terminal state first.
    func testATransientRefusalDoesNotPermanentlyFailAttributionForTheSession() async {
        let transport = StubTransport { request, count in
            guard request.httpMethod == "GET" else {
                return successResult(status: 202, body: #"{"receipt_id":"r","status":"pending","retry_after_ms":10}"#)
            }
            if count <= 3 { return successResult(status: 403, body: #"{"error":"disabled_app_key"}"#) }
            return successResult(body: #"{"method":"deterministic","network":"apple_ads","campaign_id":"c9","finality":"provisional","policy_version":1,"version":1}"#, headers: ["etag": "\"v1\""])
        }
        await AttriKit.configureForTesting(makeTestConfiguration(transport: transport))
        AttriKit.start(apiKey: String(repeating: "k", count: 20), consent: .measurementGranted)

        let result = await AttriKit.attribution(timeout: .seconds(3))

        guard case .attributed(let attribution) = result else {
            return XCTFail("a 403 that later recovered left the session permanently failed: \(result)")
        }
        XCTAssertEqual(attribution.campaignID, "c9")
    }

    /// The other half, and without it the rule above is satisfied by an SDK that never fails at all:
    /// 400 `invalid_install_epoch_id` is the one status this route emits that this build will keep
    /// getting wrong, so it stays terminal.
    func testAnInvalidEpochStaysPermanentlyFailed() async {
        let transport = StubTransport { request, _ in
            guard request.httpMethod == "GET" else {
                return successResult(status: 202, body: #"{"receipt_id":"r","status":"pending","retry_after_ms":10}"#)
            }
            return successResult(status: 400, body: #"{"error":"invalid_install_epoch_id"}"#)
        }
        await AttriKit.configureForTesting(makeTestConfiguration(transport: transport))
        AttriKit.start(apiKey: String(repeating: "k", count: 20), consent: .measurementGranted)

        let result = await AttriKit.attribution(timeout: .seconds(2))

        XCTAssertEqual(result, .failed)
    }

    func testPlacementParametersBridgeCarriesOnlyDeterministicCampaignContext() async {
        let transport = StubTransport { _, _ in
            successResult(body: #"{"receipt_id":"r","status":"matched","attribution":{"method":"exact_single_use","source_type":"owned_deferred_token","network":"meta","campaign_id":"campaign-1","finality":"final","policy_version":1}}"#)
        }
        await AttriKit.configureForTesting(makeTestConfiguration(transport: transport))
        AttriKit.start(apiKey: String(repeating: "k", count: 20), consent: .measurementGranted)

        let parameters = await AttriKit.placementParameters(timeout: .seconds(1))

        XCTAssertEqual(parameters, [
            "attrkit_method": "exact_single_use",
            "attrkit_network": "meta",
            "attrkit_campaign_id": "campaign-1",
            "attrkit_source_type": "owned_deferred_token",
            "attrkit_finality": "final",
        ])
    }

    func testPlacementParametersRejectEveryNonDeterministicGrade() {
        for method in ["device_matched", "local_signals_only", "modeled_p50", "unattributed"] {
            let attribution = Attribution(
                method: method,
                sourceType: "device_match",
                network: "meta",
                campaignID: "must-not-leak",
                finality: "final",
                policyVersion: 1
            )
            XCTAssertEqual(attribution.placementParameters, [:], "method \(method) leaked user-level context")
        }
    }

    func testPlacementParametersAcceptEveryDeterministicGrade() {
        for method in ["deterministic", "platform_verified", "exact_single_use", "customer_signed"] {
            let attribution = Attribution(
                method: method,
                sourceType: nil,
                network: "meta",
                campaignID: "campaign-1",
                finality: "final",
                policyVersion: 1
            )
            XCTAssertEqual(attribution.placementParameters["attrkit_method"], method)
            XCTAssertEqual(attribution.placementParameters["attrkit_campaign_id"], "campaign-1")
        }
    }

    func testPlacementParametersReturnsEmptyForEveryUnresolvedState() async {
        // Pending: the server has not answered yet.
        let pending = StubTransport { _, _ in
            successResult(status: 202, body: #"{"receipt_id":"r","status":"pending","retry_after_ms":500}"#)
        }
        await AttriKit.configureForTesting(makeTestConfiguration(transport: pending))
        AttriKit.start(apiKey: String(repeating: "k", count: 20), consent: .measurementGranted)
        let pendingParameters = await AttriKit.placementParameters(timeout: .milliseconds(10))
        XCTAssertEqual(pendingParameters, [:], "pending")

        // Not started: configured, never started.
        await AttriKit.configureForTesting(makeTestConfiguration(transport: pending))
        let notStartedParameters = await AttriKit.placementParameters(timeout: .milliseconds(10))
        XCTAssertEqual(notStartedParameters, [:], "not started")

        // Denied consent: started, but measurement never begins.
        await AttriKit.configureForTesting(makeTestConfiguration(transport: pending))
        AttriKit.start(apiKey: String(repeating: "k", count: 20), consent: .denied)
        let deniedParameters = await AttriKit.placementParameters(timeout: .milliseconds(10))
        XCTAssertEqual(deniedParameters, [:], "denied consent")

        // Failed: the one terminal refusal this route emits (see testAnInvalidEpochStaysPermanentlyFailed).
        let failing = StubTransport { request, _ in
            guard request.httpMethod == "GET" else {
                return successResult(status: 202, body: #"{"receipt_id":"r","status":"pending","retry_after_ms":10}"#)
            }
            return successResult(status: 400, body: #"{"error":"invalid_install_epoch_id"}"#)
        }
        await AttriKit.configureForTesting(makeTestConfiguration(transport: failing))
        AttriKit.start(apiKey: String(repeating: "k", count: 20), consent: .measurementGranted)
        let failedResult = await AttriKit.attribution(timeout: .seconds(2))
        XCTAssertEqual(failedResult, .failed, "precondition: the state is failed")
        let failedParameters = await AttriKit.placementParameters(timeout: .milliseconds(10))
        XCTAssertEqual(failedParameters, [:], "failed")
    }

    func testAttributionTimeoutPath() async {
        let transport = StubTransport { _, _ in successResult(status: 202, body: #"{"receipt_id":"r","status":"pending","retry_after_ms":500}"#) }
        await AttriKit.configureForTesting(makeTestConfiguration(transport: transport))
        AttriKit.start(apiKey: String(repeating: "k", count: 20), consent: .measurementGranted)
        let result = await AttriKit.attribution(timeout: .milliseconds(20))
        XCTAssertEqual(result, .timedOut)
    }

    func testRejectedProtectedEnqueueKeepsTheEventsItsEvictionLoopRemoved() async throws {
        let storage = SDKStorage(
            defaults: .init(value: UserDefaults(suiteName: "AttriKitRollback.\(UUID())")!),
            keychain: MemoryKeychain(),
            directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString),
            maxEvents: 100,
            maxBytes: 2_600
        )
        let identity = try await storage.initializeIdentities()
        func event(_ name: String, payload: Int) -> EventEnvelope {
            EventEnvelope(
                eventID: UUID(),
                eventName: name,
                eventVersion: 1,
                occurredAt: Date(),
                sentAt: Date(),
                installationID: identity.installationID,
                installEpochID: identity.installEpochID,
                sessionID: UUID(),
                consent: EventConsent(measurement: "granted", tracking: "denied", policyVersion: 1),
                properties: payload > 0 ? ["payload": .string(String(repeating: "x", count: payload))] : [:]
            )
        }
        let ordinary = event("view", payload: 0)
        let purchase = event("purchase", payload: 900)
        try await storage.enqueue(ordinary)
        try await storage.enqueue(purchase)
        let before = try await storage.queuedEvents().map(\.eventID)
        XCTAssertEqual(before, [ordinary.eventID, purchase.eventID], "precondition: both events fit")

        do {
            try await storage.enqueue(event("purchase", payload: 900))
            XCTFail("Expected protected-event capacity failure")
        } catch StorageError.queueFullForProtectedEvent {}

        let after = try await storage.queuedEvents().map(\.eventID)
        XCTAssertEqual(
            after,
            [ordinary.eventID, purchase.eventID],
            "an enqueue that reports failure must not persist the events its eviction loop removed"
        )
    }

    func testQueueCapsFIFOAndNeverEvictsProtectedRevenueEvents() async throws {
        let defaults = UserDefaults(suiteName: "AttriKitQueue.\(UUID())")!
        let storage = SDKStorage(defaults: .init(value: defaults), keychain: MemoryKeychain(), directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString), maxEvents: 2, maxBytes: 1_048_576)
        let identity = try await storage.initializeIdentities()
        func event(_ name: String, id: UUID = UUID(), properties: [String: AttriKitValue] = [:]) -> EventEnvelope {
            EventEnvelope(eventID: id, eventName: name, eventVersion: 1, occurredAt: Date(), sentAt: Date(), installationID: identity.installationID, installEpochID: identity.installEpochID, sessionID: UUID(), consent: EventConsent(measurement: "granted", tracking: "denied", policyVersion: 1), properties: properties)
        }
        let first = event("view")
        let second = event("click")
        let third = event("signup")
        try await storage.enqueue(first)
        try await storage.enqueue(second)
        try await storage.enqueue(third)
        let ordinaryIDs = try await storage.queuedEvents().map(\.eventID)
        XCTAssertEqual(ordinaryIDs, [second.eventID, third.eventID])

        try await storage.wipeQueue()
        let purchase = event("purchase")
        let refund = event("refund")
        try await storage.enqueue(purchase)
        try await storage.enqueue(refund)
        do {
            try await storage.enqueue(event("purchase"))
            XCTFail("Expected protected-event capacity failure")
        } catch StorageError.queueFullForProtectedEvent {}
        let protectedIDs = try await storage.queuedEvents().map(\.eventID)
        XCTAssertEqual(protectedIDs, [purchase.eventID, refund.eventID])

        let byteLimited = SDKStorage(defaults: .init(value: UserDefaults(suiteName: "AttriKitBytes.\(UUID())")!), keychain: MemoryKeychain(), directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString), maxEvents: 100, maxBytes: 2_500)
        let byteIdentity = try await byteLimited.initializeIdentities()
        func largeEvent(_ index: Int) -> EventEnvelope {
            EventEnvelope(eventID: UUID(), eventName: "event_\(index)", eventVersion: 1, occurredAt: Date(), sentAt: Date(), installationID: byteIdentity.installationID, installEpochID: byteIdentity.installEpochID, sessionID: UUID(), consent: EventConsent(measurement: "granted", tracking: "denied", policyVersion: 1), properties: ["payload": .string(String(repeating: "x", count: 900))])
        }
        for index in 0..<4 { try await byteLimited.enqueue(largeEvent(index)) }
        let byteCapped = try await byteLimited.queuedEvents()
        struct QueueSizeProbe: Encodable { let events: [EventEnvelope] }
        XCTAssertLessThan(byteCapped.count, 4)
        XCTAssertEqual(byteCapped.last?.eventName, "event_3")
        XCTAssertLessThanOrEqual(
            try attriKitJSONEncoder().encode(QueueSizeProbe(events: byteCapped)).count,
            2_500
        )
    }

    func testKeychainIdentityPersistsAcrossSimulatedReinstall() async throws {
        let keychain = MemoryKeychain()
        let firstStorage = SDKStorage(defaults: .init(value: UserDefaults(suiteName: "InstallA.\(UUID())")!), keychain: keychain, directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        let first = try await firstStorage.initializeIdentities()
        let secondStorage = SDKStorage(defaults: .init(value: UserDefaults(suiteName: "InstallB.\(UUID())")!), keychain: keychain, directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        let second = try await secondStorage.initializeIdentities()
        XCTAssertEqual(first.installationID, second.installationID)
        XCTAssertNotEqual(first.installEpochID, second.installEpochID)
        XCTAssertTrue(second.localLineagePresent)
        XCTAssertFalse(second.localEpochPresent)
    }

    func testStorageFallsBackToMemoryWhenNoDirectoryIsAvailable() async throws {
        let storage = SDKStorage(
            defaults: .init(value: UserDefaults(suiteName: "AttriKitMemoryQueue.\(UUID())")!),
            keychain: MemoryKeychain(),
            directoryProvider: { _ in nil }
        )
        let identity = try await storage.initializeIdentities()
        let event = EventEnvelope(
            eventID: UUID(),
            eventName: "memory_only",
            eventVersion: 1,
            occurredAt: Date(),
            sentAt: Date(),
            installationID: identity.installationID,
            installEpochID: identity.installEpochID,
            sessionID: UUID(),
            consent: EventConsent(measurement: "granted", tracking: "denied", policyVersion: 1),
            properties: [:]
        )

        try await storage.enqueue(event)
        let queuedEventIDs = try await storage.queuedEvents().map(\.eventID)
        XCTAssertEqual(queuedEventIDs, [event.eventID])
        try await storage.wipeQueue()
        let queueIsEmpty = try await storage.queuedEvents().isEmpty
        XCTAssertTrue(queueIsEmpty)
    }
}

final class KeychainFallbackTests: XCTestCase {
    private enum QueueRemovalFailure: Error {
        case simulated
    }

    // Counts the failures it raises. Without that counter this double is indistinguishable, in
    // every assertion these tests make, from a keychain that WORKS and is simply empty: both end on
    // the defaults fallback, with the same installation id and the same absent lineage. Asserting
    // the count is what makes injecting a throwing keychain load-bearing rather than decorative.
    private final class ThrowingKeychain: InstallationIDStoring, @unchecked Sendable {
        private let lock = NSLock()
        private var failures = 0

        var raisedFailures: Int {
            lock.lock()
            defer { lock.unlock() }
            return failures
        }

        /// `errSecInteractionNotAllowed`: the item exists and cannot be read yet, which is what a
        /// launch before the first unlock after a reboot gets.
        static let interactionNotAllowed: OSStatus = -25308
        /// `errSecMissingEntitlement`: a provisioning fault, a different class from a device state.
        static let missingEntitlement: OSStatus = -34018

        private let status: OSStatus

        init(status: OSStatus = ThrowingKeychain.missingEntitlement) {
            self.status = status
        }

        private func recordedFailure() -> StorageError {
            lock.lock()
            failures += 1
            lock.unlock()
            return StorageError.keychain(status)
        }

        func read() throws -> UUID? { throw recordedFailure() }
        func write(_ value: UUID) throws { throw recordedFailure() }
        func delete() throws {}
    }

    private final class DeletionTrackingKeychain: InstallationIDStoring, @unchecked Sendable {
        private let lock = NSLock()
        private var deleted = false

        var wasDeleted: Bool {
            lock.lock()
            defer { lock.unlock() }
            return deleted
        }

        func read() throws -> UUID? { throw StorageError.keychain(-34018) }
        func write(_ value: UUID) throws { throw StorageError.keychain(-34018) }
        func delete() throws {
            lock.lock()
            deleted = true
            lock.unlock()
        }
    }

    func testKeychainFailureDegradesToDefaultsIdentityWithoutLineage() async throws {
        let suite = UserDefaults(suiteName: "attrkit-keychain-fallback-\(UUID().uuidString)")!
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let keychain = ThrowingKeychain()
        let storage = SDKStorage(defaults: SDKStorage.Defaults(value: suite), keychain: keychain, directory: dir)

        let first = try await storage.initializeIdentities()
        XCTAssertGreaterThanOrEqual(
            keychain.raisedFailures, 1,
            "the degraded path must have been reached through a keychain that THREW, not an empty one"
        )
        XCTAssertFalse(first.localLineagePresent, "a keychain failure must never claim lineage")

        let secondStorage = SDKStorage(defaults: SDKStorage.Defaults(value: suite), keychain: keychain, directory: dir)
        let second = try await secondStorage.initializeIdentities()
        XCTAssertEqual(first.installationID, second.installationID, "fallback identity must be stable across launches")
    }

    // The two tests around this one only ever exercise a keychain that ALWAYS throws, which is why
    // the real case survived: keychain works, then fails for one launch, then works. The fallback
    // slot was written only in the failure path, so it was empty the first time it was needed and a
    // brand-new UUID was minted. The launches either side reported one installation_id and the
    // degraded launch reported another, which the server reads as a different install: split
    // attribution, and a first-open that can be counted twice.
    func testAKeychainOutageReusesTheInstallationIdInsteadOfMintingANewOne() async throws {
        let suite = UserDefaults(suiteName: "attrkit-keychain-outage-\(UUID().uuidString)")!
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        // PRE-SEEDED, which is the case that isolates the fix: an app upgrading from a build whose
        // keychain already held an identity but whose defaults had no fallback slot. A mutation
        // proved this matters - with a fresh keychain the MINT path populates the fallback and the
        // test passes even with the success-path mirror deleted, so it would have been testing
        // nothing about this branch.
        let healthy = MemoryKeychain()
        let seeded = UUID()
        try healthy.write(seeded)

        // Launch 1: healthy, reads the pre-existing identity.
        let first = SDKStorage(defaults: SDKStorage.Defaults(value: suite), keychain: healthy, directory: dir)
        let original = try await first.initializeIdentities()
        // Lineage is claimed only when an existing keychain value is found, which is THIS launch:
        // it reads the pre-seeded id. A first-ever launch would MINT the id and report no lineage,
        // and that is the case the pre-seeding above keeps out of this test. The degraded launch
        // below must report the same id and no lineage.
        XCTAssertEqual(original.installationID, seeded, "precondition: the stored identity is read")
        XCTAssertTrue(original.localLineagePresent, "precondition: an existing keychain id is lineage")

        // Launch 2: the keychain throws errSecInteractionNotAllowed, which is what it answers
        // before the first unlock after a reboot. The double's default, -34018
        // (errSecMissingEntitlement), is a provisioning fault rather than that device state, so
        // this case throws the code its own name describes.
        let unavailable = ThrowingKeychain(status: ThrowingKeychain.interactionNotAllowed)
        let outage = SDKStorage(
            defaults: SDKStorage.Defaults(value: suite),
            keychain: unavailable,
            directory: dir
        )
        let degraded = try await outage.initializeIdentities()
        XCTAssertGreaterThanOrEqual(
            unavailable.raisedFailures, 1,
            "launch 2 must be the OUTAGE it is named for: the keychain has to have raised"
        )
        XCTAssertEqual(
            degraded.installationID,
            original.installationID,
            "a keychain outage must not change the installation id the server already knows"
        )
        XCTAssertFalse(
            degraded.localLineagePresent,
            "control: the degraded launch must still report NO lineage, which is what keeps it honest"
        )

        // Launch 3: recovered, and the identity never moved.
        let recovered = SDKStorage(defaults: SDKStorage.Defaults(value: suite), keychain: healthy, directory: dir)
        let afterRecovery = try await recovered.initializeIdentities()
        XCTAssertEqual(afterRecovery.installationID, original.installationID)
    }

    func testDeleteAllRemovesFallbackInstallationIdentity() async throws {
        let suite = UserDefaults(suiteName: "attrkit-keychain-delete-fallback-\(UUID().uuidString)")!
        let storage = SDKStorage(
            defaults: SDKStorage.Defaults(value: suite),
            keychain: ThrowingKeychain(),
            directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        )

        let first = try await storage.initializeIdentities()
        XCTAssertNotNil(suite.string(forKey: "io.attrikit.fallback-installation-id"))
        try await storage.deleteAll()
        XCTAssertNil(suite.object(forKey: "io.attrikit.fallback-installation-id"))
        let second = try await storage.initializeIdentities()
        XCTAssertNotEqual(first.installationID, second.installationID)
    }

    /// `deleteAll` clears the persisted first-open envelope, and nothing asserted it.
    ///
    /// That envelope is the one stored value carrying the whole first-open body verbatim, so while
    /// it was missing from the sweep a completed `deleteData()` reported the erasure done with the
    /// most identifying artifact the SDK holds still sitting in UserDefaults. It is keyed by the
    /// install epoch, which `deleteAll` does remove, so nothing could read it back either: it was
    /// unreachable data the user had asked us to delete. The line that removes it stayed unpinned
    /// until now, which means deleting it again would have reddened nothing.
    func testDeleteAllRemovesThePersistedFirstOpenEnvelope() async throws {
        let suite = UserDefaults(suiteName: "attrkit-delete-first-open-\(UUID().uuidString)")!
        let storage = SDKStorage(
            defaults: SDKStorage.Defaults(value: suite),
            keychain: MemoryKeychain(),
            directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        )
        let identity = try await storage.initializeIdentities()
        try await storage.setFirstOpenBody(
            Data(#"{"installation_id":"the-identifying-payload"}"#.utf8),
            installEpochID: identity.installEpochID,
            consent: .measurementGranted
        )
        XCTAssertNotNil(
            suite.data(forKey: "io.attrikit.first-open-body"),
            "the envelope must be persisted before deleteAll, or its absence afterwards proves nothing"
        )

        try await storage.deleteAll()

        XCTAssertNil(
            suite.object(forKey: "io.attrikit.first-open-body"),
            "deleteData() reported the erasure complete with the whole first-open body still on the device"
        )
    }

    func testDeleteAllReportsQueueFailureAfterIdentityCleanup() async throws {
        let suite = UserDefaults(suiteName: "attrkit-delete-queue-failure-\(UUID().uuidString)")!
        let keychain = DeletionTrackingKeychain()
        let storage = SDKStorage(
            defaults: SDKStorage.Defaults(value: suite),
            keychain: keychain,
            directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString),
            queueDirectoryRemover: { _ in throw QueueRemovalFailure.simulated }
        )
        let identity = try await storage.initializeIdentities()
        let event = EventEnvelope(
            eventID: UUID(),
            eventName: "queued_before_delete",
            eventVersion: 1,
            occurredAt: Date(),
            sentAt: Date(),
            installationID: identity.installationID,
            installEpochID: identity.installEpochID,
            sessionID: UUID(),
            consent: EventConsent(measurement: "granted", tracking: "denied", policyVersion: 1),
            properties: [:]
        )
        try await storage.enqueue(event)

        do {
            try await storage.deleteAll()
            XCTFail("Expected queue deletion failure")
        } catch QueueRemovalFailure.simulated {}

        XCTAssertTrue(keychain.wasDeleted)
        XCTAssertNil(suite.object(forKey: "io.attrikit.install-epoch"))
        XCTAssertNil(suite.object(forKey: "io.attrikit.fallback-installation-id"))
    }

    func testLegacyDefaultsMigrateToAttriKitKeys() async throws {
        let suite = UserDefaults(suiteName: "attrikit-defaults-migration-\(UUID().uuidString)")!
        let legacyEpoch = UUID()
        let legacyInstallation = UUID()
        suite.set(AttriKitConsent.measurementGranted.rawValue, forKey: "io.attrkit.consent")
        suite.set(legacyEpoch.uuidString, forKey: "io.attrkit.install-epoch")
        suite.set(legacyInstallation.uuidString, forKey: "io.attrkit.fallback-installation-id")
        suite.set("legacy-user", forKey: "io.attrkit.user-id")
        let keychain = ThrowingKeychain()
        let storage = SDKStorage(
            defaults: .init(value: suite),
            keychain: keychain,
            directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        )

        let storedConsent = await storage.storedConsent()
        let storedUserID = await storage.storedUserID()
        XCTAssertEqual(storedConsent, .measurementGranted)
        XCTAssertEqual(storedUserID, "legacy-user")
        let identity = try await storage.initializeIdentities()
        XCTAssertEqual(identity.installEpochID, legacyEpoch)
        XCTAssertEqual(identity.installationID, legacyInstallation)
        XCTAssertEqual(suite.string(forKey: "io.attrikit.consent"), AttriKitConsent.measurementGranted.rawValue)
        XCTAssertEqual(suite.string(forKey: "io.attrikit.install-epoch"), legacyEpoch.uuidString)
        XCTAssertEqual(suite.string(forKey: "io.attrikit.fallback-installation-id"), legacyInstallation.uuidString)
        XCTAssertEqual(suite.string(forKey: "io.attrikit.user-id"), "legacy-user")
        // initializeIdentities() does not RETHROW a keychain error, it degrades, so there is no
        // throw to catch here. What must be asserted instead is that the migration was exercised
        // while the keychain was unavailable: the assertions above hold identically against a
        // healthy empty keychain, so without this one the injected double proves nothing.
        XCTAssertGreaterThanOrEqual(
            keychain.raisedFailures, 1,
            "the legacy defaults migration must have run with the keychain unavailable"
        )
    }

    func testLegacyKeychainIdentityMigratesToNewServiceStore() async throws {
        let current = MemoryKeychain()
        let legacy = MemoryKeychain()
        let expected = UUID()
        try legacy.write(expected)
        let storage = SDKStorage(
            defaults: .init(value: UserDefaults(suiteName: "attrikit-keychain-migration-\(UUID().uuidString)")!),
            keychain: current,
            legacyKeychain: legacy,
            directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        )

        let identity = try await storage.initializeIdentities()
        XCTAssertEqual(identity.installationID, expected)
        XCTAssertEqual(try current.read(), expected)
        XCTAssertTrue(identity.localLineagePresent)
    }
}

extension AttriKitCoreTests {
    func testFirstOpenEvictsIdfaFromAStoredBodyThatFalselyClaimsMeasurementConsent() async throws {
        let suite = UserDefaults(suiteName: "AttriKitTests.\(UUID())")!
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("AttriKitTests-\(UUID())")
        let keychain = MemoryKeychain()
        let storage = SDKStorage(defaults: .init(value: suite), keychain: keychain, directory: folder)
        let identity = try await storage.initializeIdentities()
        let forbiddenIdfa = "77777777-7777-4777-8777-777777777777"
        let corrupted = Data(#"{"idfa":"77777777-7777-4777-8777-777777777777","sentinel":"stale"}"#.utf8)
        try await storage.setFirstOpenBody(
            corrupted,
            installEpochID: identity.installEpochID,
            consent: .measurementGranted
        )

        let transport = StubTransport { _, _ in successResult() }
        let runtime = CoreRuntime(configuration: makeTestConfiguration(
            transport: transport,
            keychain: keychain,
            defaults: suite,
            directory: folder,
            deviceEvidence: DeviceEvidence(idfa: UUID(uuidString: forbiddenIdfa), idfv: nil)
        ))
        await runtime.start(apiKey: String(repeating: "k", count: 20), consent: .measurementGranted)
        let sent = await waitUntil {
            await transport.requests().contains { $0.url?.path.hasSuffix("/v1/ingest/first-open") == true }
        }
        XCTAssertTrue(sent)
        await runtime.shutdown()

        let request = await transport.requests().last {
            $0.url?.path.hasSuffix("/v1/ingest/first-open") == true
        }
        let body = try gunzipStored(XCTUnwrap(request?.httpBody))
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
        XCTAssertNil(json["idfa"], "a matching-consent corrupted retry replayed forbidden IDFA bytes")
        XCTAssertNil(json["sentinel"], "the corrupted persisted body was sent instead of evicted and rebuilt")
    }

    func testFirstOpenAfterDowngradeFromTrackingToMeasurementOmitsIdfaButKeepsIdfv() async throws {
        let idfa = UUID(uuidString: "77777777-7777-4777-8777-777777777777")!
        let idfv = UUID(uuidString: "88888888-8888-4888-8888-888888888888")!
        let transport = StubTransport { _, _ in successResult() }
        await AttriKit.configureForTesting(makeTestConfiguration(
            transport: transport,
            deviceEvidence: DeviceEvidence(idfa: idfa, idfv: idfv)
        ))

        AttriKit.start(apiKey: String(repeating: "k", count: 20), consent: .trackingGranted)
        AttriKit.setConsent(.measurementGranted)
        _ = await AttriKit.attribution(timeout: .seconds(1))

        let request = await transport.requests().first {
            $0.url?.path.hasSuffix("/v1/ingest/first-open") == true
        }
        let body = try gunzipStored(XCTUnwrap(request?.httpBody))
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
        XCTAssertNil(json["idfa"], "idfa must not ship after downgrade to measurement consent")
        XCTAssertEqual(json["idfv"] as? String, idfv.uuidString.lowercased(), "idfv is consent-free and stays")
    }

    func testIdentifyAfterDowngradeToMeasurementOmitsIdfa() async throws {
        let idfa = UUID(uuidString: "99999999-9999-4999-8999-999999999999")!
        let idfv = UUID(uuidString: "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa")!
        let transport = StubTransport { request, _ in
            if request.url?.path.hasSuffix("/v1/ingest/identify") == true {
                return successResult(body: #"{"status":"accepted"}"#)
            }
            return successResult()
        }
        await AttriKit.configureForTesting(makeTestConfiguration(
            transport: transport,
            deviceEvidence: DeviceEvidence(idfa: idfa, idfv: idfv)
        ))

        AttriKit.start(apiKey: String(repeating: "k", count: 20), consent: .trackingGranted)
        AttriKit.setConsent(.measurementGranted)
        AttriKit.setFunnelIdentity(email: "person@example.com")
        _ = await AttriKit.attribution(timeout: .seconds(1))

        let identifyIssued = await waitUntil {
            await transport.requests().contains {
                $0.url?.path.hasSuffix("/v1/ingest/identify") == true
            }
        }
        XCTAssertTrue(identifyIssued, "the leak assertion requires an identify request body")
        let requestCandidate = await transport.requests().first {
            $0.url?.path.hasSuffix("/v1/ingest/identify") == true
        }
        let request = try XCTUnwrap(requestCandidate)
        let body = try gunzipStored(XCTUnwrap(request.httpBody))
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
        XCTAssertNil(json["idfa"], "identify must not ship idfa after downgrade")
        XCTAssertEqual(json["idfv"] as? String, idfv.uuidString.lowercased())
    }

    /// The envelope read `consent` twice across the platform-evidence suspension: once at
    /// `ConsentPayload(state:)` before it, and once at the `idfa` gate after it. An ATT grant that
    /// lands inside that window therefore produced a body DECLARING `measurement_granted` while
    /// CARRYING an IDFA -- the one shape `firstOpenEnvelopeSchema` refuses with a 422, so the
    /// first-open is permanently lost -- and that same body was then cached in
    /// `selectedFirstOpenBody` and persisted under the new consent, so every later attempt
    /// replayed it. The window is deterministic here: the runtime actor is held from the first
    /// envelope field through the suspension, so a `setConsent` requested after `coarseContext()`
    /// (the last synchronous call before it) cannot run until the envelope is parked.
    func testFirstOpenEnvelopeDeclaresTheConsentThatGatedItsIdfa() async throws {
        let idfa = UUID(uuidString: "12121212-1212-4121-8121-121212121212")!
        let evidence = ConsentWindowEvidence()
        let transport = StubTransport { _, _ in successResult() }
        let runtime = CoreRuntime(configuration: makeTestConfiguration(
            transport: transport,
            evidence: evidence,
            deviceEvidence: DeviceEvidence(idfa: idfa, idfv: nil)
        ))
        await runtime.start(apiKey: String(repeating: "k", count: 20), consent: .measurementGranted)
        let parked = await waitUntil { evidence.envelopeReachedEvidenceSuspension }
        XCTAssertTrue(parked, "precondition: the envelope must be building and parked on evidence")
        await runtime.setConsent(.trackingGranted)
        evidence.release()

        let sent = await waitUntil {
            await transport.requests().contains { $0.url?.path.hasSuffix("/v1/ingest/first-open") == true }
        }
        XCTAssertTrue(sent, "precondition: the assertion needs a first-open body")
        await runtime.shutdown()

        let candidate = await transport.requests().first {
            $0.url?.path.hasSuffix("/v1/ingest/first-open") == true
        }
        let request = try XCTUnwrap(candidate)
        let body = try gunzipStored(XCTUnwrap(request.httpBody))
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
        let declared = (json["consent"] as? [String: Any])?["state"] as? String
        XCTAssertEqual(
            json["idfa"] as? String,
            idfa.uuidString.lowercased(),
            "the grant was in force when the identifiers were read, so the idfa belongs in the body"
        )
        XCTAssertEqual(
            declared,
            "tracking_granted",
            "the envelope declared a consent that forbids the idfa it carries: a 422 on the wire, then cached and replayed"
        )
    }

    /// When discarding an unauthorized IDFA-carrying payload, persistedBody and storage are cleared.
    /// If selectedFirstOpenBody is not reset alongside them, the subsequent concurrency fallback
    /// re-selects selectedFirstOpenBody.body, transmitting the forbidden IDFA payload.
    /// Verifies that a selected first-open body carrying an IDFA the runtime is not authorized to
    /// send (consent stays granted; the payload itself is the unauthorized one) is discarded: the
    /// wire carries no idfa, and the selection is reset to nil rather than re-selected.
    func testUnauthorizedIdfaPayloadDiscardsSelectedFirstOpenBody() async throws {
        let idfa = UUID(uuidString: "12121212-1212-4121-8121-121212121212")!
        let transport = StubTransport { _, _ in successResult() }
        let configuration = makeTestConfiguration(
            transport: transport,
            evidence: StubEvidence(),
            deviceEvidence: DeviceEvidence(idfa: nil, idfv: nil)
        )
        let storage = configuration.storage
        let runtime = CoreRuntime(configuration: configuration)
        await runtime.start(apiKey: String(repeating: "k", count: 20), consent: .measurementGranted)
        let initialSent = await waitUntil {
            await transport.requests().contains { $0.url?.path.hasSuffix("/v1/ingest/first-open") == true }
        }
        XCTAssertTrue(initialSent, "precondition: initial first-open must finish before injecting state")
        let identity = try await storage.initializeIdentities()

        let idfaPayload = try JSONSerialization.data(withJSONObject: [
            "installation_id": identity.installationID.uuidString.lowercased(),
            "install_epoch_id": identity.installEpochID.uuidString.lowercased(),
            "occurred_at": "2026-09-08T00:00:00.000Z",
            "app_version": "1.0",
            "coarse_context": [
                "country_code": "CH",
                "os_major": "16.4",
                "device_class": "phone",
                "locale": "en-CH"
            ],
            "consent": [
                "state": "measurement_granted",
                "policy_version": 1
            ],
            "idfa": idfa.uuidString.lowercased()
        ])
        // Ensure storage does not have a conflicting record from initial start
        try await storage.setFirstOpenBody(nil, installEpochID: nil, consent: nil)

        // Precondition: selectedFirstOpenBody holds an IDFA payload when tracking consent is withdrawn
        await runtime.setSelectedFirstOpenBodyForTesting((
            installEpochID: identity.installEpochID,
            consent: .measurementGranted,
            body: idfaPayload
        ))

        let firstOpenRequestsBefore = await transport.requests().filter {
            $0.url?.path.hasSuffix("/v1/ingest/first-open") == true
        }.count
        await runtime.submitFirstOpenForTesting()
        await runtime.shutdown()

        // 1. The transmitted payload on the wire must not re-select the forbidden IDFA payload.
        // The submit must have SENT something: `requests.last` would otherwise be the clean
        // first-open the start already put on the wire, and the assertion below would be vacuous.
        let requests = await transport.requests().filter {
            $0.url?.path.hasSuffix("/v1/ingest/first-open") == true
        }
        XCTAssertGreaterThan(requests.count, firstOpenRequestsBefore, "the submit must send a first-open request")
        let request = try XCTUnwrap(requests.last)
        let body = try gunzipStored(XCTUnwrap(request.httpBody))
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
        XCTAssertNil(
            json["idfa"],
            "the transmitted first-open payload must not contain idfa after the unauthorized payload was discarded"
        )

        // 2. selectedFirstOpenBody must not retain the unauthorized IDFA payload
        let selected = await runtime.selectedFirstOpenBodyForTesting()
        if let selectedBody = selected?.body {
            XCTAssertFalse(
                CoreRuntime.bodyCarriesIdfa(selectedBody),
                "selectedFirstOpenBody must not retain the unauthorized IDFA payload"
            )
        }
    }

    func testUnauthorizedIdfaPayloadResetsSelectedFirstOpenBodyToNilWhenConcurrentlyPersisted() async throws {
        let idfa = UUID(uuidString: "12121212-1212-4121-8121-121212121212")!
        let transport = StubTransport { _, _ in successResult() }
        let cleanPayload = try JSONSerialization.data(withJSONObject: [
            "installation_id": UUID().uuidString.lowercased(),
            "install_epoch_id": UUID().uuidString.lowercased(),
            "occurred_at": "2026-09-08T00:00:00.000Z",
            "app_version": "1.0",
            "coarse_context": [
                "country_code": "CH",
                "os_major": "16.4",
                "device_class": "phone",
                "locale": "en-CH"
            ],
            "consent": [
                "state": "measurement_granted",
                "policy_version": 1
            ]
        ])

        final class StorageBox: @unchecked Sendable {
            var storage: SDKStorage?
        }
        let box = StorageBox()
        let evidence = ConcurrentStorageEvidence {
            if let storage = box.storage, let id = try? await storage.initializeIdentities() {
                try? await storage.setFirstOpenBody(
                    cleanPayload,
                    installEpochID: id.installEpochID,
                    consent: .measurementGranted
                )
            }
        }

        let configuration = makeTestConfiguration(
            transport: transport,
            evidence: evidence,
            deviceEvidence: DeviceEvidence(idfa: nil, idfv: nil)
        )
        box.storage = configuration.storage
        let storage = configuration.storage
        let runtime = CoreRuntime(configuration: configuration)
        await runtime.start(apiKey: String(repeating: "k", count: 20), consent: .measurementGranted)
        let initialSent = await waitUntil {
            await transport.requests().contains { $0.url?.path.hasSuffix("/v1/ingest/first-open") == true }
        }
        XCTAssertTrue(initialSent, "precondition: initial first-open must finish before injecting state")
        let identity = try await storage.initializeIdentities()

        let idfaPayload = try JSONSerialization.data(withJSONObject: [
            "installation_id": identity.installationID.uuidString.lowercased(),
            "install_epoch_id": identity.installEpochID.uuidString.lowercased(),
            "occurred_at": "2026-09-08T00:00:00.000Z",
            "app_version": "1.0",
            "coarse_context": [
                "country_code": "CH",
                "os_major": "16.4",
                "device_class": "phone",
                "locale": "en-CH"
            ],
            "consent": [
                "state": "measurement_granted",
                "policy_version": 1
            ],
            "idfa": idfa.uuidString.lowercased()
        ])

        // Ensure storage does not have a conflicting record from initial start
        try await storage.setFirstOpenBody(nil, installEpochID: nil, consent: nil)

        // Precondition: selectedFirstOpenBody holds an IDFA payload when tracking consent is withdrawn
        await runtime.setSelectedFirstOpenBodyForTesting((
            installEpochID: identity.installEpochID,
            consent: .measurementGranted,
            body: idfaPayload
        ))

        await runtime.submitFirstOpenForTesting()
        await runtime.shutdown()

        // After the submit discards the unauthorized payload, selectedFirstOpenBody is reset to nil.
        let selected = await runtime.selectedFirstOpenBodyForTesting()
        XCTAssertNil(
            selected,
            "selectedFirstOpenBody must be reset to nil after discarding unauthorized IDFA payload"
        )
        // ...and the wire carried no idfa: clearing the selection AFTER sending it would pass the
        // line above and defeat the property this test is named for.
        for request in await transport.requests() where request.url?.path.hasSuffix("/v1/ingest/first-open") == true {
            let body = try gunzipStored(XCTUnwrap(request.httpBody))
            let json = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
            XCTAssertNil(json["idfa"], "an unauthorized idfa must never reach the wire")
        }
    }
}

/// Evidence that parks `appTransactionJWS` until released, and reports when `coarseContext()` --
/// the last synchronous call the first-open envelope makes before that suspension -- has run.
final class ConsentWindowEvidence: PlatformEvidenceProviding, @unchecked Sendable {
    private let lock = NSLock()
    private var continuations: [CheckedContinuation<Void, Never>] = []
    private var isReleased = false

    func appTransactionJWS() async -> String? {
        await withCheckedContinuation { continuation in
            lock.lock()
            if isReleased {
                lock.unlock()
                continuation.resume()
                return
            }
            continuations.append(continuation)
            lock.unlock()
        }
        return nil
    }

    func adServicesToken() async -> String? { nil }

    func coarseContext() -> CoarseContext {
        CoarseContext(countryCode: "CH", osMajor: "16.4", deviceClass: "phone", locale: "en-CH")
    }

    func appVersion() -> String { "1.2.3 (42)" }

    var envelopeReachedEvidenceSuspension: Bool {
        lock.lock()
        defer { lock.unlock() }
        return !continuations.isEmpty
    }

    func release() {
        lock.lock()
        isReleased = true
        let pending = continuations
        continuations.removeAll()
        lock.unlock()
        for continuation in pending { continuation.resume() }
    }
}

/// Evidence that executes an asynchronous closure during appTransactionJWS before returning nil,
/// allowing simulated concurrent storage writes during first-open evidence collection.
final class ConcurrentStorageEvidence: PlatformEvidenceProviding, @unchecked Sendable {
    private let onEvidence: @Sendable () async -> Void

    init(onEvidence: @escaping @Sendable () async -> Void) {
        self.onEvidence = onEvidence
    }

    func appTransactionJWS() async -> String? {
        await onEvidence()
        return nil
    }

    func adServicesToken() async -> String? { nil }

    func coarseContext() -> CoarseContext {
        CoarseContext(countryCode: "CH", osMajor: "16.4", deviceClass: "phone", locale: "en-CH")
    }

    func appVersion() -> String { "1.0" }
}

/// Gate used by deterministic tests to prove an enqueued operation has entered execution
/// and hold it until explicitly released.
final class TestQueueGate: @unchecked Sendable {
    private let lock = NSLock()
    private var startedContinuations: [CheckedContinuation<Void, Never>] = []
    private var releaseContinuations: [CheckedContinuation<Void, Never>] = []
    private var hasStarted = false
    private var isReleased = false

    func enter() async {
        await withTaskCancellationHandler {
            await withCheckedContinuation { cont in
                lock.lock()
                if isReleased {
                    hasStarted = true
                    let started = startedContinuations
                    startedContinuations.removeAll()
                    lock.unlock()
                    for s in started { s.resume() }
                    cont.resume()
                    return
                }
                releaseContinuations.append(cont)
                hasStarted = true
                let started = startedContinuations
                startedContinuations.removeAll()
                lock.unlock()
                for s in started { s.resume() }
            }
        } onCancel: {
            release()
        }
    }

    func waitStarted() async {
        await withCheckedContinuation { cont in
            lock.lock()
            if hasStarted {
                lock.unlock()
                cont.resume()
                return
            }
            startedContinuations.append(cont)
            lock.unlock()
        }
    }

    func release() {
        lock.lock()
        isReleased = true
        hasStarted = true
        let toRelease = releaseContinuations
        releaseContinuations.removeAll()
        let toStart = startedContinuations
        startedContinuations.removeAll()
        lock.unlock()
        for r in toRelease { r.resume() }
        for s in toStart { s.resume() }
    }
}

final class TestFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false

    var isSet: Bool {
        lock.lock()
        defer { lock.unlock() }
        return flag
    }

    func set() {
        lock.lock()
        flag = true
        lock.unlock()
    }
}

final class TestPollCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    func next() -> Int {
        lock.lock()
        defer { lock.unlock() }
        count += 1
        return count
    }
}


// MARK: - Consumer Compile Verification

/// Ordinary import-only consumer compile declarations verifying that old function references,
/// new two-argument references, and direct zero-argument / one-argument / explicit nil / queueBound
/// call shapes compile unambiguously.
private enum ConsumerCompileDeclarations {
    static func verifyFunctionReferences() {
        // Old 1-argument function references
        let _: (Duration) async -> AttributionResult = AttriKit.attribution(timeout:)
        let _: (Duration) async -> [String: String] = AttriKit.placementParameters(timeout:)

        // New 2-argument function references
        let _: (Duration, Duration?) async -> AttributionResult = AttriKit.attribution(timeout:queueTimeout:)
        let _: (Duration, Duration?) async -> AttributionResult = AttriKit.attribution(timeout:queueBound:)
        let _: (Duration, Duration?) async -> [String: String] = AttriKit.placementParameters(timeout:queueTimeout:)
        let _: (Duration, Duration?) async -> [String: String] = AttriKit.placementParameters(timeout:queueBound:)
    }

    static func verifyCallShapes() async {
        // Direct zero-argument calls
        _ = await AttriKit.attribution()
        _ = await AttriKit.placementParameters()

        // Direct one-argument calls
        _ = await AttriKit.attribution(timeout: .seconds(2))
        _ = await AttriKit.placementParameters(timeout: .seconds(2))

        // Direct explicit nil calls
        _ = await AttriKit.attribution(timeout: .seconds(2), queueTimeout: nil)
        _ = await AttriKit.attribution(queueTimeout: nil)
        _ = await AttriKit.placementParameters(timeout: .seconds(2), queueTimeout: nil)
        _ = await AttriKit.placementParameters(queueTimeout: nil)

        // Direct queueBound calls
        _ = await AttriKit.attribution(timeout: .seconds(2), queueBound: nil)
        _ = await AttriKit.attribution(queueBound: nil)
        _ = await AttriKit.attribution(timeout: .seconds(2), queueBound: .seconds(1))
        _ = await AttriKit.attribution(queueBound: .seconds(1))
        _ = await AttriKit.placementParameters(timeout: .seconds(2), queueBound: nil)
        _ = await AttriKit.placementParameters(queueBound: nil)
        _ = await AttriKit.placementParameters(timeout: .seconds(2), queueBound: .seconds(1))
        _ = await AttriKit.placementParameters(queueBound: .seconds(1))
    }
}
