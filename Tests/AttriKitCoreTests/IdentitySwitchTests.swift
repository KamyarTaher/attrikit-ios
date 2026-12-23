import Foundation
import XCTest
@testable import AttriKitCore

/// Two people on one phone: B's user id must never leave with the hashes A supplied, whether or not
/// the app calls a reset, and an app that links hashes to an id in either order must lose nothing.
final class IdentitySwitchTests: XCTestCase {
    private let apiKey = String(repeating: "k", count: 24)
    private let emailA = FunnelIdentity(email: "a@example.com", phone: "+41791234567", firstName: "Anna")
    private let emailB = FunnelIdentity(email: "b@example.com")

    /// The connection of a phone: down, every request fails without an answer.
    private final class Network: @unchecked Sendable {
        private let lock = NSLock()
        private var down = false
        private var refused: Set<String> = []
        private var deleting: (@Sendable () async -> Void)?
        /// What the host does while a deletion request is out.
        var duringDeletion: (@Sendable () async -> Void)? {
            get { lock.withLock { deleting } }
            set { lock.withLock { deleting = newValue } }
        }
        var isDown: Bool {
            get { lock.withLock { down } }
            set { lock.withLock { down = newValue } }
        }
        /// Routes, by their last component, that answer 503.
        var refusing: Set<String> {
            get { lock.withLock { refused } }
            set { lock.withLock { refused = newValue } }
        }
    }

    /// Stops the storage actor at the first read of `key` until `resume()`, so that a call of the host
    /// lands exactly there.
    private final class PausingDefaults: UserDefaults, @unchecked Sendable {
        private let lock = NSLock()
        private var pausesAt: String?
        private var isPaused = false
        private let gate = DispatchSemaphore(value: 0)
        var paused: Bool { lock.withLock { isPaused } }
        func pause(at key: String) { lock.withLock { pausesAt = key } }
        func resume() { gate.signal() }

        private func reached(_ key: String) {
            let stops = lock.withLock {
                guard pausesAt == key else { return false }
                pausesAt = nil
                isPaused = true
                return true
            }
            if stops { _ = gate.wait(timeout: .now() + 10) }
        }

        override func string(forKey key: String) -> String? { reached(key); return super.string(forKey: key) }
        override func data(forKey key: String) -> Data? { let data = super.data(forKey: key); reached(key); return data }
    }

    private struct Phone {
        let network = Network()
        let transport: StubTransport
        let defaults: PausingDefaults
        let keychain: MemoryKeychain
        let directory: URL

        init() {
            transport = StubTransport { [network] request, _ in
                if network.isDown { throw URLError(.notConnectedToInternet) }
                if request.url?.lastPathComponent == "delete" { await network.duringDeletion?() }
                return successResult(status: network.refusing.contains(request.url?.lastPathComponent ?? "") ? 503 : 200)
            }
            defaults = PausingDefaults(suiteName: "IdentitySwitch.\(UUID())")!
            keychain = MemoryKeychain()
            directory = FileManager.default.temporaryDirectory.appendingPathComponent("IdentitySwitch-\(UUID())")
        }

        /// A new process on the same phone, `later` past the retries an earlier one scheduled.
        func launch(later: TimeInterval = 0, idfv: UUID? = nil) -> CoreRuntime {
            CoreRuntime(configuration: makeTestConfiguration(
                transport: transport, keychain: keychain, defaults: defaults, directory: directory,
                deviceEvidence: DeviceEvidence(idfa: nil, idfv: idfv), now: { Date().addingTimeInterval(later) }
            ))
        }

        /// Everything raised before `name` has left once its batch has.
        func deliver(_ name: String, from runtime: CoreRuntime) async throws {
            await runtime.track(try AttriKitEvent(name), properties: [:])
            let arrived = await waitUntil(timeout: .seconds(20)) {
                (try? await bodies(of: "events:batch").contains { "\($0)".contains(name) }) == true
            }
            XCTAssertTrue(arrived, "\(name) never left")
        }

        func identifies() async throws -> [[String: Any]] { try await bodies(of: "/v1/ingest/identify") }

        func bodies(of path: String) async throws -> [[String: Any]] {
            try await transport.requests()
                .filter { $0.url?.path.hasSuffix(path) == true }
                .map { try XCTUnwrap(JSONSerialization.jsonObject(with: gunzipStored(XCTUnwrap($0.httpBody))) as? [String: Any]) }
        }

