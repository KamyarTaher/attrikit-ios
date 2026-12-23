import CryptoKit
import Foundation

struct DeviceEvidence: Codable, Equatable, Sendable {
    let idfa: UUID?
    let idfv: UUID?

    /// How the device records which IDFA the server holds, without keeping a second copy of it.
    static func digest(_ idfa: UUID) -> String {
        FunnelIdentity.sha256(idfa.uuidString.lowercased())
    }
}

/// The user id and the hashes that describe the same person, changed together so that one person's
/// id never leaves with another's hashes.
struct UserIdentity: Equatable, Sendable {
    private(set) var userID: String?
    private(set) var hashes = FunnelIdentity()
    /// `FunnelIdentity.owner(for:)` of the user the hashes belong to. It outlives a sign-out, so the
    /// next user is told apart from the same one coming back. Nil until a user id claims the hashes.
    private(set) var owner: String?

    init() {}

    /// Restores a stored record. One written before owners existed belongs to the id stored with it.
    init(userID: String?, hashes: FunnelIdentity, owner: String?) {
        self.userID = userID
        self.hashes = hashes
        self.owner = owner ?? userID.flatMap(FunnelIdentity.owner(for:))
    }

    /// A nil id is a sign-out: the hashes stay, still owned by whoever left. An id of someone else
    /// drops them, and an id that follows hashes no one owns claims them.
    mutating func setUserID(_ newID: String?) {
        userID = newID
        guard let newID else { return }
        let newOwner = FunnelIdentity.owner(for: newID)
        if owner != nil, owner != newOwner { hashes = FunnelIdentity() }
        owner = newOwner
    }

    /// Returns whether anything changed. After a sign-out, new hashes start the next person's record
    /// instead of completing the previous one's, a value both share included.
    @discardableResult
    mutating func add(_ incoming: FunnelIdentity) -> Bool {
        guard !incoming.isEmpty else { return false }
        let previous = self
        if userID == nil, owner != nil {
            hashes = incoming
            owner = nil
        } else {
            hashes = hashes.merged(with: incoming)
        }
        return self != previous
    }

    /// Someone who had an id has signed out and no one has followed. Their hashes are kept on the
    /// device for their return and describe nobody who is present.
    var isSignedOut: Bool { userID == nil && owner != nil }

    /// The hashes a request may carry: those of whoever is present.
    var presentHashes: FunnelIdentity { isSignedOut ? FunnelIdentity() : hashes }

    /// Whether a first open built for `previous` may describe someone who is no longer present. A
    /// person who corrects or completes their own values has not left.
    func dropped(from previous: UserIdentity) -> Bool {
        isSignedOut
            || (previous.owner != nil && previous.owner != owner)
            || previous.hashes.merged(with: hashes) != hashes
    }

    /// Returns whether anything changed.
    @discardableResult
    mutating func apply(_ change: IdentityChange) -> Bool {
        switch change {
        case .user(let id):
            let previous = self
            setUserID(id)
            return self != previous
        case .hashes(let hashes):
            return add(hashes)
        case .reset:
            let previous = self
            self = UserIdentity()
            return self != previous
        }
    }
}

/// One call of the host about its user. Those made before the stored record is read are kept in order
/// and replayed on top of it: a sign-out followed by another person's email cannot be told from the
/// email alone once they are collapsed into one value.
enum IdentityChange: Equatable, Sendable {
    case user(String?)
    case hashes(FunnelIdentity)
    case reset
}

struct FunnelIdentity: Codable, Equatable, Sendable {
    let emailHash: String?
    let phoneHash: String?
    /// The same number without its "+": Meta matches on digits only, while `phoneHash` stays E.164.
    let phoneDigitsHash: String?
    let firstNameHash: String?
    let lastNameHash: String?
    let dobHash: String?
    /// Normalized gender token ("m" or "f"); hashed server-side where required by Meta CAPI.
    let gender: String?

