@_spi(AttriKitTracking) import AttriKitCore
import Foundation
#if canImport(os)
import os
#endif

#if os(iOS)
import AdSupport
import AppTrackingTransparency
import UIKit
#endif

/// Optional ATT, IDFA, and IDFV support for AttriKit.
///
/// The host app must provide a non-empty `NSUserTrackingUsageDescription` in its
/// Info.plist before requesting authorization. Calling Apple's ATT API without
/// that exact key can terminate the host process. A safe declaration is:
///
/// ```xml
/// <key>NSUserTrackingUsageDescription</key>
/// <string>We use your device identifier to measure advertising performance.</string>
/// ```
///
/// Keep `attrikit.io` out of `NSPrivacyTrackingDomains` in both SDK and host app privacy
/// manifests: iOS blocks every request to a listed domain whenever ATT is not authorized,
/// which would disable non-ATT ingest and `/v1/privacy/delete`. Because Apple's TN3181
/// rejects a manifest that sets `NSPrivacyTracking` to `true` with an empty domain list,
/// this module manifest omits both top-level keys (while its Device ID entry keeps the
/// tracking flag). Host apps with no separate tracking-only domain should also omit both
/// keys or set `NSPrivacyTracking` to `false`, while keeping App Store Connect App Privacy
/// answers and `NSUserTrackingUsageDescription` accurate.
public enum AttriKitTracking {
    private static let systems = TrackingSystemRegistry()
    private static let applicationActivations = ApplicationActivationRegistry()

    /// Requests Apple's App Tracking Transparency authorization on iOS.
    ///
    /// If the application is not active, this call waits for activation and emits a diagnostic
    /// before invoking Apple's prompt API.
    ///
    /// Returns `.unknown` on platforms without ATT, while authorization is not
    /// determined, or when the host omitted `NSUserTrackingUsageDescription`.
    public static func requestConsent() async -> AttriKitConsent {
        registerEvidenceProvider()
        #if os(iOS)
        guard let usageDescription = Bundle.main.object(
            forInfoDictionaryKey: "NSUserTrackingUsageDescription"
        ) as? String, !usageDescription.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            AttriKit.refreshTrackingEvidence()
            return .unknown
        }
        #endif
        let applicationActivation = applicationActivations.current()
        if !(await applicationActivation.isActive()) {
            #if canImport(os)
            os_log(
                .info,
                "AttriKit: ATT authorization is waiting for the host application to become active."
            )
            #endif
            await applicationActivation.waitUntilActive()
        }
        let consent = Self.consent(for: await systems.current().requestAuthorization())
        AttriKit.refreshTrackingEvidence()
        return consent
    }

    /// The IDFA only while ATT is authorized. The all-zero sentinel is never returned.
    public static var advertisingIdentifier: UUID? {
        registerEvidenceProvider()
        let system = systems.current()
        guard system.authorizationStatus == .authorized,
              let identifier = system.advertisingIdentifier,
              identifier != zeroUUID else { return nil }
        return identifier
    }

    /// The app vendor identifier. It does not require ATT consent.
    public static var vendorIdentifier: UUID? {
        registerEvidenceProvider()
        return systems.current().vendorIdentifier
    }

    static func consent(for status: TrackingAuthorizationStatus) -> AttriKitConsent {
        switch status {
        case .authorized: .trackingGranted
        case .denied, .restricted: .denied
        case .notDetermined, .unavailable: .unknown
        }
    }

    static func configureForTesting(
        _ system: TrackingSystemProviding,
        applicationActivation: ApplicationActivationProviding = AlwaysActiveApplication()
    ) {
        systems.install(system)
        applicationActivations.install(applicationActivation)
        registerEvidenceProvider()
    }

    static func resetTestingConfiguration() {
        systems.install(AppleTrackingSystem())
        applicationActivations.install(AppleApplicationActivation())
        registerEvidenceProvider()
    }

    private static func registerEvidenceProvider() {
        AttriKit.registerTrackingEvidenceProvider(
            idfa: { AttriKitTracking.advertisingIdentifierWithoutRegistration },
            idfv: { AttriKitTracking.vendorIdentifierWithoutRegistration }
        )
    }

    private static var advertisingIdentifierWithoutRegistration: UUID? {
        let system = systems.current()
        guard system.authorizationStatus == .authorized,
              let identifier = system.advertisingIdentifier,
              identifier != zeroUUID else { return nil }
        return identifier
    }

    private static var vendorIdentifierWithoutRegistration: UUID? {
        systems.current().vendorIdentifier
    }
}

