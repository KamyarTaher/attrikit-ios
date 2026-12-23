import Foundation

let attriKitSDKVersion = "2.9.0"

struct ConsentPayload: Codable, Sendable {
    let state: AttriKitConsent
    let policyVersion: Int
    /// First-open only; a consent receipt leaves it nil, and nil is omitted from the JSON.
    var dma: DMAConsent? = nil

    enum CodingKeys: String, CodingKey {
        case state
        case policyVersion = "policy_version"
        case dma
    }
}

/// Google's three DMA values (`consent.dma` on the wire, packages/shared `dmaConsentSchema`): read
/// from the IAB TCF keys a consent management platform stored, or set by the app. An ad flag is
/// nil when there is nothing to say, and nil is omitted from the JSON.
struct DMAConsent: Codable, Equatable, Sendable {
    enum Source: String, Codable, Sendable {
        case tcf
        case manual
    }

    let eea: Bool
    let adUserData: Bool?
    let adPersonalization: Bool?
    let source: Source

    enum CodingKeys: String, CodingKey {
        case eea
        case adUserData = "ad_user_data"
        case adPersonalization = "ad_personalization"
        case source
    }
}

struct CoarseContext: Codable, Sendable {
    let countryCode: String?
    let osMajor: String
    let deviceClass: String
    /// Optional because it is optional on the wire, and because a locale we cannot render as a
    /// valid BCP-47 tag within the server's 35-character cap is better omitted than sent wrong:
    /// the envelope is `.strict()`, so one over-long value 422s the whole first-open, and a 422 is
    /// permanent. Swift synthesizes `encodeIfPresent` for optionals, so nil is omitted rather than
    /// encoded as null, which `z.string().optional()` would reject.
    let locale: String?

    /// The server's own cap (`coarseContextSchema`, packages/shared/src/ingestion.ts). Named here
    /// so the producer and the length test read the same number rather than two copies of it.
    static let localeMaxLength = 35

    enum CodingKeys: String, CodingKey {
        case countryCode = "country_code"
        case osMajor = "os_major"
        case deviceClass = "device_class"
        case locale
    }
}

/// What the device says about itself, for matching a first open to the ad click that preceded it
/// (`device_signals` on the wire, packages/shared `deviceSignalsSchema`). Each value is in the form
/// the click side reports it: the hardware model as Facebook's `FBDV` and Instagram's user agent
/// write it (`iPhone15,2`), the IANA time zone a landing page reads from `Intl`, and the screen in
/// points with its scale, which are Safari's CSS pixels and `devicePixelRatio`. Android has sent the
/// same object since its first release; before 2.7.0 iOS sent none, so an iOS install could only be
/// matched on its IP, timing and language.
///
/// The envelope is validated `.strict()` and a 422 is permanent, so a value outside the server's
/// caps is dropped here rather than sent: 128 characters, sides 1...16384, scale above 0 up to 8.
struct DeviceSignals: Codable, Equatable, Sendable {
    struct Screen: Codable, Equatable, Sendable {
        let w: Int
        let h: Int
        let scale: Double
    }

    static let textMaxLength = 128
    static let screenMaxSide = 16_384
    static let screenMaxScale = 8.0

    let deviceModel: String?
    let timezone: String?
    let screen: Screen?

    init(deviceModel: String?, timezone: String?, screen: Screen?) {
        self.deviceModel = Self.bounded(deviceModel)
        self.timezone = Self.bounded(timezone)
        self.screen = screen.flatMap { value in
            let sides = 1...Self.screenMaxSide
            let scaleValid = value.scale.isFinite && value.scale > 0 && value.scale <= Self.screenMaxScale
            return sides.contains(value.w) && sides.contains(value.h) && scaleValid ? value : nil
        }
    }

    var isEmpty: Bool { deviceModel == nil && timezone == nil && screen == nil }

    private static func bounded(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty, trimmed.count <= textMaxLength else { return nil }
        return trimmed
    }

    enum CodingKeys: String, CodingKey {
        case deviceModel = "device_model"
        case timezone, screen
    }
}

