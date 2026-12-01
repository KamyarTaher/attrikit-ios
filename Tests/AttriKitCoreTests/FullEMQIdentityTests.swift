import CryptoKit
import Foundation
import XCTest
@testable import AttriKitCore

final class FullEMQIdentityTests: XCTestCase {
    override func tearDown() {
        FunnelIdentity.localeCountryCodeOverrideForTesting = nil
        super.tearDown()
    }

    private func expectedSHA256(_ value: String) -> String {
        SHA256.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    func testMultiCountryLocalPhoneNormalizationMatchesMetaAndE164Vectors() {
        let cases: [(country: String, input: String, expectedE164: String)] = [
            // Trunk-0 countries (drop single leading 0, prepend cc)
            ("CH", "079 123 45 67", "+41791234567"),
            ("FR", "06 12 34 56 78", "+33612345678"),
            ("GB", "07911 123456", "+447911123456"),
            ("DE", "0170 1234567", "+491701234567"),
            ("JP", "090-1234-5678", "+819012345678"),
            ("AU", "0412 345 678", "+61412345678"),
            ("BR", "011 98765-4321", "+5511987654321"),
            ("IN", "098765 43210", "+919876543210"),
            ("NL", "06 12345678", "+31612345678"),
            ("BE", "0470 12 34 56", "+32470123456"),
            ("AT", "0664 1234567", "+436641234567"),
            ("SE", "070-123 45 67", "+46701234567"),
            ("KR", "010-1234-5678", "+821012345678"),
            // Trunk-0 kept countries (IT / SM / VA)
            ("IT", "02 1234 5678", "+390212345678"),
            ("SM", "0549 881111", "+3780549881111"),
            ("VA", "06 6988 1234", "+390669881234"),
            // NANP (cc == "1", 10 digits)
            ("US", "(415) 555-2671", "+14155552671"),
            ("US", "1-415-555-2671", "+14155552671"),
            ("CA", "514.555.0199", "+15145550199"),
            // No-trunk-prefix countries including national numbers starting with their own calling code
            ("IT", "347 123 4567", "+393471234567"),
            ("IT", "392 123 4567", "+393921234567"),
            ("IT", "39 392 123 4567", "+393921234567"),
            ("NO", "471 23 456", "+4747123456"),
            ("DK", "45 87 12 34", "+4545871234"),
            ("SG", "6595 6868", "+6565956868"),
            ("HK", "9123 4567", "+85291234567"),
            ("PL", "48 360 12 34", "+48483601234"),
            ("ES", "612 34 56 78", "+34612345678"),
            ("ES", "34 612 34 56 78", "+34612345678"),
            ("PT", "912 345 678", "+351912345678"),
            ("CZ", "601 123 456", "+420601123456"),
            ("GR", "691 234 5678", "+306912345678"),
            ("LU", "621 123 456", "+352621123456"),
            ("MT", "7912 3456", "+35679123456"),
            ("CY", "9912 3456", "+35799123456"),
            ("IS", "612 3456", "+3546123456"),
            ("EE", "5123 4567", "+37251234567"),
            ("MX", "55 1234 5678", "+525512345678"),
            ("MX", "52 55 1234 5678", "+525512345678"),
            // Explicit international overrides local default country
            ("US", "+33 6 12 34 56 78", "+33612345678"),
            ("US", "0033 6 12 34 56 78", "+33612345678"),
            ("US", "41 79 123 45 67", "+41791234567"),
        ]

        for entry in cases {
            let normalized = FunnelIdentity.normalizedPhone(entry.input, defaultCountryCode: entry.country)
            XCTAssertEqual(normalized, entry.expectedE164, "[\(entry.country)] \(entry.input)")

            let identity = FunnelIdentity(phone: entry.input, defaultCountryCode: entry.country)
            XCTAssertEqual(identity.phoneHash, expectedSHA256(entry.expectedE164), "E.164 hash [\(entry.country)] \(entry.input)")
            let digitsOnly = String(entry.expectedE164.dropFirst())
            XCTAssertEqual(identity.phoneDigitsHash, expectedSHA256(digitsOnly), "digits hash [\(entry.country)] \(entry.input)")
        }
    }

    func testPhoneRejectsMalformedAndAmbiguousDoubleZeroForms() {
        XCTAssertNil(FunnelIdentity.normalizedPhone("+0041791234567", defaultCountryCode: "CH"))
        XCTAssertNil(FunnelIdentity.normalizedPhone("(00) 41 79 123 45 67", defaultCountryCode: "CH"))
        XCTAssertNil(FunnelIdentity.normalizedPhone("00012345678", defaultCountryCode: "CH"))
        XCTAssertNil(FunnelIdentity.normalizedPhone("079 123 45 67", defaultCountryCode: "ZZ"))
        XCTAssertNil(FunnelIdentity.normalizedPhone("+1234567", defaultCountryCode: "US"))
        XCTAssertNil(FunnelIdentity.normalizedPhone("+1234567890123456", defaultCountryCode: "US"))
        XCTAssertNil(FunnelIdentity.normalizedPhone("   ", defaultCountryCode: "US"))
    }

    func testLocaleCountryCodeFallbackWhenDefaultCountryOmitted() {
        FunnelIdentity.localeCountryCodeOverrideForTesting = "CH"
        XCTAssertEqual(FunnelIdentity.normalizedPhone("079 123 45 67"), "+41791234567")

        FunnelIdentity.localeCountryCodeOverrideForTesting = "US"
        XCTAssertEqual(FunnelIdentity.normalizedPhone("(415) 555-2671"), "+14155552671")

        // Explicit defaultCountryCode wins over locale.
        XCTAssertEqual(FunnelIdentity.normalizedPhone("06 12 34 56 78", defaultCountryCode: "fr"), "+33612345678")
    }

    func testNameNormalizationStripsLatinDiacriticsAndPreservesNonLatinScripts() {
        let cases: [(input: String, expected: String)] = [
            ("  Émilie  ", "emilie"),
            ("e\u{0301}milie", "emilie"),
            ("Jean-Paul", "jeanpaul"),
            ("O'Connor", "oconnor"),
            ("Nguyễn", "nguyen"),
            ("François-Xavier", "francoisxavier"),
            ("김철수", "김철수"),
            ("ジロー", "ジロー"),
            ("张伟", "张伟"),
            ("محمد", "محمد"),
            ("Йован", "йован"),
            ("  Йован 2nd! ", "йованnd"),
            ("Jean-\u{0301}", "jean"),
            ("a \u{0301}", "a"),
            ("सीता", "सीता"),
            ("ผู้หญิง", "ผู้หญิง"),
        ]
        for entry in cases {
            let normalized = FunnelIdentity.normalizedName(entry.input)
            XCTAssertEqual(normalized, entry.expected, "name: \(entry.input)")
            let id = FunnelIdentity(firstName: entry.input, lastName: entry.input)
            XCTAssertEqual(id.firstNameHash, expectedSHA256(entry.expected))
            XCTAssertEqual(id.lastNameHash, expectedSHA256(entry.expected))
        }
        // Known exact SHA-256 vector for "emilie"
        XCTAssertEqual(
            FunnelIdentity(firstName: "Émilie").firstNameHash,
            expectedSHA256("emilie")
        )
        for empty in ["", "   ", "---", "12345", "!@#$", "\u{0301}", "--- \u{0301}", "123\u{0301}", "\u{093E}"] {
            XCTAssertNil(FunnelIdentity.normalizedName(empty), empty)
        }
    }

    func testDateOfBirthValidationAndLeapYearRules() {
        XCTAssertEqual(FunnelIdentity.normalizedDateOfBirth("1990-05-14"), "19900514")
        XCTAssertEqual(FunnelIdentity.normalizedDateOfBirth(" 1990/05/14 "), "19900514")
        XCTAssertEqual(FunnelIdentity.normalizedDateOfBirth("19900514"), "19900514")
        XCTAssertEqual(FunnelIdentity.normalizedDateOfBirth("2000-02-29"), "20000229")
        XCTAssertEqual(FunnelIdentity.normalizedDateOfBirth("2024-02-29"), "20240229")
        XCTAssertEqual(FunnelIdentity.normalizedDateOfBirth("1900-01-01"), "19000101")
        XCTAssertEqual(FunnelIdentity.normalizedDateOfBirth("2100-12-31"), "21001231")

        let id = FunnelIdentity(dateOfBirth: "2000-02-29")
        XCTAssertEqual(id.dobHash, expectedSHA256("20000229"))

        let invalidDates = [
            "1990-02-30",
            "1900-02-29",
            "2100-02-29",
            "2023-02-29",
            "1990-04-31",
            "1990-13-01",
            "1990-00-10",
            "1990-01-00",
            "1899-12-31",
            "2101-01-01",
            "1990-05/14",
            "90-05-14",
            "1990-5-4",
            "not-a-date",
            "",
        ]
        for invalid in invalidDates {
            XCTAssertNil(FunnelIdentity.normalizedDateOfBirth(invalid), invalid)
            XCTAssertNil(FunnelIdentity(dateOfBirth: invalid).dobHash, invalid)
        }
    }

    func testGenderNormalization() {
        XCTAssertEqual(FunnelIdentity.normalizedGender("m"), "m")
        XCTAssertEqual(FunnelIdentity.normalizedGender(" M "), "m")
        XCTAssertEqual(FunnelIdentity.normalizedGender("male"), "m")
        XCTAssertEqual(FunnelIdentity.normalizedGender("MALE"), "m")
        XCTAssertEqual(FunnelIdentity.normalizedGender("f"), "f")
        XCTAssertEqual(FunnelIdentity.normalizedGender(" F "), "f")
        XCTAssertEqual(FunnelIdentity.normalizedGender("female"), "f")
        XCTAssertEqual(FunnelIdentity.normalizedGender("Female"), "f")
        for invalid in ["", " ", "x", "other", "non-binary", "man", "woman"] {
            XCTAssertNil(FunnelIdentity.normalizedGender(invalid), invalid)
        }
    }

    func testFunnelIdentityIsEmptyChecksAllSevenFields() {
        XCTAssertTrue(FunnelIdentity().isEmpty)
        let hash = String(repeating: "a", count: 64)
        XCTAssertFalse(FunnelIdentity(emailHash: hash, phoneHash: nil).isEmpty)
        XCTAssertFalse(FunnelIdentity(emailHash: nil, phoneHash: hash).isEmpty)
        XCTAssertFalse(FunnelIdentity(emailHash: nil, phoneHash: nil, phoneDigitsHash: hash).isEmpty)
        XCTAssertFalse(FunnelIdentity(emailHash: nil, phoneHash: nil, firstNameHash: hash).isEmpty)
        XCTAssertFalse(FunnelIdentity(emailHash: nil, phoneHash: nil, lastNameHash: hash).isEmpty)
        XCTAssertFalse(FunnelIdentity(emailHash: nil, phoneHash: nil, dobHash: hash).isEmpty)
        XCTAssertFalse(FunnelIdentity(emailHash: nil, phoneHash: nil, gender: "f").isEmpty)
    }

    func testRuntimeMergesPersistsResendsOnChangeAndClearsOnConsentWithdrawalAndDeletion() async throws {
        let suiteName = "io.attrikit.test.full-emq.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let storage = SDKStorage(
            defaults: SDKStorage.Defaults(value: defaults),
            keychain: MemoryKeychain(),
            directory: nil
        )
        let transport = FullEMQStubTransport()

        let config = AttriKitTestingConfiguration(
            baseURL: URL(string: "https://ingest.attrikit.test")!,
            transport: transport,
            storage: storage,
            evidence: FullEMQStubEvidence(),
            deviceEvidence: { DeviceEvidence(idfa: nil, idfv: nil) },
            now: { Date(timeIntervalSince1970: 1_780_000_000) }
        )

        await AttriKit.configureForTesting(config)
        AttriKit.start(apiKey: String(repeating: "k", count: 24), consent: .measurementGranted)
        _ = await AttriKit.attribution(timeout: .seconds(1))

        // Step 1: set email + local Swiss phone
        AttriKit.setFunnelIdentity(
            email: "Emilie@Example.COM",
            phone: "079 123 45 67",
            defaultCountryCode: "CH"
        )
        let firstIdentify = await waitUntilEMQ {
            await transport.identifyBodies().count == 1
        }
        XCTAssertTrue(firstIdentify)

        // Step 2: identical call does NOT resend
        AttriKit.setFunnelIdentity(
            email: "emilie@example.com",
            phone: "+41 79 123 45 67"
        )
        // Drain queue via installID()
        _ = await AttriKit.installID()
        let countAfterDuplicate = await transport.identifyBodies().count
        XCTAssertEqual(countAfterDuplicate, 1)

        // Step 3: add firstName, lastName, DOB, gender -> merges with persisted email/phone and sends all 7 fields!
        AttriKit.setFunnelIdentity(
            firstName: "Émilie",
            lastName: "O'Connor",
            dateOfBirth: "1992-07-19",
            gender: "female"
        )
        let secondIdentify = await waitUntilEMQ {
            await transport.identifyBodies().count == 2
        }
        XCTAssertTrue(secondIdentify)

        let identifyBodies = await transport.identifyBodies()
        let mergedPayload = try XCTUnwrap(identifyBodies.last)
        XCTAssertEqual(mergedPayload["email_hash"] as? String, expectedSHA256("emilie@example.com"))
        XCTAssertEqual(mergedPayload["phone_hash"] as? String, expectedSHA256("+41791234567"))
        XCTAssertEqual(mergedPayload["phone_digits_hash"] as? String, expectedSHA256("41791234567"))
        XCTAssertEqual(mergedPayload["first_name_hash"] as? String, expectedSHA256("emilie"))
        XCTAssertEqual(mergedPayload["last_name_hash"] as? String, expectedSHA256("oconnor"))
        XCTAssertEqual(mergedPayload["dob_hash"] as? String, expectedSHA256("19920719"))
        XCTAssertEqual(mergedPayload["gender"] as? String, "f")

        // Verify raw PII was never persisted to UserDefaults (decode the JSON blob directly)
        let persistedData = try XCTUnwrap(defaults.data(forKey: "io.attrikit.funnel-identity"))
        let persistedJSON = try XCTUnwrap(String(data: persistedData, encoding: .utf8))
        for rawPII in [
            "Emilie@Example.COM",
            "emilie@example.com",
            "079 123 45 67",
            "+41791234567",
            "41791234567",
            "Émilie",
            "emilie",
            "O'Connor",
            "oconnor",
            "1992-07-19",
            "19920719",
        ] {
            XCTAssertFalse(persistedJSON.contains(rawPII), "persisted funnel JSON leaked raw PII: \(rawPII)")
        }

        // Step 4: relaunch runtime using same storage -> persisted funnel identity survives and merges
        let relaunchTransport = FullEMQStubTransport()
        let relaunchConfig = AttriKitTestingConfiguration(
            baseURL: URL(string: "https://ingest.attrikit.test")!,
            transport: relaunchTransport,
            storage: storage,
            evidence: FullEMQStubEvidence(),
            deviceEvidence: { DeviceEvidence(idfa: nil, idfv: nil) },
            now: { Date(timeIntervalSince1970: 1_780_000_100) }
        )
        await AttriKit.configureForTesting(relaunchConfig)
        AttriKit.start(apiKey: String(repeating: "k", count: 24), consent: .measurementGranted)
        _ = await AttriKit.attribution(timeout: .seconds(1))

        AttriKit.setFunnelIdentity(firstName: "Jean-Paul")
        let relaunchIdentify = await waitUntilEMQ {
            await relaunchTransport.identifyBodies().count == 1
        }
        XCTAssertTrue(relaunchIdentify)
        let relaunchBodies = await relaunchTransport.identifyBodies()
        let relaunchPayload = try XCTUnwrap(relaunchBodies.last)
        XCTAssertEqual(relaunchPayload["email_hash"] as? String, expectedSHA256("emilie@example.com"))
        XCTAssertEqual(relaunchPayload["first_name_hash"] as? String, expectedSHA256("jeanpaul"))
        XCTAssertEqual(relaunchPayload["last_name_hash"] as? String, expectedSHA256("oconnor"))

        // Step 5: consent revocation clears stored funnel identity
        AttriKit.setConsent(.revoked)
        _ = await AttriKit.installID()
        let storedAfterRevoke = await storage.storedFunnelIdentity()
        XCTAssertTrue(storedAfterRevoke.isEmpty)

        // Step 6: re-grant, store again, and verify deleteData() clears it too
        AttriKit.setConsent(.measurementGranted)
        _ = await AttriKit.attribution(timeout: .seconds(1))
        AttriKit.setFunnelIdentity(firstName: "Émilie", dateOfBirth: "2000-02-29", gender: "f")
        _ = await AttriKit.installID()
        let storedBeforeDelete = await storage.storedFunnelIdentity()
        XCTAssertFalse(storedBeforeDelete.isEmpty)

        try await AttriKit.deleteData()
        let storedAfterDelete = await storage.storedFunnelIdentity()
        XCTAssertTrue(storedAfterDelete.isEmpty)
    }

