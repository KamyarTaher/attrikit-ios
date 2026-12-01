import Foundation
#if os(iOS)
import AdServices
import StoreKit
import UIKit
#endif

protocol PlatformEvidenceProviding: Sendable {
    func appTransactionJWS() async -> String?
    /// The same read, with how it ended. `progress` counts the attempts, so a caller whose bound
    /// expires can still say how many were made.
    func appTransactionCollection(_ progress: AppTransactionProgress) async -> AppTransactionCollection
    func adServicesToken() async -> String?
    /// The same collection, with how it ended. A bare nil could not tell "Apple has no token for
    /// this install" from "the call failed" from "this platform has no AdServices", so a first-open
    /// without `asa_token` said nothing about why, and the Apple Ads funnel could not be measured.
    func adServicesTokenCollection() async -> AdServicesTokenCollection
    func coarseContext() -> CoarseContext
    /// nil when the platform has nothing to say; test doubles inherit that default.
    func deviceSignals() -> DeviceSignals?
    func appVersion() -> String
}

extension PlatformEvidenceProviding {
    func deviceSignals() -> DeviceSignals? { nil }

    /// Providers that only know the JWS (test doubles) make one attempt.
    func appTransactionCollection(_ progress: AppTransactionProgress) async -> AppTransactionCollection {
        progress.recordAttempt()
        let jws = await appTransactionJWS()
        return AppTransactionCollection(jws: jws, outcome: jws == nil ? .failed : .collected, attempts: 1)
    }

    /// Providers that only know the token (test doubles) report a token as collected and its
    /// absence as unavailable.
    func adServicesTokenCollection() async -> AdServicesTokenCollection {
        let token = await adServicesToken()
        return AdServicesTokenCollection(token: token, outcome: token == nil ? .unavailable : .collected, attempts: 1)
    }
}

/// What one `AppTransaction` read that did not throw answered.
enum AppTransactionRead: Sendable {
    case verified(String)
    case unverified
}

/// How one AppTransaction collection ended. Logged on the device only: nothing here is sent.
enum AppTransactionOutcome: String, Sendable {
    case collected
    /// StoreKit answered with a result it could not verify. Never retried.
    case unverified
    /// Every attempt threw, the collection was cancelled, or the platform has no AppTransaction.
    case failed
    /// The collection did not finish inside the first-open bound.
    case timedOut = "timed_out"
}

struct AppTransactionCollection: Sendable {
    let jws: String?
    let outcome: AppTransactionOutcome
    let attempts: Int
}

final class AppTransactionProgress: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    var attempts: Int {
        lock.lock()
        defer { lock.unlock() }
        return count
    }

    func recordAttempt() {
        lock.lock()
        count += 1
        lock.unlock()
    }
}

/// Up to three reads: at once, then 250 ms and 500 ms after a read that THREW. An unverified result
/// is an answer and is never retried. The ladder does not call `AppTransaction.refresh()`, which can
/// show an App Store sign-in. It has no bound of its own: the caller's
/// (`CoreRuntime.appTransactionBound`) cancels it. Outside `#if os(iOS)` so macOS tests run it.
func appTransactionLadder(
    progress: AppTransactionProgress,
    sleep: @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
    read: @Sendable () async throws -> AppTransactionRead
) async -> AppTransactionCollection {
    let backoff: [Duration] = [.milliseconds(250), .milliseconds(500)]
    for attempt in 0...backoff.count {
        guard !Task.isCancelled else { break }
        progress.recordAttempt()
        do {
            switch try await read() {
            case .verified(let jws):
                return AppTransactionCollection(jws: jws, outcome: .collected, attempts: progress.attempts)
            case .unverified:
                return AppTransactionCollection(jws: nil, outcome: .unverified, attempts: progress.attempts)
            }
        } catch {
            guard attempt < backoff.count else { break }
            do {
                try await sleep(backoff[attempt])
            } catch {
                break
            }
        }
    }
    return AppTransactionCollection(jws: nil, outcome: .failed, attempts: progress.attempts)
}