        /// What the server was told about one user id, over every identify that carried it.
        func hashes(sentWith userID: String) async throws -> Set<String> {
            let keys = ["email_hash", "phone_hash", "phone_digits_hash", "first_name_hash", "last_name_hash", "dob_hash", "gender"]
            return try await identifies()
                .filter { $0["customer_user_id"] as? String == userID }
                .reduce(into: []) { found, body in found.formUnion(keys.compactMap { body[$0] as? String }) }
        }
    }

    private func values(_ identity: FunnelIdentity) -> Set<String> {
        Set([identity.emailHash, identity.phoneHash, identity.phoneDigitsHash, identity.firstNameHash].compactMap { $0 })
    }

    private func started(_ phone: Phone) async -> CoreRuntime {
        let runtime = phone.launch()
        await runtime.start(apiKey: apiKey, consent: .measurementGranted)
        // The first-open's answer carries the attribution, so an answer means it is registered and
        // every identify below leaves at once instead of being deferred.
        _ = await runtime.attribution(timeout: .seconds(5))
        return runtime
    }

    func testANewUserIDNeverTravelsWithThePreviousUsersHashes() async throws {
        let phone = Phone()
        let runtime = await started(phone)
        await runtime.setUserID("user-a")
        await runtime.setFunnelIdentity(emailA)
        let sentA = try await phone.hashes(sentWith: "user-a")
        XCTAssertEqual(sentA, values(emailA), "control: A's hashes go out with A's id")

        await runtime.setUserID("user-b")
        let beforeB = try await phone.hashes(sentWith: "user-b")
        XCTAssertEqual(beforeB, [], "B's id left with A's hashes")
        await runtime.setFunnelIdentity(emailB)
        let sentB = try await phone.hashes(sentWith: "user-b")
        XCTAssertEqual(sentB, values(emailB), "B's id must carry B's hashes only")
        await runtime.shutdown()
    }

    func testSignOutWithNilThenAnotherUserSignsIn() async throws {
        for signOut in [nil, ""] as [String?] {
            let phone = Phone()
            let runtime = await started(phone)
            await runtime.setUserID("user-a")
            await runtime.setFunnelIdentity(emailA)
            await runtime.setUserID(signOut)
            await runtime.setUserID("user-b")
            let sentB = try await phone.hashes(sentWith: "user-b")
            XCTAssertEqual(sentB, [], "sign-out with \(signOut ?? "nil") let A's hashes reach B")
            await runtime.shutdown()
        }
    }

    func testHashesSuppliedAfterASignOutBelongToTheNextPerson() async throws {
        let phone = Phone()
        let runtime = await started(phone)
        await runtime.setUserID("user-a")
        await runtime.setFunnelIdentity(emailA)
        await runtime.setUserID(nil)
        // B types an email before the app knows B's id: A's phone and name must not stay beside it.
        await runtime.setFunnelIdentity(emailB)
        await runtime.setUserID("user-b")
        let sentB = try await phone.hashes(sentWith: "user-b")
        XCTAssertEqual(sentB, values(emailB))
        await runtime.shutdown()
    }

    func testTheSwitchHoldsAcrossALaunch() async throws {
        let phone = Phone()
        let first = await started(phone)
        await first.setUserID("user-a")
        await first.setFunnelIdentity(emailA)
        await first.setUserID(nil)
        await first.shutdown()

        // B signs in at the next launch, with the id set before start as the docs allow.
        let second = phone.launch()
        await second.setUserID("user-b")
        await second.start(apiKey: apiKey, consent: .measurementGranted)
        let sent = await waitUntil { (try? await phone.identifies().contains { $0["customer_user_id"] as? String == "user-b" }) == true }
        XCTAssertTrue(sent, "control: B's identify must leave")
        let sentB = try await phone.hashes(sentWith: "user-b")
        XCTAssertEqual(sentB, [])
        await second.shutdown()
    }

    func testHashesStoredByAnOlderVersionBelongToTheUserStoredBesideThem() async throws {
        let phone = Phone()
        // What 2.8.0 leaves on disk: the id and the hashes, with nothing linking them.
        phone.defaults.set("user-a", forKey: "io.attrikit.user-id")
        phone.defaults.set(try JSONEncoder().encode(emailA), forKey: "io.attrikit.funnel-identity")
        let runtime = await started(phone)
        await runtime.setUserID("user-b")
        let sentB = try await phone.hashes(sentWith: "user-b")
        XCTAssertEqual(sentB, [])
        await runtime.shutdown()
    }

    // The next three pin what existing integrations rely on.