    func testPreStartSetFunnelIdentityOnRelaunchPreservesLaunch1HashesWithAndWithoutPreStartConsent() async throws {
        for callSetConsentBeforeStart in [false, true] {
            let suiteName = "io.attrikit.test.full-emq.prestart.\(UUID().uuidString)"
            let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
            defer { defaults.removePersistentDomain(forName: suiteName) }
            let keychain = MemoryKeychain()
            let storage = SDKStorage(
                defaults: SDKStorage.Defaults(value: defaults),
                keychain: keychain,
                directory: nil
            )
            let apiKey = String(repeating: "k", count: 24)

            // Launch 1: persist email + phone
            let launch1Transport = FullEMQStubTransport()
            await AttriKit.configureForTesting(AttriKitTestingConfiguration(
                baseURL: URL(string: "https://ingest.attrikit.test")!,
                transport: launch1Transport,
                storage: storage,
                evidence: FullEMQStubEvidence(),
                deviceEvidence: { DeviceEvidence(idfa: nil, idfv: nil) },
                now: { Date(timeIntervalSince1970: 1_780_000_000) }
            ))
            AttriKit.start(apiKey: apiKey, consent: .measurementGranted)
            _ = await AttriKit.attribution(timeout: .seconds(1))
            AttriKit.setFunnelIdentity(email: "emilie@example.com", phone: "079 123 45 67", defaultCountryCode: "CH")
            let launch1Delivered = await waitUntilEMQ { await launch1Transport.identifyBodies().count == 1 }
            XCTAssertTrue(launch1Delivered)

            // Launch 2: call setFunnelIdentity BEFORE start(...) — must merge with Launch 1's stored hashes
            let launch2Transport = FullEMQStubTransport()
            await AttriKit.configureForTesting(AttriKitTestingConfiguration(
                baseURL: URL(string: "https://ingest.attrikit.test")!,
                transport: launch2Transport,
                storage: storage,
                evidence: FullEMQStubEvidence(),
                deviceEvidence: { DeviceEvidence(idfa: nil, idfv: nil) },
                now: { Date(timeIntervalSince1970: 1_780_000_100) }
            ))
            if callSetConsentBeforeStart {
                AttriKit.setConsent(.measurementGranted)
            }
            AttriKit.setFunnelIdentity(firstName: "Émilie")
            AttriKit.start(apiKey: apiKey, consent: .measurementGranted)

            let launch2Delivered = await waitUntilEMQ { await launch2Transport.identifyBodies().count == 1 }
            XCTAssertTrue(launch2Delivered, "callSetConsentBeforeStart=\(callSetConsentBeforeStart)")
            let launch2Bodies = await launch2Transport.identifyBodies()
            let launch2Payload = try XCTUnwrap(launch2Bodies.last)
            XCTAssertEqual(launch2Payload["email_hash"] as? String, expectedSHA256("emilie@example.com"))
            XCTAssertEqual(launch2Payload["phone_hash"] as? String, expectedSHA256("+41791234567"))
            XCTAssertEqual(launch2Payload["phone_digits_hash"] as? String, expectedSHA256("41791234567"))
            XCTAssertEqual(launch2Payload["first_name_hash"] as? String, expectedSHA256("emilie"))
        }
    }