enum TrackingAuthorizationStatus: Sendable {
    case authorized
    case denied
    case restricted
    case notDetermined
    case unavailable
}

protocol TrackingSystemProviding: Sendable {
    var authorizationStatus: TrackingAuthorizationStatus { get }
    var advertisingIdentifier: UUID? { get }
    var vendorIdentifier: UUID? { get }
    func requestAuthorization() async -> TrackingAuthorizationStatus
}

protocol ApplicationActivationProviding: Sendable {
    func isActive() async -> Bool
    func waitUntilActive() async
}

private final class TrackingSystemRegistry: @unchecked Sendable {
    private let lock = NSLock()
    private var system: TrackingSystemProviding = AppleTrackingSystem()

    func install(_ system: TrackingSystemProviding) {
        lock.lock()
        self.system = system
        lock.unlock()
    }

    func current() -> TrackingSystemProviding {
        lock.lock()
        defer { lock.unlock() }
        return system
    }
}

private final class ApplicationActivationRegistry: @unchecked Sendable {
    private let lock = NSLock()
    private var applicationActivation: ApplicationActivationProviding = AppleApplicationActivation()

    func install(_ applicationActivation: ApplicationActivationProviding) {
        lock.lock()
        self.applicationActivation = applicationActivation
        lock.unlock()
    }

    func current() -> ApplicationActivationProviding {
        lock.lock()
        defer { lock.unlock() }
        return applicationActivation
    }
}

struct AlwaysActiveApplication: ApplicationActivationProviding {
    func isActive() async -> Bool { true }
    func waitUntilActive() async {}
}

private struct AppleApplicationActivation: ApplicationActivationProviding {
    func isActive() async -> Bool {
        #if os(iOS)
        return await MainActor.run { UIApplication.shared.applicationState == .active }
        #else
        return true
        #endif
    }

    func waitUntilActive() async {
        #if os(iOS)
        let activations = NotificationCenter.default.notifications(
            named: UIApplication.didBecomeActiveNotification
        )
        if await isActive() { return }
        for await _ in activations {
            if await isActive() { return }
        }
        #endif
    }
}

private struct AppleTrackingSystem: TrackingSystemProviding {
    var authorizationStatus: TrackingAuthorizationStatus {
        #if os(iOS)
        Self.map(ATTrackingManager.trackingAuthorizationStatus)
        #else
        .unavailable
        #endif
    }

    var advertisingIdentifier: UUID? {
        #if os(iOS)
        ASIdentifierManager.shared().advertisingIdentifier
        #else
        nil
        #endif
    }

    var vendorIdentifier: UUID? {
        #if os(iOS)
        onMainThread { UIDevice.current.identifierForVendor }
        #else
        nil
        #endif
    }

    func requestAuthorization() async -> TrackingAuthorizationStatus {
        #if os(iOS)
        return await withCheckedContinuation { continuation in
            DispatchQueue.main.async {
                ATTrackingManager.requestTrackingAuthorization { status in
                    continuation.resume(returning: Self.map(status))
                }
            }
        }
        #else
        return .unavailable
        #endif
    }

    #if os(iOS)
    private static func map(_ status: ATTrackingManager.AuthorizationStatus) -> TrackingAuthorizationStatus {
        switch status {
        case .authorized: .authorized
        case .denied: .denied
        case .restricted: .restricted
        case .notDetermined: .notDetermined
        @unknown default: .unavailable
        }
    }
    #endif
}

private let zeroUUID = UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0))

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
