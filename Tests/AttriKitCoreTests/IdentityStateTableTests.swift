import Foundation
import XCTest
@testable import AttriKitCore

/// Every state of the SDK against every call that touches the user: what the phone then stores, and
/// what the server receives once everything that was in the way is gone. The Android core has the
/// same table (IdentityStateTableTests.kt).
///
/// A cell reads `disk > sent`. On disk: who is signed in (`A`, `B`, `-` nobody, `(A)` signed out and
/// remembered) and whose values are kept (`a` A's, `g` one more field), then `+fo` when a first open
/// the server has not taken still carries A's values. Sent: `fo[a]` a first open with A's values,
/// `A[a]` an identify with A's id and values, `.` nothing.
final class IdentityStateTableTests: XCTestCase {
    private static let table = """
    signed in / setUserID(B): B:- > B[]
    signed in / setUserID(nil): (A):a > .
    signed in / setUserID(A): A:a > A[a]
    signed in / setFunnelIdentity: A:ag > A[ag]
    signed in / resetUser: -:- > .
    signed in / consent unknown: A:a > .
    signed in / consent denied: -:- > .
    signed in / consent revoked: -:- > fo[]
    signed in / consent granted: A:a > .
    signed in / start: A:a > .
    signed in / deleteData: -:- > fo[]
    signed out / setUserID(B): B:- > B[]
    signed out / setUserID(nil): (A):a > .
    signed out / setUserID(A): A:a > A[a]
    signed out / setFunnelIdentity: -:g > -[g]
    signed out / resetUser: -:- > .
    signed out / consent unknown: (A):a > .
    signed out / consent denied: -:- > .
    signed out / consent revoked: -:- > fo[]
    signed out / consent granted: (A):a > .
    signed out / start: (A):a > .
    signed out / deleteData: -:- > fo[]
    consent unknown / setUserID(B): A:a > B[]
    consent unknown / setUserID(nil): A:a > .
    consent unknown / setUserID(A): A:a > .
    consent unknown / setFunnelIdentity: A:a > A[ag]
    consent unknown / resetUser: -:- > .
    consent unknown / consent unknown: A:a > .
    consent unknown / consent denied: -:- > .
    consent unknown / consent revoked: -:- > fo[]
    consent unknown / consent granted: A:a > .
    consent unknown / start: A:a > .
    consent unknown / deleteData: -:- > fo[]
    consent denied / setUserID(B): -:- > B[]
    consent denied / setUserID(nil): -:- > .
    consent denied / setUserID(A): -:- > A[]
    consent denied / setFunnelIdentity: -:- > -[g]
    consent denied / resetUser: -:- > .
    consent denied / consent unknown: -:- > .
    consent denied / consent denied: -:- > .
    consent denied / consent revoked: -:- > fo[]
    consent denied / consent granted: -:- > .
    consent denied / start: -:- > .
    consent denied / deleteData: -:- > fo[]
    deletion pending / setUserID(B): A:a > fo[]
    deletion pending / setUserID(nil): A:a > fo[]
    deletion pending / setUserID(A): A:a > fo[]
    deletion pending / setFunnelIdentity: A:a > fo[]
    deletion pending / resetUser: -:- > fo[]
    deletion pending / consent unknown: A:a > fo[]
    deletion pending / consent denied: -:- > fo[]
    deletion pending / consent revoked: -:- > fo[]
    deletion pending / consent granted: A:a > fo[]
    deletion pending / start: A:a > fo[]
    deletion pending / deleteData: A:a > fo[]
    first open waiting / setUserID(B): B:- > fo[] B[]
    first open waiting / setUserID(nil): (A):a > fo[]
    first open waiting / setUserID(A): A:a+fo > fo[a] A[a]
    first open waiting / setFunnelIdentity: A:ag+fo > fo[a] A[ag]
    first open waiting / resetUser: -:- > fo[]
    first open waiting / consent unknown: A:a+fo > fo[a] A[a]
    first open waiting / consent denied: -:- > fo[]
    first open waiting / consent revoked: -:- > fo[]
    first open waiting / consent granted: A:a+fo > fo[a] A[a]
    first open waiting / start: A:a+fo > fo[a] A[a]
    first open waiting / deleteData: A:a+fo > fo[]
    first open in flight / setUserID(B): B:- > fo[a] B[]
    first open in flight / setUserID(nil): (A):a > fo[a]
    first open in flight / setUserID(A): A:a+fo > fo[a] A[a]
    first open in flight / setFunnelIdentity: A:ag+fo > fo[a] A[ag]
    first open in flight / resetUser: -:- > fo[a]
    first open in flight / consent unknown: A:a+fo > fo[a] A[a]
    first open in flight / consent denied: -:- > fo[a]
    first open in flight / consent revoked: -:- > fo[a] fo[]
    first open in flight / consent granted: A:a+fo > fo[a] A[a]
    first open in flight / start: A:a+fo > fo[a] A[a]
    first open in flight / deleteData: -:- > fo[a] fo[]
    before start / setUserID(B): A:a > B[]
    before start / setUserID(nil): A:a > .
    before start / setUserID(A): A:a > A[a]
    before start / setFunnelIdentity: A:a > A[ag]
    before start / resetUser: -:- > .
    before start / consent unknown: A:a > A[a]
    before start / consent denied: -:- > .
    before start / consent revoked: -:- > fo[]
    before start / consent granted: A:a > A[a]
    before start / start: A:a > A[a]
    before start / deleteData: A:a > A[a]
    """