    func testPreStartSetFunnelIdentityStillDeliversViaIdentifyAfterFirstOpen409OnConsentChange() async throws {
        let suiteName = "io.attrikit.test.full-emq.409.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let keychain = MemoryKeychain()
        let storage = SDKStorage(
            defaults: SDKStorage.Defaults(value: defaults),
            keychain: keychain,
            directory: nil
        )
        let apiKey = String(repeating: "k", count: 24)

        // Launch 1: register under .measurementGranted and store email
        let launch1Transport = FullEMQStubTransport()
        await AttriKit.configureForTesting(AttriKitTestingConfiguration(
            baseURL: URL(string: "https://ingest.attrikit.test")!,
            transport: launch1Transport,
            storage: storage,
            evidence: FullEMQStubEvidence(),
            deviceEvidence: { DeviceEvidence(idfa: nil, idfv: nil) },
            now: { Date(timeIntervalSince1970: 1_780_000_000) }
        ))
        AttriKit.start(apiKey: apiKey, consent: .measurementGranted)
        _ = await AttriKit.attribution(timeout: .seconds(1))
        AttriKit.setFunnelIdentity(email: "jane@example.com")
        let launch1Delivered = await waitUntilEMQ { await launch1Transport.identifyBodies().count == 1 }
        XCTAssertTrue(launch1Delivered)

        // Launch 2: pre-start setFunnelIdentity(firstName: "Jane") + start with .trackingGranted;
        // server responds 409 to first-open because the epoch already exists with the older consent.
        let launch2Transport = FullEMQStubTransport(firstOpenStatusCode: 409)
        await AttriKit.configureForTesting(AttriKitTestingConfiguration(
            baseURL: URL(string: "https://ingest.attrikit.test")!,
            transport: launch2Transport,
            storage: storage,
            evidence: FullEMQStubEvidence(),
            deviceEvidence: { DeviceEvidence(idfa: nil, idfv: nil) },
            now: { Date(timeIntervalSince1970: 1_780_000_200) }
        ))
        AttriKit.setFunnelIdentity(firstName: "Jane")
        AttriKit.start(apiKey: apiKey, consent: .trackingGranted)

        let launch2Delivered = await waitUntilEMQ { await launch2Transport.identifyBodies().count >= 1 }
        XCTAssertTrue(launch2Delivered)
        let launch2Bodies = await launch2Transport.identifyBodies()
        let launch2Payload = try XCTUnwrap(launch2Bodies.last)
        XCTAssertEqual(launch2Payload["email_hash"] as? String, expectedSHA256("jane@example.com"))
        XCTAssertEqual(launch2Payload["first_name_hash"] as? String, expectedSHA256("jane"))
    }
}