    func testHashesSuppliedBeforeTheFirstUserIDAreKept() async throws {
        let phone = Phone()
        let runtime = await started(phone)
        await runtime.setFunnelIdentity(emailA)
        await runtime.setUserID("user-a")
        let sentA = try await phone.hashes(sentWith: "user-a")
        XCTAssertEqual(sentA, values(emailA))
        await runtime.shutdown()
    }

    /// Apps are told to pass RevenueCat's app user id at launch and again after login, so an anonymous
    /// id followed by the account's id is one person signing up, not a change of person.
    func testAnAnonymousRevenueCatIDFollowedByTheAccountKeepsTheHashes() async throws {
        let phone = Phone()
        let runtime = await started(phone)
        await runtime.setUserID("$RCAnonymousID:0a1b2c3d4e5f60718293a4b5c6d7e8f9")
        await runtime.setFunnelIdentity(emailA)
        await runtime.setUserID("user-a")
        let sentA = try await phone.hashes(sentWith: "user-a")
        XCTAssertEqual(sentA, values(emailA))

        // RevenueCat's logOut hands out a new anonymous id: that is A leaving.
        await runtime.setUserID("$RCAnonymousID:ffffffffffffffffffffffffffffffff")
        await runtime.setUserID("user-b")
        let sentB = try await phone.hashes(sentWith: "user-b")
        XCTAssertEqual(sentB, [])
        await runtime.shutdown()
    }

    func testTheSameUserComingBackKeepsTheirHashes() async throws {
        let phone = Phone()
        let runtime = await started(phone)
        await runtime.setUserID("user-a")
        await runtime.setFunnelIdentity(emailA)
        await runtime.setUserID("user-a")
        await runtime.setUserID(nil)
        await runtime.setUserID("user-a")
        let last = try await phone.identifies().last { $0["customer_user_id"] as? String == "user-a" }
        XCTAssertEqual(last?["email_hash"] as? String, emailA.emailHash)
        await runtime.shutdown()
    }

    func testResetUserForgetsThePersonInMemoryAndOnDisk() async throws {
        let phone = Phone()
        let runtime = await started(phone)
        await runtime.setUserID("user-a")
        await runtime.setFunnelIdentity(emailA)
        let sentBefore = try await phone.identifies().count
        await runtime.resetUser()
        let sentAfter = try await phone.identifies().count
        XCTAssertEqual(sentAfter, sentBefore, "a reset sends nothing")
        for key in ["io.attrikit.user-id", "io.attrikit.funnel-identity", "io.attrikit.funnel-identity-owner"] {
            XCTAssertNil(phone.defaults.object(forKey: key), "\(key) survived the reset")
        }
        // Even hashes supplied before B's id are B's alone.
        await runtime.setFunnelIdentity(emailB)
        await runtime.setUserID("user-b")
        let sentB = try await phone.hashes(sentWith: "user-b")
        XCTAssertEqual(sentB, values(emailB))
        await runtime.shutdown()
    }

    func testResetUserBeforeStartForgetsWhatAnEarlierLaunchStored() async throws {
        let phone = Phone()
        let first = await started(phone)
        await first.setUserID("user-a")
        await first.setFunnelIdentity(emailA)
        await first.shutdown()
        let sentBefore = try await phone.identifies().count

        let second = phone.launch()
        await second.resetUser()
        await second.start(apiKey: apiKey, consent: .measurementGranted)
        _ = await second.attribution(timeout: .seconds(5))
        await second.setUserID("user-b")
        let sent = try await phone.identifies().dropFirst(sentBefore)
        XCTAssertEqual(sent.map { $0["customer_user_id"] as? String }, ["user-b"])
        XCTAssertEqual(sent.compactMap { $0["email_hash"] as? String }, [])
        await second.shutdown()
    }

    // One person, one id, every launch: nothing they gave may be lost on the way.