struct ExactTokenReference: Codable, Sendable {
    let token: String
    let kind: String
    let clipboardOptIn: Bool?

    enum CodingKeys: String, CodingKey {
        case token, kind
        case clipboardOptIn = "clipboard_opt_in"
    }
}

struct WebFirstPartyIdentity: Codable, Equatable, Sendable {
    let emailHash: String?
    let phoneHash: String?
    let phoneDigitsHash: String?
    let firstNameHash: String?
    let lastNameHash: String?
    let dobHash: String?
    let gender: String?

    init(_ identity: FunnelIdentity) {
        emailHash = identity.emailHash
        phoneHash = identity.phoneHash
        phoneDigitsHash = identity.phoneDigitsHash
        firstNameHash = identity.firstNameHash
        lastNameHash = identity.lastNameHash
        dobHash = identity.dobHash
        gender = identity.gender
    }

    enum CodingKeys: String, CodingKey {
        case emailHash = "email_hash"
        case phoneHash = "phone_hash"
        case phoneDigitsHash = "phone_digits_hash"
        case firstNameHash = "first_name_hash"
        case lastNameHash = "last_name_hash"
        case dobHash = "dob_hash"
        case gender
    }
}

/// Wire contract: UUIDs serialize lowercase (server HMAC derivation + idempotency keys
/// are lowercase; Swift's UUID.uuidString is uppercase).
@propertyWrapper
struct LowercaseUUID: Codable, Sendable, Equatable, Hashable {
    var wrappedValue: UUID
    init(wrappedValue: UUID) { self.wrappedValue = wrappedValue }
    init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        guard let id = UUID(uuidString: raw) else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "invalid uuid"))
        }
        wrappedValue = id
    }
    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(wrappedValue.uuidString.lowercased())
    }
}

struct FirstOpenEnvelope: Codable, Sendable {
    let schemaVersion = 1
    @LowercaseUUID var installationID: UUID
    @LowercaseUUID var installEpochID: UUID
    let occurredAt: Date
    let appVersion: String
    let coarseContext: CoarseContext
    let consent: ConsentPayload
    let appTransactionJWS: String?
    let asaToken: String?
    let exactTokenReference: ExactTokenReference?
    var webFirstParty: WebFirstPartyIdentity?
    let idfa: LowercaseUUID?
    let idfv: LowercaseUUID?
    let localLineagePresent: Bool
    let localEpochPresent: Bool
    /// Optional with a default so a body persisted by an earlier version decodes, and nil is omitted
    /// from the JSON, so an envelope without it is byte-identical to 2.6.1's.
    var deviceSignals: DeviceSignals? = nil
    /// Constant by construction, and that is a gap rather than a decision. `let` with an
    /// initializer is excluded from the synthesized memberwise initializer, so no call site can
    /// set it and `local_signals_conflict` is `false` in every envelope this SDK will ever send --
    /// which makes the server's `upgrade_or_restore` classification unreachable from iOS and makes
    /// "no conflict" indistinguishable from "the SDK cannot tell". Nothing in this SDK computes a
    /// conflict today (Storage derives only lineage and epoch presence) and Android never passes a
    /// non-default value either, so the field is currently inert on both platforms. Making it
    /// settable without a producer would only move the silence; giving iOS a real conflict signal
    /// is a product decision about the wire, not a repair.
    let localSignalsConflict = false

    enum CodingKeys: String, CodingKey {
        case schemaVersion = "schema_version"
        case installationID = "installation_id"
        case installEpochID = "install_epoch_id"
        case occurredAt = "occurred_at"
        case appVersion = "app_version"
        case coarseContext = "coarse_context"
        case consent
        case appTransactionJWS = "app_transaction_jws"
        case asaToken = "asa_token"
        case exactTokenReference = "exact_token_ref"
        case webFirstParty = "web_first_party"
        case idfa, idfv
        case localLineagePresent = "local_lineage_present"
        case localEpochPresent = "local_epoch_present"
        case localSignalsConflict = "local_signals_conflict"
        case deviceSignals = "device_signals"
    }
}