    /// The pairs after which the server holds A's values without a named user, so that the next person
    /// to sign in is the first it hears of. The bytes had left before the call: nothing on the phone
    /// can take them back.
    private static let alreadySent: Set<String> = [
        "first open in flight / setUserID(B)",
        "first open in flight / setUserID(nil)",
        "first open in flight / resetUser",
        "first open in flight / consent denied",
    ]

    private static let personA = FunnelIdentity(email: "a@example.com", phone: "+41791234567", firstName: "Anna")
    private static let personB = FunnelIdentity(email: "b@example.com")
    private static let further = FunnelIdentity(gender: "f")
    private static let apiKey = String(repeating: "k", count: 24)

    // MARK: The phone and the server

    /// The server's view of each install: the values it holds, the named users it has heard of, and
    /// what an event may be sent on with. It keeps a value until a new one replaces it, and sends none
    /// once it has heard of two people.
    private final class Server: @unchecked Sendable {
        private struct Install {
            var values: [String: String] = [:]
            var named: Set<String> = []
        }

        private let lock = NSLock()
        private var installs: [String: Install] = [:]
        private var log: [String] = []
        private var eventValues: [String: Set<String>] = [:]
        private var isOffline = false
        private var refusesDeletion = false
        private var holdsFirstOpen = false
        private var held: [CheckedContinuation<Void, Never>] = []

        var offline: Bool { get { lock.withLock { isOffline } } set { lock.withLock { isOffline = newValue } } }
        var deletionRefused: Bool { get { lock.withLock { refusesDeletion } } set { lock.withLock { refusesDeletion = newValue } } }
        var holding: Bool { get { lock.withLock { holdsFirstOpen } } set { lock.withLock { holdsFirstOpen = newValue } } }
        var heldCount: Int { lock.withLock { held.count } }
        var sent: [String] { lock.withLock { log } }
        func forgetLog() { lock.withLock { log.removeAll() } }
        func values(seenBy event: String) -> Set<String>? { lock.withLock { eventValues[event] } }

        func release() {
            let waiting = lock.withLock {
                holdsFirstOpen = false
                defer { held.removeAll() }
                return held
            }
            waiting.forEach { $0.resume() }
        }

        func answer(_ request: URLRequest) async throws -> HTTPResult {
            if offline { throw URLError(.notConnectedToInternet) }
            let route = request.url?.lastPathComponent ?? ""
            if route == "first-open", holding {
                await withCheckedContinuation { continuation in lock.withLock { held.append(continuation) } }
            }
            guard let data = request.httpBody,
                  let body = try JSONSerialization.jsonObject(with: gunzipStored(data)) as? [String: Any] else { return successResult() }
            if route == "delete", deletionRefused { return successResult(status: 503) }
            lock.withLock { receive(route, body) }
            return successResult()
        }