    func testTheSameIDAtTheNextLaunchLosesNothing() async throws {
        let calls: [(String, (CoreRuntime) async -> Void)] = [
            ("before start", { await $0.setUserID("user-a"); await $0.start(apiKey: self.apiKey, consent: .measurementGranted) }),
            ("right after start", { await $0.start(apiKey: self.apiKey, consent: .measurementGranted); await $0.setUserID("user-a") }),
            ("consent, then the id, before start", {
                await $0.setConsent(.measurementGranted)
                await $0.setUserID("user-a")
                await $0.start(apiKey: self.apiKey, consent: .measurementGranted)
            }),
            ("a further field before start", {
                await $0.setUserID("user-a")
                await $0.setFunnelIdentity(FunnelIdentity(lastName: "Alpha"))
                await $0.start(apiKey: self.apiKey, consent: .measurementGranted)
            }),
        ]
        for fromOlderVersion in [false, true] {
            for (name, launch) in calls {
                let phone = Phone()
                if fromOlderVersion {
                    // What 2.8.0 leaves on disk.
                    phone.defaults.set("user-a", forKey: "io.attrikit.user-id")
                    phone.defaults.set(try JSONEncoder().encode(emailA), forKey: "io.attrikit.funnel-identity")
                } else {
                    let first = await started(phone)
                    await first.setUserID("user-a")
                    await first.setFunnelIdentity(emailA)
                    await first.shutdown()
                }
                let sentBefore = try await phone.identifies().count
                let second = phone.launch()
                await launch(second)
                let sent = await waitUntil { ((try? await phone.identifies().count) ?? 0) > sentBefore }
                XCTAssertTrue(sent, "control: the launch identifies, \(name)")
                let last = try await phone.identifies().last
                XCTAssertEqual(last?["customer_user_id"] as? String, "user-a", name)
                XCTAssertEqual(last?["email_hash"] as? String, emailA.emailHash, "\(name), older version: \(fromOlderVersion)")
                XCTAssertEqual(last?["phone_hash"] as? String, emailA.phoneHash, name)
                await second.shutdown()
                let stored = try JSONDecoder().decode(FunnelIdentity.self, from: XCTUnwrap(phone.defaults.data(forKey: "io.attrikit.funnel-identity")))
                XCTAssertEqual(stored.firstNameHash, emailA.firstNameHash, name)
            }
        }
    }

    func testASignOutBeforeStartIsNotForgotten() async throws {
        for signOut in [nil, ""] as [String?] {
            for sameUserFirst in [false, true] {
                let phone = Phone()
                let first = await started(phone)
                await first.setUserID("user-a")
                await first.setFunnelIdentity(emailA)
                await first.shutdown()
                let sentBefore = try await phone.identifies().count

                let second = phone.launch()
                if sameUserFirst { await second.setUserID("user-a") }
                await second.setUserID(signOut)
                await second.setFunnelIdentity(emailB)
                await second.start(apiKey: apiKey, consent: .measurementGranted)
                let sent = await waitUntil { ((try? await phone.identifies().count) ?? 0) > sentBefore }
                XCTAssertTrue(sent)
                let after = try await phone.identifies().dropFirst(sentBefore)
                XCTAssertEqual(after.compactMap { $0["customer_user_id"] as? String }, [], "A was signed out before start")
                XCTAssertEqual(Set(after.compactMap { $0["phone_hash"] as? String }), [], "A's phone left beside B's email")
                XCTAssertNil(phone.defaults.string(forKey: "io.attrikit.user-id"))
                await second.shutdown()
            }
        }
    }

    func testAFieldTheNextPersonSharesWithTheLastIsTheirs() async throws {
        let phone = Phone()
        let runtime = await started(phone)
        await runtime.setUserID("user-a")
        await runtime.setFunnelIdentity(FunnelIdentity(email: "a@example.com", gender: "f"))
        await runtime.setUserID(nil)
        await runtime.setFunnelIdentity(FunnelIdentity(gender: "f"))
        await runtime.setUserID("user-b")
        let sentB = try await phone.hashes(sentWith: "user-b")
        XCTAssertEqual(sentB, ["f"])
        await runtime.shutdown()
    }