/// How one AdServices token collection ended.
enum AdServicesTokenOutcome: String, Codable, Sendable {
    /// `AAAttribution.attributionToken()` returned a token.
    case collected
    /// Every attempt threw: no token for this install from Apple, or an AdServices failure.
    case unavailable
    /// The platform has no AdServices framework (macOS, or a build without it).
    case unsupported
    /// The collection did not finish inside the first-open bound.
    case timedOut = "timed_out"
}

struct AdServicesTokenCollection: Sendable {
    let token: String?
    let outcome: AdServicesTokenOutcome
    let attempts: Int
}

struct ApplePlatformEvidenceProvider: PlatformEvidenceProviding {
    #if DEBUG
    nonisolated(unsafe) static var localeOverrideForTesting: Locale?
    #endif

    func appTransactionJWS() async -> String? {
        await appTransactionCollection(AppTransactionProgress()).jws
    }

    func appTransactionCollection(_ progress: AppTransactionProgress) async -> AppTransactionCollection {
        #if os(iOS)
        return await appTransactionLadder(progress: progress) {
            let result = try await AppTransaction.shared
            guard case .verified = result else { return .unverified }
            return .verified(result.jwsRepresentation)
        }
        #else
        return AppTransactionCollection(jws: nil, outcome: .failed, attempts: 0)
        #endif
    }

    /// Three attempts, and the WHOLE ladder has to finish inside the caller's bound.
    ///
    /// `CoreRuntime.collectAdServicesToken` gives this 2 seconds and answers nil past them --
    /// deliberately, so a slow AdServices does not hold the first-open envelope -- while this ladder
    /// slept 5 seconds between attempts. The earliest a retry could produce a token was t=5s, three
    /// seconds after the caller had already answered nil, so attempts 2 and 3 could never contribute
    /// anything. A first-launch failure therefore lost the Apple Search Ads token for the life of
    /// the epoch: the envelope is persisted once and re-sent verbatim on every later launch, so the
    /// asa_click / asa_view deterministic rail was gone for that install.
    ///
    /// 250ms then 500ms is 750ms of sleeping inside a 2s budget, leaving room for three
    /// `AAAttribution.attributionToken()` calls. The bound and this ladder are ONE decision written
    /// in two files: change either and the other has to move (the bound is
    /// `CoreRuntime.adServicesBound`).
    func adServicesTokenCollection() async -> AdServicesTokenCollection {
        #if os(iOS)
        let backoff: [Duration] = [.milliseconds(250), .milliseconds(500)]
        var attempts = 0
        for attempt in 0..<3 {
            guard !Task.isCancelled else { break }
            attempts += 1
            if let token = await Self.attributionToken() {
                return AdServicesTokenCollection(token: token, outcome: .collected, attempts: attempts)
            }
            if attempt < backoff.count {
                do {
                    try await Task.sleep(for: backoff[attempt])
                } catch {
                    break
                }
            }
        }
        return AdServicesTokenCollection(token: nil, outcome: .unavailable, attempts: attempts)
        #else
        return AdServicesTokenCollection(token: nil, outcome: .unsupported, attempts: 0)
        #endif
    }

    func adServicesToken() async -> String? {
        await adServicesTokenCollection().token
    }

    #if os(iOS)
    /// `AAAttribution.attributionToken()` is SYNCHRONOUS and network-backed, and Apple documents it
    /// as a call to keep off the main thread. Called straight from an `async` function it blocks a
    /// Swift-concurrency COOPERATIVE thread instead, and that pool is only as wide as the core
    /// count: three of these in a ladder can hold a large fraction of it for the whole 2s budget at
    /// first open, when the runtime is also draining a queue and racing the bound itself.
    ///
    /// The bound is the part that makes it more than a slow path. `CoreRuntime.boundedResult`
    /// answers nil past 2 seconds by racing the work against a `Task.sleep`, and the sleeper needs a
    /// free cooperative thread to resume on -- so a blocking call on the pool can delay the very
    /// timeout that exists to bound it. Blocking belongs on a queue that is allowed to block.
    private static func attributionToken() async -> String? {
        await withCheckedContinuation { (continuation: CheckedContinuation<String?, Never>) in
            DispatchQueue.global(qos: .utility).async {
                continuation.resume(returning: try? AAAttribution.attributionToken())
            }
        }
    }
    #endif