        private func receive(_ route: String, _ body: [String: Any]) {
            let epoch = body["install_epoch_id"] as? String ?? ""
            switch route {
            case "first-open":
                // A repeat of an epoch it already holds changes nothing.
                guard installs[epoch] == nil else { return }
                let given = Self.strings(body["web_first_party"] as? [String: Any] ?? [:])
                installs[epoch] = Install(values: given)
                log.append("fo[\(IdentityStateTableTests.letters(given.values))]")
            case "identify":
                let given = Self.strings(body)
                installs[epoch, default: Install()].values.merge(given) { $1 }
                let id = body["customer_user_id"] as? String
                if let id { installs[epoch]?.named.insert(id) }
                log.append("\(IdentityStateTableTests.letter(id))[\(IdentityStateTableTests.letters(given.values))]")
            case "events:batch":
                for event in body["events"] as? [[String: Any]] ?? [] {
                    let install = installs[event["install_epoch_id"] as? String ?? ""] ?? Install()
                    eventValues[event["event_name"] as? String ?? ""] = install.named.count > 1 ? [] : Set(install.values.values)
                }
            default: break
            }
        }

        private static func strings(_ object: [String: Any]) -> [String: String] {
            let fields = ["email_hash", "phone_hash", "phone_digits_hash", "first_name_hash", "last_name_hash", "dob_hash", "gender"]
            return object.filter { fields.contains($0.key) }.compactMapValues { $0 as? String }
        }
    }

    private static func letter(_ id: String?) -> String {
        switch id {
        case nil: "-"
        case "user-a": "A"
        case "user-b": "B"
        default: "?"
        }
    }

    private static func letters(_ values: some Sequence<String>) -> String {
        let found = Set(values)
        let owners = [("a", fields(personA)), ("b", fields(personB)), ("g", fields(further))]
        return owners.filter { !found.isDisjoint(with: $0.1) }.map(\.0).joined()
    }

    private static func fields(_ identity: FunnelIdentity) -> Set<String> {
        Set([identity.emailHash, identity.phoneHash, identity.phoneDigitsHash, identity.firstNameHash, identity.gender].compactMap { $0 })
    }

    private final class Phone: @unchecked Sendable {
        let server = Server()
        let transport: StubTransport
        let defaults = UserDefaults(suiteName: "IdentityStateTable.\(UUID())")!
        let keychain = MemoryKeychain()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("IdentityStateTable-\(UUID())")
        var runtime: CoreRuntime!
        var label = ""

        init() {
            transport = StubTransport { [server] request, _ in try await server.answer(request) }
            launch()
        }

        func launch() {
            runtime = CoreRuntime(configuration: makeTestConfiguration(
                transport: transport, keychain: keychain, defaults: defaults, directory: directory
            ))
        }

        func start() async { await runtime.start(apiKey: IdentityStateTableTests.apiKey, consent: .measurementGranted) }

        /// Everything recorded before `name` has left once the server has it: a flush sends an identify
        /// it owes first.
        func deliver(_ name: String) async throws {
            await runtime.track(try AttriKitEvent(name), properties: [:])
            let arrived = await waitUntil(timeout: .seconds(20)) { [server] in server.values(seenBy: name) != nil }
            XCTAssertTrue(arrived, "\(name) never reached the server after \(server.sent), \(label)")
        }

        var disk: String {
            let id = defaults.string(forKey: "io.attrikit.user-id")
            let owner = defaults.string(forKey: "io.attrikit.funnel-identity-owner")
            let hashes = defaults.data(forKey: "io.attrikit.funnel-identity").flatMap { try? JSONDecoder().decode(FunnelIdentity.self, from: $0) }
            let who = id == nil && owner != nil ? (owner == FunnelIdentity.owner(for: "user-a") ? "(A)" : "(?)") : letter(id)
            let kept = hashes.map { letters(fields($0)) } ?? ""
            return "\(who):\(kept.isEmpty ? "-" : kept)" + (firstOpenHoldsA && !server.sent.contains { $0.hasPrefix("fo") } ? "+fo" : "")
        }