    /// The first open of a phone that was offline is kept, with the hashes known when it was built.
    func testAFirstOpenStillWaitingForgetsThePersonWhoLeft() async throws {
        let leaving: [(String, (CoreRuntime) async -> Void)] = [
            ("another user", { await $0.setUserID("user-b") }),
            ("a reset", { await $0.resetUser(); await $0.setUserID("user-b") }),
            ("a sign-out, then another user", { await $0.setUserID(nil); await $0.setUserID("user-b") }),
        ]
        for relaunched in [false, true] {
            for (name, leave) in leaving {
                let phone = Phone()
                phone.network.isDown = true
                var runtime = phone.launch()
                await runtime.setUserID("user-a")
                await runtime.setFunnelIdentity(emailA)
                await runtime.start(apiKey: apiKey, consent: .measurementGranted)
                let tried = await waitUntil { ((try? await phone.bodies(of: "/v1/ingest/first-open").count) ?? 0) > 0 }
                XCTAssertTrue(tried)
                if relaunched {
                    await runtime.shutdown()
                    runtime = phone.launch(later: 3_600)
                    await leave(runtime)
                } else {
                    await leave(runtime)
                    await runtime.shutdown()
                    runtime = phone.launch(later: 3_600)
                }
                let triedOffline = try await phone.bodies(of: "/v1/ingest/first-open").count
                phone.network.isDown = false
                await runtime.start(apiKey: apiKey, consent: .measurementGranted)
                let sent = await waitUntil { (try? await phone.identifies().contains { $0["customer_user_id"] as? String == "user-b" }) == true }
                XCTAssertTrue(sent, name)
                let firstOpens = try await phone.bodies(of: "/v1/ingest/first-open").dropFirst(triedOffline)
                XCTAssertFalse(firstOpens.isEmpty)
                for body in firstOpens { XCTAssertNil(body["web_first_party"], "\(name), relaunched first: \(relaunched)") }
                await runtime.shutdown()
            }
        }
    }

    func testAFirstOpenStillWaitingKeepsTheHashesOfTheOnlyPerson() async throws {
        let phone = Phone()
        phone.network.isDown = true
        let first = phone.launch()
        await first.setUserID("user-a")
        await first.setFunnelIdentity(emailA)
        await first.start(apiKey: apiKey, consent: .measurementGranted)
        let tried = await waitUntil { ((try? await phone.bodies(of: "/v1/ingest/first-open").count) ?? 0) > 0 }
        XCTAssertTrue(tried)
        await first.setFunnelIdentity(FunnelIdentity(email: "corrected@example.com"))
        await first.shutdown()
        phone.network.isDown = false
        let second = phone.launch(later: 3_600)
        await second.setUserID("user-a")
        await second.start(apiKey: apiKey, consent: .measurementGranted)
        _ = await second.attribution(timeout: .seconds(5))
        let party = try await phone.bodies(of: "/v1/ingest/first-open").last?["web_first_party"] as? [String: Any]
        XCTAssertEqual(party?["phone_hash"] as? String, emailA.phoneHash)
        await second.shutdown()
    }

    /// The server learns who signed in before it receives what they did.
    func testAnIdentifyThatFailedLeavesBeforeTheEventsThatWaited() async throws {
        let phone = Phone()
        let runtime = await started(phone)
        await runtime.setUserID("user-a")
        phone.network.isDown = true
        await runtime.setUserID("user-b")
        await runtime.track(try AttriKitEvent("paywall_viewed"), properties: [:])
        let offline = await phone.transport.requests().count
        phone.network.isDown = false
        let flushed = await waitUntil(timeout: .seconds(10)) {
            await phone.transport.requests().dropFirst(offline).contains { $0.url?.path.hasSuffix("events:batch") == true }
        }
        XCTAssertTrue(flushed)
        let paths = await phone.transport.requests().dropFirst(offline).compactMap { $0.url?.lastPathComponent }
        let identify = try XCTUnwrap(paths.firstIndex(of: "identify"), "\(paths)")
        let events = try XCTUnwrap(paths.firstIndex(of: "events:batch"), "\(paths)")
        XCTAssertLessThan(identify, events)
        await runtime.shutdown()
    }

    private func startedOffline(_ phone: Phone, _ identity: FunnelIdentity) async -> CoreRuntime {
        phone.network.isDown = true
        let runtime = phone.launch()
        await runtime.setUserID("user-a")
        await runtime.setFunnelIdentity(identity)
        await runtime.start(apiKey: apiKey, consent: .measurementGranted)
        let tried = await waitUntil { ((try? await phone.bodies(of: "/v1/ingest/first-open").count) ?? 0) > 0 }
        XCTAssertTrue(tried)
        return runtime
    }