extension FirstOpenEnvelope {
    /// The same encoded envelope without the hashes of the person it was built for.
    static func withoutHashes(_ body: Data) -> Data {
        guard var object = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
              object.removeValue(forKey: CodingKeys.webFirstParty.rawValue) != nil,
              let rewritten = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes]) else { return body }
        return rewritten
    }
}

struct IdentifyEnvelope: Codable, Sendable {
    let schemaVersion = 1
    @LowercaseUUID var installationID: UUID
    @LowercaseUUID var installEpochID: UUID
    let occurredAt: Date
    let customerUserID: String?
    let emailHash: String?
    let phoneHash: String?
    let phoneDigitsHash: String?
    var firstNameHash: String? = nil
    var lastNameHash: String? = nil
    var dobHash: String? = nil
    var gender: String? = nil
    let exactTokenReference: ExactTokenReference?
    let idfa: LowercaseUUID?
    let idfv: LowercaseUUID?

    enum CodingKeys: String, CodingKey {
        case schemaVersion = "schema_version"
        case installationID = "installation_id"
        case installEpochID = "install_epoch_id"
        case occurredAt = "occurred_at"
        case customerUserID = "customer_user_id"
        case emailHash = "email_hash"
        case phoneHash = "phone_hash"
        case phoneDigitsHash = "phone_digits_hash"
        case firstNameHash = "first_name_hash"
        case lastNameHash = "last_name_hash"
        case dobHash = "dob_hash"
        case gender
        case exactTokenReference = "exact_token_ref"
        case idfa, idfv
    }
}

struct EventConsent: Codable, Sendable {
    let measurement: String
    let tracking: String
    let policyVersion: Int
    /// Optional on the wire and in the stored queue: an event queued by an earlier version decodes
    /// with nil, and nil is omitted from the JSON.
    var dma: DMAConsent? = nil

    enum CodingKeys: String, CodingKey {
        case measurement, tracking
        case policyVersion = "policy_version"
        case dma
    }
}

struct EventEnvelope: Codable, Sendable {
    let schemaVersion = 1
    @LowercaseUUID var eventID: UUID
    let eventName: String
    let eventVersion: Int
    let occurredAt: Date
    var sentAt: Date
    @LowercaseUUID var installationID: UUID
    @LowercaseUUID var installEpochID: UUID
    @LowercaseUUID var sessionID: UUID
    let source = "ios_sdk"
    let consent: EventConsent
    let properties: [String: AttriKitValue]

    enum CodingKeys: String, CodingKey {
        case schemaVersion = "schema_version"
        case eventID = "event_id"
        case eventName = "event_name"
        case eventVersion = "event_version"
        case occurredAt = "occurred_at"
        case sentAt = "sent_at"
        case installationID = "installation_id"
        case installEpochID = "install_epoch_id"
        case sessionID = "session_id"
        case source, consent, properties
    }
}

struct EventBatch: Codable, Sendable {
    let batchID: String
    let events: [EventEnvelope]

    enum CodingKeys: String, CodingKey {
        case batchID = "batch_id"
        case events
    }
}

struct FirstOpenResponse: Decodable, Sendable {
    let receiptID: String?
    let status: String
    let retryAfterMilliseconds: Int?
    let attribution: Attribution?

    enum CodingKeys: String, CodingKey {
        case receiptID = "receipt_id"
        case status
        case retryAfterMilliseconds = "retry_after_ms"
        case attribution
    }
}