    #if DEBUG
    private static let localeOverrideLock = NSLock()
    private nonisolated(unsafe) static var _localeCountryCodeOverrideForTesting: String?
    static var localeCountryCodeOverrideForTesting: String? {
        get {
            localeOverrideLock.lock()
            defer { localeOverrideLock.unlock() }
            return _localeCountryCodeOverrideForTesting
        }
        set {
            localeOverrideLock.lock()
            _localeCountryCodeOverrideForTesting = newValue
            localeOverrideLock.unlock()
        }
    }
    #endif

    init(
        email: String? = nil,
        phone: String? = nil,
        firstName: String? = nil,
        lastName: String? = nil,
        dateOfBirth: String? = nil,
        gender: String? = nil,
        defaultCountryCode: String? = nil
    ) {
        emailHash = email.flatMap(Self.normalizedEmail).map(Self.sha256)
        let number = phone.flatMap { Self.normalizedPhone($0, defaultCountryCode: defaultCountryCode) }
        phoneHash = number.map(Self.sha256)
        phoneDigitsHash = number.map { Self.sha256(String($0.dropFirst())) }
        firstNameHash = firstName.flatMap(Self.normalizedName).map(Self.sha256)
        lastNameHash = lastName.flatMap(Self.normalizedName).map(Self.sha256)
        dobHash = dateOfBirth.flatMap(Self.normalizedDateOfBirth).map(Self.sha256)
        self.gender = gender.flatMap(Self.normalizedGender)
    }

    init(
        emailHash: String?,
        phoneHash: String?,
        phoneDigitsHash: String? = nil,
        firstNameHash: String? = nil,
        lastNameHash: String? = nil,
        dobHash: String? = nil,
        gender: String? = nil
    ) {
        self.emailHash = emailHash
        self.phoneHash = phoneHash
        self.phoneDigitsHash = phoneDigitsHash
        self.firstNameHash = firstNameHash
        self.lastNameHash = lastNameHash
        self.dobHash = dobHash
        self.gender = gender
    }

    var isEmpty: Bool {
        emailHash == nil
            && phoneHash == nil
            && phoneDigitsHash == nil
            && firstNameHash == nil
            && lastNameHash == nil
            && dobHash == nil
            && gender == nil
    }

    func merged(with incoming: FunnelIdentity) -> FunnelIdentity {
        FunnelIdentity(
            emailHash: incoming.emailHash ?? emailHash,
            phoneHash: incoming.phoneHash ?? phoneHash,
            phoneDigitsHash: incoming.phoneDigitsHash ?? phoneDigitsHash,
            firstNameHash: incoming.firstNameHash ?? firstNameHash,
            lastNameHash: incoming.lastNameHash ?? lastNameHash,
            dobHash: incoming.dobHash ?? dobHash,
            gender: incoming.gender ?? gender
        )
    }

    /// Whose hashes these are, for one user id: a digest, so a signed-out id is not kept on disk.
    /// Nil for RevenueCat's anonymous ids, which name no one yet: the account id that follows one is
    /// the same person signing up.
    static func owner(for userID: String) -> String? {
        userID.hasPrefix("$RCAnonymousID:") ? nil : sha256(userID)
    }

    static func normalizedEmail(_ value: String) -> String? {
        let normalized = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return normalized.isEmpty ? nil : normalized
    }