    /// The next person giving the same fields hides nothing: the values are still the last one's.
    func testAWaitingFirstOpenForgetsSomeoneWhoGaveTheSameFields() async throws {
        let onlyEmailA = FunnelIdentity(email: "a@example.com")
        for relaunched in [false, true] {
            let phone = Phone()
            var runtime = await startedOffline(phone, onlyEmailA)
            if relaunched {
                await runtime.shutdown()
                runtime = phone.launch(later: 3_600)
                await runtime.setUserID("user-b")
                await runtime.setFunnelIdentity(emailB)
            } else {
                await runtime.setUserID(nil)
                await runtime.setFunnelIdentity(emailB)
                await runtime.setUserID("user-b")
            }
            let offline = await phone.transport.requests().count
            phone.network.isDown = false
            await runtime.start(apiKey: apiKey, consent: .measurementGranted)
            await runtime.submitFirstOpenForTesting()
            try await phone.deliver("paywall_viewed", from: runtime)
            let sent = await phone.transport.requests().dropFirst(offline).compactMap { $0.httpBody.flatMap { try? gunzipStored($0) } }
            XCTAssertFalse(sent.isEmpty)
            for body in sent { XCTAssertFalse(String(decoding: body, as: UTF8.self).contains(onlyEmailA.emailHash!), "relaunched: \(relaunched)") }
            let sentB = try await phone.hashes(sentWith: "user-b")
            XCTAssertEqual(sentB, values(emailB))
            await runtime.shutdown()
        }
    }

    /// A phone at its login screen: nobody is signed in, so no request may say who was.
    func testNothingSentAfterASignOutCarriesWhoeverLeft() async throws {
        for signOut in [nil, ""] as [String?] {
            for beforeStart in [false, true] {
                let phone = Phone()
                let runtime: CoreRuntime
                if beforeStart {
                    runtime = phone.launch(idfv: UUID())
                    await runtime.setUserID("user-a")
                    await runtime.setFunnelIdentity(emailA)
                    await runtime.setUserID(signOut)
                } else {
                    runtime = await startedOffline(phone, emailA)
                    await runtime.setUserID(signOut)
                }
                let offline = await phone.transport.requests().count
                phone.network.isDown = false
                await runtime.start(apiKey: apiKey, consent: .measurementGranted)
                await runtime.submitFirstOpenForTesting()
                try await phone.deliver("login_viewed", from: runtime)
                let sent = await phone.transport.requests().dropFirst(offline).compactMap { $0.httpBody.flatMap { try? gunzipStored($0) } }
                for body in sent.map({ String(decoding: $0, as: UTF8.self) }) {
                    for value in values(emailA) { XCTAssertFalse(body.contains(value), "before start: \(beforeStart), \(body)") }
                }
                // A comes back and has lost nothing.
                await runtime.setUserID("user-a")
                let back = try await phone.hashes(sentWith: "user-a")
                XCTAssertEqual(back, values(emailA))
                await runtime.shutdown()
            }
        }
    }

    /// What the host says while measurement is off is compared with the record once it is on again.
    func testAChangeOfUserWhileConsentIsUnknownIsSentBeforeTheEventsThatFollow() async throws {
        let phone = Phone()
        let runtime = await started(phone)
        await runtime.setUserID("user-a")
        await runtime.setFunnelIdentity(emailA)
        await runtime.setConsent(.unknown)
        await runtime.setUserID("user-b")
        let before = await phone.transport.requests().count
        await runtime.setConsent(.measurementGranted)
        try await phone.deliver("paywall_viewed", from: runtime)
        let paths = await phone.transport.requests().dropFirst(before).compactMap { $0.url?.lastPathComponent }
        let identify = try XCTUnwrap(paths.firstIndex(of: "identify"), "\(paths)")
        XCTAssertLessThan(identify, try XCTUnwrap(paths.firstIndex(of: "events:batch")))
        XCTAssertEqual(phone.defaults.string(forKey: "io.attrikit.user-id"), "user-b")

        await runtime.setConsent(.unknown)
        await runtime.setFunnelIdentity(emailB)
        await runtime.setConsent(.measurementGranted)
        try await phone.deliver("purchase_done", from: runtime)
        let sentB = try await phone.hashes(sentWith: "user-b")
        XCTAssertEqual(sentB, values(emailB))
        await runtime.shutdown()
    }

    /// An app that records no event still names its user.
    func testAChangeOfUserWhileConsentIsUnknownNeedsNoEventToLeave() async throws {
        let phone = Phone()
        let runtime = await started(phone)
        await runtime.setUserID("user-a")
        await runtime.setConsent(.unknown)
        await runtime.setUserID("user-b")
        await runtime.setConsent(.measurementGranted)
        let sent = await waitUntil(timeout: .seconds(10)) { (try? await phone.identifies().last?["customer_user_id"] as? String) == "user-b" }
        XCTAssertTrue(sent)
        await runtime.shutdown()
    }