/// `GET /v1/attribution/{install_epoch_id}`.
///
/// `status` is the attribution version's LIFECYCLE state (provisional, final, corrected, closed),
/// or `pending` with no row; `attribution_status` is the verdict (attributed, device_matched,
/// organic, pending, consent_required). The fields after `policy_version` were added by the server
/// on 2026-09-30 and are optional, so this build keeps decoding a server that predates them.
///
/// Synthesized Decodable on purpose, and pinned so by apps/link/src/ingestion/attribution-context.test.ts:
/// it ignores keys it does not name, which is what lets the server add keys without breaking the
/// binaries already in apps.
struct AttributionResponse: Decodable, Sendable {
    let status: String?
    let method: String?
    let sourceType: String?
    let network: String?
    let campaignID: String?
    let finality: String?
    let policyVersion: Int?
    let attributionStatus: String?
    let adsetID: String?
    let adID: String?
    let confidence: Double?
    let campaignName: String?
    let networkCampaignID: String?

    enum CodingKeys: String, CodingKey {
        case status, method, network, finality, confidence
        case sourceType = "source_type"
        case campaignID = "campaign_id"
        case policyVersion = "policy_version"
        case attributionStatus = "attribution_status"
        case adsetID = "adset_id"
        case adID = "ad_id"
        case campaignName = "campaign_name"
        case networkCampaignID = "network_campaign_id"
    }

    /// A 200 that is not an answer yet. The route answers "no row" with a 202 today, but a 200
    /// saying pending with no method must not be read as an organic install either.
    var isPending: Bool { method == nil && (status == "pending" || attributionStatus == "pending") }

    var attribution: Attribution? {
        guard let method, let finality, let policyVersion else { return nil }
        return Attribution(
            method: method,
            sourceType: sourceType,
            network: network,
            campaignID: campaignID,
            finality: finality,
            policyVersion: policyVersion,
            attributionStatus: attributionStatus,
            adsetID: adsetID,
            adID: adID,
            confidence: confidence,
            campaignName: campaignName,
            networkCampaignID: networkCampaignID
        )
    }
}

func attriKitJSONEncoder() -> JSONEncoder {
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .iso8601WithFractionalSeconds
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    return encoder
}

func attriKitJSONDecoder() -> JSONDecoder {
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601WithFractionalSeconds
    return decoder
}

/// One ISO-8601 formatter for the process, instead of one per encoded or decoded Date.
///
/// Building an `ISO8601DateFormatter` is what this costs: measured on this machine at 73.6us per
/// build against 0.85us per `string(from:)` on an already-built one, an 86x ratio over 2000 dates,
/// best-of-5. The strategies below run once per Date, so one encode of a full 100-event queue file
/// built 200 formatters, and the flush path re-encodes prefixes of it: that constant is why
/// `nextEventBatch` measured 13.384s at n=100 before the prefix count was bisected.
///
/// The formatter is configured in `init` and never mutated afterwards, and every use is inside the
/// lock. The lock is deliberate rather than a claim about `ISO8601DateFormatter`: Foundation
/// documents `DateFormatter` as thread-safe from iOS 7, and says nothing of the kind for this
/// class, so sharing one across threads without serializing is an assumption this SDK would be
/// making inside somebody else's app. An uncontended `NSLock` is nanoseconds against the 73.6us it
/// removes.
private final class ISO8601FractionalSecondsFormatter: @unchecked Sendable {
    static let shared = ISO8601FractionalSecondsFormatter()

    private let lock = NSLock()
    private let formatter: ISO8601DateFormatter

    private init() {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        self.formatter = formatter
    }

    func string(from date: Date) -> String {
        lock.lock()
        defer { lock.unlock() }
        return formatter.string(from: date)
    }

    func date(from string: String) -> Date? {
        lock.lock()
        defer { lock.unlock() }
        return formatter.date(from: string)
    }
}

private extension JSONEncoder.DateEncodingStrategy {
    static let iso8601WithFractionalSeconds = custom { date, encoder in
        var container = encoder.singleValueContainer()
        try container.encode(ISO8601FractionalSecondsFormatter.shared.string(from: date))
    }
}

private extension JSONDecoder.DateDecodingStrategy {
    static let iso8601WithFractionalSeconds = custom { decoder in
        let container = try decoder.singleValueContainer()
        let string = try container.decode(String.self)
        guard let date = ISO8601FractionalSecondsFormatter.shared.date(from: string) else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Invalid ISO-8601 timestamp")
        }
        return date
    }
}