    static func normalizedName(_ value: String) -> String? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let nfc = trimmed.precomposedStringWithCanonicalMapping
        var filtered = String.UnicodeScalarView()
        var afterNonLatinLetter = false
        for scalar in nfc.unicodeScalars {
            if isLatinLetter(scalar) {
                for decomposed in String(scalar).decomposedStringWithCanonicalMapping.unicodeScalars {
                    if decomposed.properties.generalCategory != .nonspacingMark, isUnicodeLetter(decomposed) {
                        filtered.append(decomposed)
                    }
                }
                afterNonLatinLetter = false
            } else if isUnicodeLetter(scalar) {
                filtered.append(scalar)
                afterNonLatinLetter = true
            } else if scalar.properties.generalCategory == .nonspacingMark
                        || scalar.properties.generalCategory == .spacingMark {
                if afterNonLatinLetter {
                    filtered.append(scalar)
                }
            } else {
                afterNonLatinLetter = false
            }
        }
        let normalized = String(filtered).lowercased().precomposedStringWithCanonicalMapping
        return normalized.isEmpty ? nil : normalized
    }

    static func normalizedDateOfBirth(_ value: String) -> String? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        let utf8 = Array(trimmed.utf8)
        let year: Int
        let month: Int
        let day: Int
        if utf8.count == 8 {
            guard let y = parseAsciiDigits(utf8[0..<4]),
                  let m = parseAsciiDigits(utf8[4..<6]),
                  let d = parseAsciiDigits(utf8[6..<8]) else { return nil }
            year = y; month = m; day = d
        } else if utf8.count == 10 {
            let sep1 = utf8[4]
            let sep2 = utf8[7]
            guard sep1 == sep2, sep1 == 45 || sep1 == 47 else { return nil } // '-' or '/'
            guard let y = parseAsciiDigits(utf8[0..<4]),
                  let m = parseAsciiDigits(utf8[5..<7]),
                  let d = parseAsciiDigits(utf8[8..<10]) else { return nil }
            year = y; month = m; day = d
        } else {
            return nil
        }

        guard (1900...2100).contains(year), (1...12).contains(month) else { return nil }
        guard (1...daysInGregorianMonth(year: year, month: month)).contains(day) else { return nil }
        return String(format: "%04d%02d%02d", year, month, day)
    }

    static func normalizedGender(_ value: String) -> String? {
        switch value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "m", "male":
            return "m"
        case "f", "female":
            return "f"
        default:
            return nil
        }
    }

    static func normalizedPhone(_ value: String, defaultCountryCode: String? = nil) -> String? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        var digits = ""
        for (offset, scalar) in trimmed.unicodeScalars.enumerated() {
            if scalar.value >= 48, scalar.value <= 57 {
                digits.unicodeScalars.append(scalar)
            } else if scalar == "+" {
                guard offset == 0 else { return nil }
            } else if CharacterSet.whitespacesAndNewlines.contains(scalar)
                        || "()-./".unicodeScalars.contains(scalar) {
                continue
            } else {
                return nil
            }
        }
        guard !digits.isEmpty else { return nil }

        let hasPlus = trimmed.hasPrefix("+")
        let hasDoubleZero = !hasPlus && trimmed.hasPrefix("00")
        let explicitInternational = hasPlus || hasDoubleZero
        if hasDoubleZero {
            digits.removeFirst(min(2, digits.count))
        }

        if explicitInternational {
            guard (8...15).contains(digits.count), digits.first != "0" else { return nil }
            return "+" + digits
        }

        let country = resolvedCountryCode(explicit: defaultCountryCode)
        let callingCode = country.flatMap { isoCallingCodes[$0] }

        if digits.hasPrefix("0") {
            if digits.hasPrefix("00") { return nil }
            guard let country, let callingCode else { return nil }
            if keepTrunkZeroCountries.contains(country) {
                digits = callingCode + digits
            } else {
                digits = callingCode + digits.dropFirst()
            }
            guard (8...15).contains(digits.count), digits.first != "0" else { return nil }
            return "+" + digits
        }

        if callingCode == "1", digits.count == 10 {
            digits = "1" + digits
        } else if let country, let callingCode,
                  let bounds = noTrunkPrefixLengthBounds[country],
                  bounds.contains(digits.count),
                  !(digits.hasPrefix(callingCode) && digits.count >= callingCode.count + bounds.lowerBound) {
            digits = callingCode + digits
        }

        guard (8...15).contains(digits.count), digits.first != "0" else { return nil }
        return "+" + digits
    }

    static func sha256(_ value: String) -> String {
        SHA256.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private static func isUnicodeLetter(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.properties.generalCategory {
        case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter:
            return true
        default:
            return false
        }
    }

    private static func isLatinLetter(_ scalar: Unicode.Scalar) -> Bool {
        guard isUnicodeLetter(scalar) else { return false }
        switch scalar.value {
        case 0x0041...0x005A, 0x0061...0x007A,
             0x00C0...0x00D6, 0x00D8...0x00F6, 0x00F8...0x024F,
             0x1E00...0x1EFF,
             0x2C60...0x2C7F,
             0xA720...0xA7FF,
             0xAB30...0xAB6F:
            return true
        default:
            return false
        }
    }

    private static func parseAsciiDigits(_ slice: ArraySlice<UInt8>) -> Int? {
        var total = 0
        for byte in slice {
            guard (48...57).contains(byte) else { return nil }
            total = total * 10 + Int(byte - 48)
        }
        return total
    }

    private static func daysInGregorianMonth(year: Int, month: Int) -> Int {
        switch month {
        case 1, 3, 5, 7, 8, 10, 12: return 31
        case 4, 6, 9, 11: return 30
        case 2:
            let isLeap = (year % 4 == 0 && year % 100 != 0) || (year % 400 == 0)
            return isLeap ? 29 : 28
        default: return 0
        }
    }

    private static func validIsoCountryCode(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines).uppercased(),
              trimmed.utf8.count == 2,
              trimmed.utf8.allSatisfy({ (65...90).contains($0) }) else {
            return nil
        }
        return trimmed
    }

    private static func currentLocaleCountryCode() -> String? {
        #if DEBUG
        if let override = localeCountryCodeOverrideForTesting {
            return validIsoCountryCode(override)
        }
        #endif
        let identifier: String?
        if #available(iOS 16, macOS 13, *) {
            identifier = Locale.current.region?.identifier
        } else {
            identifier = Locale.current.regionCode
        }
        return validIsoCountryCode(identifier)
    }

    private static func resolvedCountryCode(explicit: String?) -> String? {
        if let explicitCode = validIsoCountryCode(explicit) {
            return explicitCode
        }
        return currentLocaleCountryCode()
    }

    private static let keepTrunkZeroCountries: Set<String> = ["IT", "SM", "VA"]

    private static let noTrunkPrefixLengthBounds: [String: ClosedRange<Int>] = [
        "IS": 7...7,
        "NO": 8...8,
        "DK": 8...8,
        "SG": 8...8,
        "HK": 8...8,
        "MT": 8...8,
        "CY": 8...8,
        "EE": 7...8,
        "ES": 9...9,
        "PT": 9...9,
        "CZ": 9...9,
        "PL": 9...9,
        "LU": 8...9,
        "IT": 9...10,
        "GR": 10...10,
        "MX": 10...10,
    ]

    /// ITU-T E.164 calling codes keyed by ISO 3166-1 alpha-2 country/territory code.
    private static let isoCallingCodes: [String: String] = [
        "AD": "376", "AE": "971", "AF": "93", "AG": "1", "AI": "1", "AL": "355", "AM": "374",
        "AO": "244", "AQ": "672", "AR": "54", "AS": "1", "AT": "43", "AU": "61", "AW": "297",
        "AX": "358", "AZ": "994",
        "BA": "387", "BB": "1", "BD": "880", "BE": "32", "BF": "226", "BG": "359", "BH": "973",
        "BI": "257", "BJ": "229", "BL": "590", "BM": "1", "BN": "673", "BO": "591", "BQ": "599",
        "BR": "55", "BS": "1", "BT": "975", "BW": "267", "BY": "375", "BZ": "501",
        "CA": "1", "CC": "61", "CD": "243", "CF": "236", "CG": "242", "CH": "41", "CI": "225",
        "CK": "682", "CL": "56", "CM": "237", "CN": "86", "CO": "57", "CR": "506", "CU": "53",
        "CV": "238", "CW": "599", "CX": "61", "CY": "357", "CZ": "420",
        "DE": "49", "DJ": "253", "DK": "45", "DM": "1", "DO": "1", "DZ": "213",
        "EC": "593", "EE": "372", "EG": "20", "EH": "212", "ER": "291", "ES": "34", "ET": "251",
        "FI": "358", "FJ": "679", "FK": "500", "FM": "691", "FO": "298", "FR": "33",
        "GA": "241", "GB": "44", "GD": "1", "GE": "995", "GF": "594", "GG": "44", "GH": "233",
        "GI": "350", "GL": "299", "GM": "220", "GN": "224", "GP": "590", "GQ": "240", "GR": "30",
        "GT": "502", "GU": "1", "GW": "245", "GY": "592",
        "HK": "852", "HN": "504", "HR": "385", "HT": "509", "HU": "36",
        "ID": "62", "IE": "353", "IL": "972", "IM": "44", "IN": "91", "IO": "246", "IQ": "964",
        "IR": "98", "IS": "354", "IT": "39",
        "JE": "44", "JM": "1", "JO": "962", "JP": "81",
        "KE": "254", "KG": "996", "KH": "855", "KI": "686", "KM": "269", "KN": "1", "KP": "850",
        "KR": "82", "KW": "965", "KY": "1", "KZ": "7",
        "LA": "856", "LB": "961", "LC": "1", "LI": "423", "LK": "94", "LR": "231", "LS": "266",
        "LT": "370", "LU": "352", "LV": "371", "LY": "218",
        "MA": "212", "MC": "377", "MD": "373", "ME": "382", "MF": "590", "MG": "261", "MH": "692",
        "MK": "389", "ML": "223", "MM": "95", "MN": "976", "MO": "853", "MP": "1", "MQ": "596",
        "MR": "222", "MS": "1", "MT": "356", "MU": "230", "MV": "960", "MW": "265", "MX": "52",
        "MY": "60", "MZ": "258",
        "NA": "264", "NC": "687", "NE": "227", "NF": "672", "NG": "234", "NI": "505", "NL": "31",
        "NO": "47", "NP": "977", "NR": "674", "NU": "683", "NZ": "64",
        "OM": "968",
        "PA": "507", "PE": "51", "PF": "689", "PG": "675", "PH": "63", "PK": "92", "PL": "48",
        "PM": "508", "PR": "1", "PS": "970", "PT": "351", "PW": "680", "PY": "595",
        "QA": "974",
        "RE": "262", "RO": "40", "RS": "381", "RU": "7", "RW": "250",
        "SA": "966", "SB": "677", "SC": "248", "SD": "249", "SE": "46", "SG": "65", "SH": "290",
        "SI": "386", "SJ": "47", "SK": "421", "SL": "232", "SM": "378", "SN": "221", "SO": "252",
        "SR": "597", "SS": "211", "ST": "239", "SV": "503", "SX": "1", "SY": "963", "SZ": "268",
        "TC": "1", "TD": "235", "TG": "228", "TH": "66", "TJ": "992", "TK": "690", "TL": "670",
        "TM": "993", "TN": "216", "TO": "676", "TR": "90", "TT": "1", "TV": "688", "TW": "886",
        "TZ": "255",
        "UA": "380", "UG": "256", "US": "1", "UY": "598", "UZ": "998",
        "VA": "39", "VC": "1", "VE": "58", "VG": "1", "VI": "1", "VN": "84", "VU": "678",
        "WF": "681", "WS": "685",
        "XK": "383",
        "YE": "967", "YT": "262",
        "ZA": "27", "ZM": "260", "ZW": "263",
    ]
}