    func testAWaitingFirstOpenForgetsSomeoneReplacedWhileConsentWasUnknown() async throws {
        let phone = Phone()
        let runtime = await startedOffline(phone, emailA)
        await runtime.setConsent(.unknown)
        await runtime.setUserID("user-b")
        let offline = await phone.transport.requests().count
        phone.network.isDown = false
        await runtime.setConsent(.measurementGranted)
        await runtime.submitFirstOpenForTesting()
        try await phone.deliver("paywall_viewed", from: runtime)
        let bodies = await phone.transport.requests().dropFirst(offline).compactMap { $0.httpBody.flatMap { try? gunzipStored($0) } }
        for body in bodies.map({ String(decoding: $0, as: UTF8.self) }) {
            for value in values(emailA) { XCTAssertFalse(body.contains(value), body) }
        }
        await runtime.shutdown()
    }

    func testAResetBeforeTheFirstOpenIsRegisteredSendsNoIdentify() async throws {
        let phone = Phone()
        phone.network.isDown = true
        let runtime = phone.launch(idfv: UUID())
        await runtime.start(apiKey: apiKey, consent: .measurementGranted)
        await runtime.setUserID("user-a")
        await runtime.resetUser()
        phone.network.isDown = false
        await runtime.submitFirstOpenForTesting()
        try await phone.deliver("login_viewed", from: runtime)
        let identifies = try await phone.identifies()
        XCTAssertEqual(identifies.count, 0)
        await runtime.shutdown()
    }

    /// One try per flush, and events do not wait for an identify the server cannot take now.
    func testAFlushDoesNotRepeatTheIdentifyItHasJustWaitedFor() async throws {
        let phone = Phone()
        phone.network.refusing = ["identify"]
        let runtime = phone.launch()
        await runtime.setUserID("user-a")
        await runtime.track(try AttriKitEvent("app_opened"), properties: [:])
        await runtime.start(apiKey: apiKey, consent: .measurementGranted)
        let flushed = await waitUntil(timeout: .seconds(10)) { ((try? await phone.bodies(of: "events:batch").count) ?? 0) > 0 }
        XCTAssertTrue(flushed)
        let once = try await phone.identifies()
        XCTAssertEqual(once.count, 1)
        // The next flush tries again.
        try await phone.deliver("paywall_viewed", from: runtime)
        let twice = try await phone.identifies()
        XCTAssertEqual(twice.count, 2)
        await runtime.shutdown()
    }

    /// `start` is reading the stored person at the moment the host signs them out for good.
    func testAResetWhileStartReadsTheStoredPersonIsNotUndone() async throws {
        let phone = Phone()
        let first = await started(phone)
        await first.setUserID("user-a")
        await first.setFunnelIdentity(emailA)
        await first.shutdown()

        let second = phone.launch()
        phone.defaults.pause(at: "io.attrikit.funnel-identity-owner")
        let starting = Task { await second.start(apiKey: self.apiKey, consent: .measurementGranted) }
        let paused = await waitUntil(timeout: .seconds(10)) { phone.defaults.paused }
        XCTAssertTrue(paused)
        let resetting = Task { await second.resetUser() }
        try await Task.sleep(for: .milliseconds(100))
        phone.defaults.resume()
        await starting.value
        await resetting.value
        try await phone.deliver("login_viewed", from: second)
        let after = try await phone.identifies().filter { $0["customer_user_id"] != nil }.count
        XCTAssertEqual(after, 2, "only the two of the first launch")
        XCTAssertNil(phone.defaults.string(forKey: "io.attrikit.user-id"))
        await second.shutdown()
    }

    /// The bytes of a first open are loaded a few suspensions before they leave.
    func testAFirstOpenAboutToLeaveForgetsSomeoneWhoLeavesNow() async throws {
        let leaving: [(String, @Sendable (CoreRuntime) async -> Void)] = [
            ("reset", { await $0.resetUser() }), ("sign-out", { await $0.setUserID(nil) }), ("another user", { await $0.setUserID("user-b") }),
        ]
        for (name, leave) in leaving {
            let phone = Phone()
            let first = await startedOffline(phone, emailA)
            await first.shutdown()
            let offline = try await phone.bodies(of: "/v1/ingest/first-open").count
            phone.network.isDown = false

            // The bytes come from the disk of an earlier launch, the last thing read before the send.
            let second = phone.launch(later: 3_600)
            phone.defaults.pause(at: "io.attrikit.apple-ads-token-funnel")
            await second.start(apiKey: apiKey, consent: .measurementGranted)
            let paused = await waitUntil(timeout: .seconds(10)) { phone.defaults.paused }
            XCTAssertTrue(paused)
            let left = Task { await leave(second) }
            try await Task.sleep(for: .milliseconds(100))
            phone.defaults.resume()
            await left.value
            try await phone.deliver("login_viewed", from: second)
            let bodies = try await phone.bodies(of: "/v1/ingest/first-open").dropFirst(offline)
            XCTAssertFalse(bodies.isEmpty)
            for body in bodies { XCTAssertNil(body["web_first_party"], name) }
            await second.shutdown()
        }
    }