        /// Every key that still says who A is. Nested bodies are stored as base64.
        var tracesOfA: Set<String> {
            let marks = fields(personA).union(["user-a", FunnelIdentity.owner(for: "user-a")!])
            return Set(defaults.dictionaryRepresentation().filter { $0.key.hasPrefix("io.attrikit.") }.compactMap { key, value in
                let text = (value as? Data).map { String(decoding: $0, as: UTF8.self) } ?? "\(value)"
                return marks.contains(where: text.contains) || (key.hasSuffix("first-open-body") && firstOpenHoldsA) ? key : nil
            })
        }

        var firstOpenHoldsA: Bool {
            guard let data = defaults.data(forKey: "io.attrikit.first-open-body"),
                  let stored = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let body = (stored["body"] as? String).flatMap({ Data(base64Encoded: $0) }) else { return false }
            return String(decoding: body, as: UTF8.self).contains(personA.emailHash!)
        }
    }

    // MARK: States and calls

    private typealias Step = @Sendable (Phone) async throws -> Void

    private static let states: [(String, Step)] = [
        ("signed in", { try await signedIn($0) }),
        ("signed out", { try await signedIn($0); await $0.runtime.setUserID(nil) }),
        ("consent unknown", { try await signedIn($0); await $0.runtime.setConsent(.unknown) }),
        ("consent denied", { try await signedIn($0); await $0.runtime.setConsent(.denied) }),
        ("deletion pending", {
            try await signedIn($0)
            $0.server.deletionRefused = true
            try? await $0.runtime.deleteData()
        }),
        ("first open waiting", { phone in
            phone.server.offline = true
            await namePersonA(phone)
            await phone.start()
            let tried = await waitUntil { await phone.transport.requests().isEmpty == false && phone.firstOpenHoldsA }
            XCTAssertTrue(tried)
        }),
        ("first open in flight", { phone in
            phone.server.holding = true
            await namePersonA(phone)
            await phone.start()
            let inFlight = await waitUntil { phone.server.heldCount > 0 }
            XCTAssertTrue(inFlight)
        }),
        ("before start", { try await signedIn($0); await $0.runtime.shutdown(); $0.launch() }),
    ]

    private static let calls: [(String, Step)] = [
        ("setUserID(B)", { await $0.runtime.setUserID("user-b") }),
        ("setUserID(nil)", { await $0.runtime.setUserID(nil) }),
        ("setUserID(A)", { await $0.runtime.setUserID("user-a") }),
        ("setFunnelIdentity", { await $0.runtime.setFunnelIdentity(further) }),
        ("resetUser", { await $0.runtime.resetUser() }),
        ("consent unknown", { await $0.runtime.setConsent(.unknown) }),
        ("consent denied", { await $0.runtime.setConsent(.denied) }),
        ("consent revoked", { await $0.runtime.setConsent(.revoked) }),
        ("consent granted", { await $0.runtime.setConsent(.measurementGranted) }),
        ("start", { await $0.start() }),
        ("deleteData", { try? await $0.runtime.deleteData() }),
    ]

    private static let erasing: Set<String> = ["resetUser", "consent denied", "consent revoked", "deleteData"]

    private static func namePersonA(_ phone: Phone) async {
        await phone.runtime.setUserID("user-a")
        await phone.runtime.setFunnelIdentity(personA)
    }

    private static func signedIn(_ phone: Phone) async throws {
        await namePersonA(phone)
        await phone.start()
        try await phone.deliver("setup")
    }

    /// The connection is back, consent is given, a deletion goes through and the app has started.
    private static func recover(_ phone: Phone) async throws {
        phone.server.offline = false
        if phone.server.heldCount > 0 {
            // The request that was out lands before anything new leaves.
            phone.server.release()
            let landed = await waitUntil { phone.server.sent.contains { $0.hasPrefix("fo") } }
            XCTAssertTrue(landed)
        }
        phone.server.deletionRefused = false
        if phone.defaults.object(forKey: "io.attrikit.deletion-tombstone") != nil { try await phone.runtime.deleteData() }
        await phone.start()
        await phone.runtime.setConsent(.measurementGranted)
        await phone.runtime.submitFirstOpenForTesting()
        try await phone.deliver("recovered")
    }