private final class FullEMQStubTransport: HTTPTransport, @unchecked Sendable {
    private let lock = NSLock()
    private let firstOpenStatusCode: Int
    private var capturedIdentify: [[String: Any]] = []

    init(firstOpenStatusCode: Int = 202) {
        self.firstOpenStatusCode = firstOpenStatusCode
    }

    func send(_ request: URLRequest) async throws -> HTTPResult {
        let path = request.url?.path ?? ""
        if path.hasSuffix("/v1/ingest/identify"), let body = request.httpBody {
            let decodedData = gunzipIfNeeded(body)
            if let obj = try? JSONSerialization.jsonObject(with: decodedData) as? [String: Any] {
                lock.lock()
                capturedIdentify.append(obj)
                lock.unlock()
            }
            return HTTPResult(statusCode: 200, data: Data(#"{"status":"accepted","updated":true}"#.utf8), headers: [:])
        }
        if path.hasSuffix("/v1/ingest/first-open") {
            let body = firstOpenStatusCode == 409
                ? Data(#"{"error":"idempotency_conflict"}"#.utf8)
                : Data(#"{"status":"accepted"}"#.utf8)
            return HTTPResult(statusCode: firstOpenStatusCode, data: body, headers: [:])
        }
        if path.contains("/v1/attribution/") {
            return HTTPResult(
                statusCode: 200,
                data: Data(#"{"status":"final","method":"organic","finality":"final","policy_version":1,"attribution_status":"organic"}"#.utf8),
                headers: [:]
            )
        }
        return HTTPResult(statusCode: 200, data: Data(#"{"status":"ok"}"#.utf8), headers: [:])
    }

    func identifyBodies() async -> [[String: Any]] {
        lock.lock()
        defer { lock.unlock() }
        return capturedIdentify
    }

    private func gunzipIfNeeded(_ data: Data) -> Data {
        guard data.count >= 2, data[0] == 0x1f, data[1] == 0x8b else { return data }
        return (try? gunzipStored(data)) ?? data
    }
}

private struct FullEMQStubEvidence: PlatformEvidenceProviding {
    func appTransactionJWS() async -> String? { nil }
    func adServicesToken() async -> String? { nil }
    func coarseContext() -> CoarseContext {
        CoarseContext(countryCode: "CH", osMajor: "18.0", deviceClass: "phone", locale: "fr-CH")
    }
    func appVersion() -> String { "2.7.2" }
}

private func waitUntilEMQ(
    timeout: Duration = .seconds(2),
    condition: @escaping @Sendable () async -> Bool
) async -> Bool {
    let deadline = ContinuousClock.now.advanced(by: timeout)
    while ContinuousClock.now < deadline {
        if await condition() { return true }
        try? await Task.sleep(for: .milliseconds(20))
    }
    return await condition()
}