    /// An erasure the server has not confirmed ends with nobody named, whenever the id was given.
    func testAnIDGivenWhileADeletionIsPendingDoesNotReachTheNextInstallation() async throws {
        for relaunched in [false, true] {
            let phone = Phone()
            var runtime = await started(phone)
            await runtime.setUserID("user-a")
            await runtime.setFunnelIdentity(emailA)
            phone.network.refusing = ["delete"]
            try? await runtime.deleteData()
            if relaunched {
                await runtime.shutdown()
                runtime = phone.launch()
                await runtime.setUserID("user-a")
                await runtime.setFunnelIdentity(emailA)
                await runtime.start(apiKey: apiKey, consent: .measurementGranted)
            }
            await runtime.setUserID("user-a")
            await runtime.setFunnelIdentity(emailA)
            phone.network.refusing = []
            let before = await phone.transport.requests().count
            let core = runtime
            phone.network.duringDeletion = { [emailA] in
                await core.setUserID("user-a")
                await core.setFunnelIdentity(emailA)
            }
            try await runtime.deleteData()
            await runtime.start(apiKey: apiKey, consent: .measurementGranted)
            try await phone.deliver("login_viewed", from: runtime)
            for request in await phone.transport.requests().dropFirst(before) {
                let body = try String(decoding: gunzipStored(XCTUnwrap(request.httpBody ?? Data())), as: UTF8.self)
                XCTAssertFalse(body.contains("user-a") || body.contains(emailA.emailHash!), "relaunched: \(relaunched)")
            }
            XCTAssertNil(phone.defaults.string(forKey: "io.attrikit.user-id"))
            // The same person signing in afterwards starts from what they give now.
            await runtime.setUserID("user-a")
            let last = try await phone.identifies().last
            XCTAssertEqual(last?["customer_user_id"] as? String, "user-a")
            XCTAssertNil(last?["email_hash"])
            await runtime.shutdown()
        }
    }

    /// Every order of calls made before `start`, replayed on top of a record an earlier launch stored.
    func testCallsBeforeStartReplayOnTopOfTheStoredRecord() {
        func replay(_ changes: [IdentityChange], on stored: UserIdentity = UserIdentity()) -> UserIdentity {
            changes.reduce(into: stored) { $0.apply($1) }
        }
        let storedA = replay([.user("user-a"), .hashes(emailA)])
        let signedOutA = replay([.user("user-a"), .hashes(emailA), .user(nil)])
        let ownB = replay([.user("user-b"), .hashes(emailB)])

        XCTAssertEqual(replay([], on: storedA), storedA, "no call: the stored user is still signed in")
        XCTAssertEqual(replay([.user("user-a")], on: storedA), storedA, "the same id changes nothing")
        XCTAssertEqual(replay([.user("user-b"), .hashes(emailB)], on: storedA), ownB)
        XCTAssertEqual(replay([.user("user-b"), .hashes(emailB)], on: signedOutA), ownB)
        XCTAssertEqual(replay([.user("user-a")], on: signedOutA), storedA, "the same user is back")
        XCTAssertEqual(replay([.user(nil)], on: storedA), signedOutA)
        XCTAssertEqual(replay([.user("user-a"), .user(nil)], on: storedA), signedOutA)
        XCTAssertEqual(replay([.user(nil), .hashes(emailB), .user("user-b")], on: storedA), ownB)
        XCTAssertEqual(replay([.hashes(emailB)], on: signedOutA).hashes, emailB)
        XCTAssertEqual(replay([.hashes(FunnelIdentity(gender: "f"))], on: storedA).hashes.emailHash, emailA.emailHash)
        XCTAssertEqual(replay([.hashes(FunnelIdentity())], on: signedOutA), signedOutA, "nothing given, nothing changed")
        XCTAssertEqual(replay([.reset, .user("user-b")], on: storedA), replay([.user("user-b")]))
        XCTAssertEqual(replay([.reset, .user("user-a")], on: storedA).hashes, FunnelIdentity(), "a reset outlives the same id")
    }
}