    private func reached(_ state: (String, Step), then call: (String, Step)) async throws -> (phone: Phone, cell: String, traces: Set<String>) {
        let phone = Phone()
        phone.label = "\(state.0) / \(call.0)"
        try await state.1(phone)
        let before = phone.server.sent.count
        if state.0 == "first open in flight", call.0 == "deleteData" {
            // It waits for the request to end.
            let deletion = Task { try await call.1(phone) }
            try await Task.sleep(for: .milliseconds(20))
            phone.server.release()
            try await deletion.value
        } else {
            try await call.1(phone)
        }
        let disk = phone.disk
        // Nobody left on disk means no key says who A was, then or once a request that was out returns.
        var traces = disk == "-:-" ? phone.tracesOfA : []
        try await Self.recover(phone)
        if disk == "-:-", Self.erasing.contains(call.0) { traces.formUnion(phone.tracesOfA) }
        let sent = phone.server.sent.dropFirst(before)
        return (phone, "\(disk) > \(sent.isEmpty ? "." : sent.joined(separator: " "))", traces)
    }

    /// One pair, with what follows it. Returns its line of the table.
    private func check(_ state: (String, Step), _ call: (String, Step)) async throws -> (line: String, wrong: [String]) {
        var wrong: [String] = []
        let pair = "\(state.0) / \(call.0)"
        let (phone, cell, traces) = try await reached(state, then: call)
        if !traces.isEmpty { wrong.append("\(pair): A is still in \(traces.sorted())") }

        // Another person signs in next: nothing of theirs may be sent on with A's values.
        await phone.runtime.setUserID("user-b")
        await phone.runtime.setFunnelIdentity(Self.personB)
        try await phone.deliver("event_of_b")
        let seen = phone.server.values(seenBy: "event_of_b") ?? []
        if !seen.isDisjoint(with: Self.fields(Self.personA)) != Self.alreadySent.contains(pair) {
            wrong.append("\(pair): B's event is sent on with \(Self.letters(seen))")
        }
        await phone.runtime.shutdown()

        // The same person carries on: the server ends up with all they ever gave.
        if call.0 != "setUserID(B)", !Self.erasing.contains(call.0), !["consent denied", "deletion pending"].contains(state.0) {
            let (own, _, _) = try await reached(state, then: call)
            await own.runtime.setUserID("user-a")
            try await own.deliver("event_of_a")
            if own.server.values(seenBy: "event_of_a")?.isSuperset(of: Self.fields(Self.personA)) != true { wrong.append("\(pair): A lost values") }
            await own.runtime.shutdown()
        }
        return ("\(pair): \(cell)", wrong)
    }

    func testEveryStateAgainstEveryCall() async throws {
        // The states share nothing, so they run side by side.
        let lines = try await withThrowingTaskGroup(of: (Int, [(line: String, wrong: [String])]).self) { group in
            for (index, state) in Self.states.enumerated() {
                group.addTask {
                    var lines: [(line: String, wrong: [String])] = []
                    for call in Self.calls { lines.append(try await self.check(state, call)) }
                    return (index, lines)
                }
            }
            return try await group.reduce(into: [Int: [(line: String, wrong: [String])]]()) { $0[$1.0] = $1.1 }
        }
        let results = Self.states.indices.flatMap { lines[$0] ?? [] }
        let actual = results.map(\.line)
        for wrong in results.flatMap(\.wrong) { XCTFail(wrong) }
        let expected = Self.table.split(separator: "\n").map(String.init)
        XCTAssertEqual(expected.count, Self.states.count * Self.calls.count)
        for line in actual where !expected.contains(line) { XCTFail("not in the table: \(line)") }
        XCTAssertEqual(actual.count, expected.count)
    }
}