    func coarseContext() -> CoarseContext {
        let version = ProcessInfo.processInfo.operatingSystemVersion
        let os = "\(version.majorVersion).\(version.minorVersion)"
        #if os(iOS)
        let deviceClass: String
        switch onMainThread({ UIDevice.current.userInterfaceIdiom }) {
        case .phone: deviceClass = "phone"
        case .pad: deviceClass = "tablet"
        default: deviceClass = "unknown"
        }
        #elseif os(macOS)
        let deviceClass = "desktop"
        #else
        let deviceClass = "unknown"
        #endif
        // `Locale.current.identifier` is the ICU form, not a language tag: it carries
        // `@calendar=...;numbers=...` keywords that a `_` -> `-` substitution leaves intact, and
        // `coarseContextSchema` caps this field at 35 characters inside a `.strict()` object.
        // Measured, with substitution applied: `th_TH@calendar=buddhist;numbers=thai` is 36,
        // `zh_Hans_CN@calendar=chinese;numbers=hanidec` 38,
        // `ar_EG@calendar=islamic-umalqura;numbers=arab` 44. Past the cap the whole first-open
        // 422s, and a 422 is permanent: the epoch is never registered, every queued event is held,
        // and the persisted body is re-sent verbatim forever. One long locale cost the install.
        //
        // Extensions such as calendar, numbering system, and region overrides are valid BCP-47,
        // but are not coarse context and can push an otherwise ordinary locale past the wire cap.
        // Emit only the language/script/region identity that attribution actually consumes.
        #if DEBUG
        let activeLocale = Self.localeOverrideForTesting ?? Locale.current
        #else
        let activeLocale = Locale.current
        #endif
        let language = activeLocale.language
        let tag = [
            language.languageCode?.identifier,
            language.script?.identifier,
            language.region?.identifier,
        ].compactMap { $0 }.joined(separator: "-")
        let locale = tag.count <= CoarseContext.localeMaxLength ? tag : nil
        let rawCountry = activeLocale.region?.identifier.uppercased()
        let country = rawCountry.flatMap { value in
            value.utf8.count == 2 && value.utf8.allSatisfy { 65...90 ~= $0 } ? value : nil
        }
        return CoarseContext(countryCode: country, osMajor: os, deviceClass: deviceClass, locale: locale)
    }

    func deviceSignals() -> DeviceSignals? {
        #if os(iOS)
        let screen = onMainThread { () -> DeviceSignals.Screen in
            let screen = UIScreen.main
            return DeviceSignals.Screen(
                w: Int(screen.bounds.width.rounded()),
                h: Int(screen.bounds.height.rounded()),
                scale: Double(screen.scale)
            )
        }
        let signals = DeviceSignals(
            deviceModel: Self.hardwareModel(),
            timezone: TimeZone.current.identifier,
            screen: screen
        )
        return signals.isEmpty ? nil : signals
        #else
        return nil
        #endif
    }

    #if os(iOS)
    /// `iPhone15,2`, not `iPhone`: UIDevice.model names only the family. A simulator's `uname` is the
    /// host's CPU, so it reports the simulated model instead.
    private static func hardwareModel() -> String? {
        #if targetEnvironment(simulator)
        return ProcessInfo.processInfo.environment["SIMULATOR_MODEL_IDENTIFIER"]
        #else
        var info = utsname()
        guard uname(&info) == 0 else { return nil }
        return withUnsafeBytes(of: &info.machine) { buffer in
            String(decoding: buffer.prefix { $0 != 0 }, as: UTF8.self)
        }
        #endif
    }
    #endif

    func appVersion() -> String {
        let info = Bundle.main.infoDictionary ?? [:]
        let version = info["CFBundleShortVersionString"] as? String ?? "unknown"
        let build = info["CFBundleVersion"] as? String ?? "unknown"
        return "\(version) (\(build))"
    }
}

#if os(iOS)
private func onMainThread<T: Sendable>(_ operation: @escaping @MainActor @Sendable () -> T) -> T {
    if Thread.isMainThread {
        return MainActor.assumeIsolated { operation() }
    }
    return DispatchQueue.main.sync {
        MainActor.assumeIsolated { operation() }
    }
}
#endif
