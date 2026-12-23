# AttriKit for iOS

[![Swift versions](https://img.shields.io/endpoint?url=https%3A%2F%2Fswiftpackageindex.com%2Fapi%2Fpackages%2FKamyarTaher%2Fattrikit-ios%2Fbadge%3Ftype%3Dswift-versions)](https://swiftpackageindex.com/KamyarTaher/attrikit-ios)
[![Platforms](https://img.shields.io/endpoint?url=https%3A%2F%2Fswiftpackageindex.com%2Fapi%2Fpackages%2FKamyarTaher%2Fattrikit-ios%2Fbadge%3Ftype%3Dplatforms)](https://swiftpackageindex.com/KamyarTaher/attrikit-ios)

This is the iOS SDK of [AttriKit](https://attrikit.io), web-to-app attribution for iOS and Android
apps that buy ads. Campaign links record each click, this SDK reports the first open, and AttriKit
labels every install verified, matched, estimated or organic, then calls each campaign scale, cut,
or hold from return after costs. Conversions go back to Meta and TikTok; RevenueCat brings revenue
in and Superwall receives verified campaign context. [Docs](https://attrikit.io/en/docs/sdk-ios) ·
[Pricing](https://attrikit.io/en/pricing) · [MCP server](https://www.npmjs.com/package/@attrkit/mcp)

AttriKit is a consent-aware measurement SDK for first-open attribution, event delivery,
deferred links, and optional App Tracking Transparency evidence.

## Installation

Requires **iOS 16.0** or later (macOS 13.0 for host tooling). A target below that fails to resolve
with `The package product 'AttriKitCore' requires minimum platform version 16.0 for the iOS
platform`, which names the ceiling but not the fix, so it is stated here first.

In Xcode, choose **File > Add Package Dependencies** and enter:

```text
https://github.com/KamyarTaher/attrikit-ios
```

Select `AttriKitCore`. Add `AttriKitTracking` only when the app requests ATT,
`AttriKitLinkToken` only when it explicitly consumes a deferred-link token, and
`AttriKitSuperwall` only when it forwards Superwall paywall views.

For a package manifest:

```swift
dependencies: [
    // 2.7.0 is the floor: the first open carries the device model, time zone and screen
    // size from 2.7.0, and Google's EU consent needs 2.6.0. `from:` resolves the newest 2.x
    // release; an existing Package.resolved pinned below 2.7.0 must be updated.
    .package(url: "https://github.com/KamyarTaher/attrikit-ios", from: "2.7.0"),
]
```

Upgrading from 2.4.x? Read `CHANGELOG.md` first: `attribution(timeout:)` now answers an organic
install with `.unattributed`, and the first answer is no longer frozen for the process.

## Core setup

Configure the HTTPS ingest endpoint in the host app's Info.plist. The value is
`https://attrikit.io` for every workspace — one shared ingest host, and your publishable
key (`pk_…`) routes each event to your app:

```xml
<key>AttriKitEndpoint</key>
<string>https://attrikit.io</string>
```

In DEBUG builds you may point at `http://127.0.0.1:port` for a local capture stack. A
missing or invalid key traps in DEBUG and disables attribution — it never silently
targets another host.

Then start measurement at launch with `.measurementGranted`, the consent the integration in this
README gives every user (an app that links `AttriKitTracking` starts with `.trackingGranted` when
ATT is already authorized: see "App Tracking Transparency" below). Do not wait for the ATT answer:
the first open goes out without the IDFA, and a later ATT grant only adds it.

```swift
import AttriKitCore

AttriKit.start(apiKey: "YOUR_PUBLISHABLE_KEY", consent: .measurementGranted)
AttriKit.track(try AttriKitEvent("trial_started"), properties: ["plan": "annual"])
```

Do not put email addresses or phone numbers in event properties, and note what happens if you do:
the whole event is refused, not the offending property. The key check is a SUBSTRING match on
`email|e-mail|phone|mobile|address|name`, so `product_name`, `campaign_name` and `mobile_os` are
refused too. String values that look like an email or a phone number, or exceed 1024 bytes, refuse
the event the same way. The rejected key is logged; the value never is. When a user supplies
first-party funnel identity, use the dedicated API. It normalizes and SHA-256 hashes the
values synchronously on-device and never persists the raw input:

```swift
AttriKit.setFunnelIdentity(
    email: "person@example.com",
    phone: "+41 79 123 45 67",
    firstName: "Jane",
    lastName: "Doe",
    dateOfBirth: "1990-05-14",
    gender: "f",
    defaultCountryCode: "CH"
)
```

Phone numbers with a leading `+` or `00` use their explicit country code; local numbers fall back
to `defaultCountryCode` and then `Locale.current.region`. Both E.164 (`phone_hash`) and digits-only
(`phone_digits_hash`) SHA-256 digests are sent alongside SHA-256 hashes for `email`, `firstName`,
`lastName`, `dateOfBirth`, and normalized `gender` (`"m"` or `"f"`). The hashes are included in the
first first-open payload when set before startup and in a later identify payload when set after
startup.

## Custom events, user identity and attribution results

Event names must match `^[a-z][a-z0-9_.-]{0,127}$` (the constructor throws otherwise)
and are versioned with an integer:

```swift
AttriKit.track(try AttriKitEvent("stencil_created", version: 1),
               properties: ["template": .string("sleeve")])
```

Attach your own user id (opaque string, max 256 bytes; strings containing @ are
rejected, so emails are not accepted). This is the join key server-side webhooks
use. With RevenueCat, configure it as usual at launch and pass its app user id, then pass it again
every time it changes (after `logIn` or `logOut`), so later purchases still join the install. Calls
made before `start` has run are kept in order and applied once it runs:

```swift
Purchases.configure(withAPIKey: "appl_…")
// An app that links AttriKitTracking uses the launch lines of "App Tracking Transparency" below
// instead of this one: register the module first, and start with .trackingGranted when ATT is
// already authorized.
AttriKit.start(apiKey: "YOUR_PUBLISHABLE_KEY", consent: .measurementGranted)
AttriKit.setUserID(Purchases.shared.appUserID)

// Later, whenever the RevenueCat user changes:
_ = try await Purchases.shared.logIn(yourUserID)
AttriKit.setUserID(Purchases.shared.appUserID)
```

The values given to `setFunnelIdentity` belong to the user id they were set with, and another user's
id never travels with them. When someone signs in, call `setUserID` first and `setFunnelIdentity`
after it. Values set before the first user id, or under one of RevenueCat's anonymous ids, are linked
to the account's id that follows. When someone signs out, call `AttriKit.resetUser()`: it forgets the
user id and those values on the device, keeps the install and its attribution, and sends nothing.

Give each person one stable id, and never pass an id of your own for a guest: once two different ids
have been set on one phone, AttriKit cannot tell whose those values are and sends none of them for
that phone. RevenueCat's anonymous ids do not count. After a sign-out, the events of a guest or of a
RevenueCat anonymous id can still be matched with the values AttriKit already received for the person
before, until another user id is set.

Or the other way round: hand AttriKit's own installation id to your backend. `AttriKit.installID`
is the installation id the SDK is measuring under, spelled exactly as AttriKit sends it
(lowercase). A RevenueCat webhook whose `app_user_id` equals it is joined to the install directly,
and the same value works as Stripe checkout metadata or on your own user record. It is the id
AttriKit's own `start` established, never one read or created on the side, so it always matches
what the SDK sends: `nil` until `start` has run with measurement consent, `nil` while a
`deleteData()` request is pending, and `nil` whenever consent does not allow measurement
(unknown, denied or revoked), from the moment consent changes. `start` returns
before it has run, so read it with `await AttriKit.installID()`:

```swift
AttriKit.start(apiKey: "YOUR_PUBLISHABLE_KEY", consent: .measurementGranted)
Task {
    let installID = await AttriKit.installID()
    Purchases.configure(withAPIKey: "appl_…", appUserID: installID)
}
```

In this form RevenueCat is configured only once that `Task` has run, so nothing may touch
`Purchases.shared` before it (RevenueCat traps when it is read before `configure`), and a `nil`
answer configures RevenueCat with its own anonymous id, which joins nothing. An app that cannot
hold every RevenueCat call until then uses `setUserID` above instead.

The installation id changes only when AttriKit's own measurement does: a reinstall that did not
keep the Keychain, a completed deletion, or a launch whose Keychain could not be read.

Selling through StoreKit 2 without RevenueCat: set your app's App Store Server Notifications URL
(version 2, in App Store Connect) to the endpoint Dashboard → Integrations shows, and Apple reports
each purchase, renewal and refund to AttriKit itself, including the renewals it bills while the app
stays closed. Pass the installation id as the purchase's app account token, and every notification
of that purchase carries the key that joins it to this install:

```swift
if let installID = await AttriKit.installID(), let token = UUID(uuidString: installID) {
    _ = try await product.purchase(options: [.appAccountToken(token)])
} else {
    _ = try await product.purchase()
}
```

An app that already sets the app account token to its own user's UUID passes that same UUID string
to `AttriKit.setUserID` instead. With neither, a purchase still joins its install wherever Apple
signs its `appTransactionId` into the transaction: the SDK's first open has already verified it.

Read how the install was attributed (method, network, campaign, finality) to
personalize onboarding or paywall placements:

```swift
let result = await AttriKit.attribution(timeout: .seconds(2))
```

An organic install answers `.unattributed`, and `.attributed` carries the campaign together with
`adsetID`, `adID`, `campaignName`, `networkCampaignID` and, for a Matched install, `confidence`, as far
as the server has them. The first answer is `provisional` for 72 hours: the SDK keeps asking while
it is (5s, 30s, 5m, 1h, 3h, 6h after it arrives), so an install first answered organic can become
attributed. Subscribe to every change with `AttriKit.attributionUpdates()`.

Campaign-link tokens (`ak1_…`) make attribution deterministic when they reach the SDK
through a universal link or an explicit, consented pasteboard read. The public token
APIs live in the AttriKitLinkToken module:

```swift
import AttriKitCore
import AttriKitLinkToken

_ = await AttriKit.handle(url)                        // universal links
let result = await AttriKitLinkToken.consumePasteboard()
// .consentRequired until consent is .trackingGranted; the call itself is the opt-in
```

First-open delivery is idempotent on the server (retries of the same install epoch
never double-count; a reinstall is recorded as its own epoch and classified
separately, never billed twice) and retried on a bounded schedule: one initial attempt plus up to six
retries (5s → 30s → 5m → 1h → 3h → 6h, within ~24h of the first failure). When first-open is
accepted but matching is still pending, the attribution poll is bounded the same way: it ramps from
250ms to a 5-second ceiling for the first minute, then follows that same ladder, waits at least as
long as a `Retry-After` header asks (clamped to six hours), and once the schedule is exhausted or the
~24h window closes it stops and leaves the result UNKNOWN: `attribution(timeout:)` answers
`.timedOut`, never `.unattributed`. Exhaustion means AttriKit stopped asking, not that the install
had no attribution, so claiming the stronger of the two would make a match that had simply not
landed yet wrong until the next launch asks again. A `provisional` answer keeps the poll running on
the ladder rungs (the 250ms ramp is only for the wait for a first answer); a settled one ends it.
Event batches
flush immediately after enqueue, retrying with backoff starting at one second and
capped at one minute. The full wire
contract lives at https://attrikit.io/en/docs/ingest-api.

To allow the retry ladder to request background execution, the host app must declare the SDK's
public `AttriKit.backgroundRetryTaskIdentifier` in its Info.plist. If this declaration is absent,
iOS rejects the submission and AttriKit reports the failure through the system log:

```xml
<key>BGTaskSchedulerPermittedIdentifiers</key>
<array>
    <string>io.attrikit.sdk.retry</string>
</array>
```

## Events your ad networks optimise on

Each connected Meta or TikTok destination names one sender per event family (install, session,
trial, subscription, purchase, refund, paywall, business): AttriKit's SDK, RevenueCat or your
servers. A destination receives a family's events from its sender only, so a purchase RevenueCat
reports is not sent a second time from the SDK. With RevenueCat connected, assign Purchases,
Subscriptions and Refunds to RevenueCat in the destination's Event senders card, and Trials too
when the app does not track `trial_started` itself.

Meta and TikTok optimise on standard events only. On their web events, the default, AttriKit
renames these canonical events; every other name, `checkout_started` included, arrives as a custom
event under its own name, usable for reporting and audiences:

| Canonical event | Standard name |
| --- | --- |
| `first_open` (sent by the SDK) | `Lead` |
| `trial_started`, `intro_started` | `StartTrial` |
| `subscription_started`, `rc_trial_converted` (a trial's first paid renewal, from RevenueCat) | `Subscribe` |
| `purchase`, `purchase_completed`, `subscription_renewed` | `Purchase` |
| `paywall_viewed`, `paywall_view` | `ViewContent` |
| `paywall_plan_selected` | `InitiateCheckout` |

A `Purchase` needs a numeric `value` of zero or more and an ISO 4217 `currency`, for example
`["value": 9.99, "currency": "USD"]`; an event without both keeps its own name and arrives as a
custom event, which value bidding cannot use. A destination whose renewal setting is `custom` sends
`subscription_renewed` under its own name, so `Purchase` counts one-time purchases only.

Meta destinations send website events unless their credential sets `actionSource` to `app` (a
dataset linked to a Meta app), and TikTok destinations unless they set `eventSource` to `app`. App
events are sent under the canonical names above (`first_open`, `purchase`, ...), not renamed, so
Meta and TikTok receive them as custom events, not as their standard events, and a campaign that
can only optimise on a standard event gets none from them. Keep the website default unless the
campaign is built on custom app events. Set these up with the
[Meta guide](https://attrikit.io/en/docs/integrations/meta) and the
[TikTok guide](https://attrikit.io/en/docs/integrations/tiktok). Google receives nothing yet: until
Google approves AttriKit as an app analytics provider, every Google upload is refused with
`google_certification_required`.

## Engagement signals

After `AttriKit.start`, core measurement tracks foreground sessions by default. Each
completed session uses the existing event batch transport to send a `session_end` v1
event with `duration_ms` and the install-scoped `session_index`. Background interruptions
of 30 seconds or less retain the current session index; a longer gap starts the next one.

No session event is recorded unless measurement consent allows it. To opt out, disable
session tracking before startup (or at any later point):

```swift
AttriKit.setSessionTrackingEnabled(false)
```

## Campaign-personalized paywalls

Hand attribution to Superwall as user attributes, and refresh them when the answer changes. The
bridge is vendor-neutral, so it works without linking Superwall into AttriKitCore:

```swift
import AttriKitCore
import SuperwallKit

// At launch, after AttriKit.start and Superwall.configure.
Task {
    for await update in AttriKit.attributionUpdates() {
        // Every later placement can target user.attrkit_status, user.attrkit_network, ...
        Superwall.shared.setUserAttributes(update.userAttributes)
    }
}
```

`userAttributes` always carries `attrkit_status`: `attributed`, `device_matched`, `organic`,
`pending`, `consent_required` or `timed_out`, so a context without a campaign still says why.
`attrkit_finality` follows once the server answered. A deterministic match adds
`attrkit_method`, `attrkit_network`, `attrkit_campaign_id`, `attrkit_source_type`, and, when the
server has them, `attrkit_campaign_name`, `attrkit_network_campaign_id`, `attrkit_adset_id` and
`attrkit_ad_id`. Every other `attrkit_` key is present with a `nil` value: Superwall's
`setUserAttributes` merges and removes a key set to `nil`, so a key from an earlier answer (the ad
set of a provisional Meta match that Apple Ads replaced, or a campaign from before consent was
withdrawn) never stays on the user. The dictionary is `[String: String?]` and passes to
`setUserAttributes` as is. The stream publishes only real changes, starting with the current state.
`AttriKit.userAttributes(timeout:)` answers the same dictionary once.

`AttriKit.placementParameters(timeout:)` keeps its contract: those campaign keys for a
deterministic match, and an empty dictionary for anything else, so `isEmpty` still means "no
verified campaign":

```swift
let parameters = await AttriKit.placementParameters(timeout: .seconds(2))
Superwall.shared.register(placement: "onboarding_paywall", params: parameters)
```

Neither dictionary carries a campaign for unresolved, organic, matched, modeled, or otherwise
non-deterministic attribution. AttriKit never turns a modeled campaign estimate or a Matched
install into a user-level paywall decision; `attrkit_status` says `device_matched` so you can
still see one arrived.

To record paywall views, add the `AttriKitSuperwall` product and forward Superwall's events. It
does not depend on SuperwallKit: conform Superwall's event type once, in your own target.

```swift
import AttriKitSuperwall
import SuperwallKit

extension SuperwallEventInfo: AttriKitSuperwallEventConvertible {
    public var attriKitSuperwallEvent: AttriKitSuperwallEvent {
        if case .paywallOpen(let paywall) = event {
            return AttriKitSuperwallEvent(
                name: event.description,
                paywallIdentifier: paywall.identifier,
                placement: paywall.presentedByPlacementWithName
            )
        }
        return AttriKitSuperwallEvent(name: event.description)
    }
}

// In your SuperwallDelegate:
func handleSuperwallEvent(withInfo eventInfo: SuperwallEventInfo) {
    AttriKitSuperwall.handle(eventInfo)
}
```

A paywall open becomes the canonical `paywall_viewed` event (sent to ad networks as
`ViewContent`). Superwall's `transaction_complete` is deliberately not recorded as a purchase: it
is an unverified client callback, and with RevenueCat connected the purchase would count twice.

## Apple Ads token

The first-open carries Apple's AdServices token when iOS provides one inside the 2-second
first-open bound. `AttriKit.appleAdsTokenStatus()` says how its collection ended (`collected`,
`unavailable`, `unsupported`, `timed_out`) and whether the first-open carrying it was delivered;
the same outcome travels to AttriKit as the `X-AttriKit-ASA-Token` request header. Apple's token
expires after 24 hours, so a first-open that waited that long in the retry schedule is sent with a
fresh one, and a collection that timed out is tried again on the next attempt, both only while the
server has not yet received the first-open.

## Conversion values (SKAdNetwork and AdAttributionKit)

Make AttriKit the single writer of your conversion values:

```swift
let schema = try AttriKitConversionSchema(
    version: 1,
    revenueThresholds: [5, 10, 20, 50],   // cumulative revenue, in `currency`
    currency: "USD",
    activationEvent: "onboarding_completed"
)
AttriKit.configureConversionValues(schema)   // before AttriKit.start
```

Fine values are 0 for an install, 1 for activation, 2 for a trial, then one per revenue bucket
from 3 (any revenue) upward; coarse values are `low` once engaged, `medium` for a trial, `high` once
paid. Tracked events raise the value by themselves: the activation event, `trial_started` or
`intro_started`, and `purchase`, `purchase_completed`, `subscription_started` or
`subscription_renewed` with a numeric `value` and the schema's `currency`. Values only ever go up,
and the window locks at the top bucket.

An app whose trials and purchases reach AttriKit from RevenueCat, and are not tracked on the
device, raises the value itself, from the purchase result its own code already receives:

```swift
AttriKit.recordConversion(.trialStarted)   // a trial or introductory offer began
AttriKit.recordConversion(.revenue(9.99))  // an amount charged, in the schema's currency
```

`recordConversion` only updates the conversion value on the device: it sends no event and adds no
revenue to AttriKit, so it never counts a purchase RevenueCat reports a second time. This is also
how a Superwall app, which must not track `transaction_complete` as a purchase (above), keeps its
values moving. AttriKit stores each postback's fine and coarse values as Apple sends them, without
decoding them against your schema, so keep each schema version and its `revenueThresholds` in your
own records, and give the same buckets to any ad network that asks for your conversion value
mapping.

Do not call SKAdNetwork or AdAttributionKit update APIs yourself: a second writer overwrites these
values, and the postback decodes against the wrong schema. The update goes through SKAdNetwork, which Apple mirrors into AdAttributionKit.

## EU consent for Google (EEA, UK, Switzerland)

Google requires, for every user in the EEA, the UK and Switzerland, whether EU rules apply and the
user's `ad_user_data` and `ad_personalization` consents. From 2.6.0 AttriKit reads them from the
IAB TCF consent your consent management platform stores on the device (the standard `IABTCF_`
keys), with no code, and sends them to Google with each event. To stop reading them, call this
before `start`:

```swift
AttriKit.setTCFDataCollectionEnabled(false)
```

If you collect consent without a TCF platform, set the answers yourself. They take precedence
over TCF and are kept until you clear them:

```swift
AttriKit.setGoogleConsent(eea: true, adUserData: true, adPersonalization: false)
AttriKit.clearGoogleConsent()
```

These answers only go to Google. `AttriKit.setConsent` stays AttriKit's own consent.

## App Tracking Transparency (optional)

Add the `AttriKitTracking` product only if the app needs IDFA-based advertising
measurement. The host—not the package—must include this exact Info.plist key before
calling `requestConsent()`; Apple's ATT API can terminate an app that calls it without a
usage description:

```xml
<key>NSUserTrackingUsageDescription</key>
<string>We use your device identifier to measure advertising performance.</string>
```

AttriKit starts at launch, never waiting for the ATT prompt, and ATT only ever upgrades its
consent. Launch and the prompt are two separate places in your code:

- **At launch**, start with `.trackingGranted` when ATT is already authorized and
  `.measurementGranted` otherwise. `ATTrackingManager.trackingAuthorizationStatus` answers that
  without showing a prompt. Do not use `AttriKitTracking.advertisingIdentifier` for it: it is also
  `nil` on an authorized device that reports an all-zero IDFA, such as the Simulator, and starting
  that install under `.measurementGranted` would withdraw the tracking consent it gave. Reading
  `AttriKitTracking.vendorIdentifier` before `start` registers the tracking module, so the first
  open carries the IDFV.
- **Where your UI asks for tracking** (after onboarding, for example), call `requestConsent()`
  once and pass a grant on.

```swift
import AppTrackingTransparency
import AttriKitCore
import AttriKitTracking

// At launch, every launch. Never shows the ATT prompt.
_ = AttriKitTracking.vendorIdentifier   // registers the module: the first open carries the IDFV
AttriKit.start(
    apiKey: "YOUR_PUBLISHABLE_KEY",
    consent: ATTrackingManager.trackingAuthorizationStatus == .authorized ? .trackingGranted : .measurementGranted
)

// Only where your UI asks for tracking, for example after onboarding.
Task {
    if await AttriKitTracking.requestConsent() == .trackingGranted {
        AttriKit.setConsent(.trackingGranted)
    } // any other answer: leave measurement as it is
}
```

Before the answer, and after a denial, AttriKit's servers deliver the install's events to your
connected destinations without the IDFA; a grant adds it. Pass on a grant only.
`requestConsent()` answers `.denied` when the user declined ATT, and `.unknown` where ATT is
unavailable or the usage description is missing; neither is a measurement answer, and passing
either to AttriKit would stop measuring an install the integration above measures. If your app
offers its own opt-out of measurement, start a user who took it with `.revoked` on every launch,
from your app's stored choice, and do not call `setConsent(.trackingGranted)` for them: it would
measure them again. Because the launch check reads the current ATT setting, a user who turns
tracking off in iOS Settings is started under `.measurementGranted` on the next launch, and
AttriKit records the withdrawal (below).

If `requestConsent()` is called while the application is inactive or backgrounded, it waits for
the next active state before invoking Apple's ATT prompt and records that wait in the system log.

`AttriKitTracking.advertisingIdentifier` is non-nil only while ATT is authorized and
never returns Apple's all-zero sentinel. `AttriKitTracking.vendorIdentifier` exposes
IDFV without requiring ATT. Once the tracking module has been used, AttriKit forwards
IDFV and, only when authorized, IDFA in the first-open payload and later identify
payloads. On macOS, ATT is unavailable and `requestConsent()` returns `.unknown`.

AttriKit keeps an IDFA only for an install it holds as tracking-consented, so the SDK first sends
a tracking consent receipt and sends the IDFA in an identify payload once AttriKit has accepted
that receipt, in the same launch. Passing the answer only to `start(apiKey:consent:)` on a later
launch works the same way.

On later launches, passing the ATT answer to `start` sends nothing more once AttriKit holds it. An
app that instead starts every launch with `.measurementGranted` and passes the grant to
`setConsent` once running also sends nothing. A `.measurementGranted` given to `start` for an
install AttriKit holds as tracking-consented is held until the app calls `setConsent` or first
leaves the foreground: a tracking grant passed to `setConsent` replaces it, and otherwise it is sent
as a withdrawal, which is also how AttriKit learns that ATT was turned off in Settings. No IDFA is
sent while consent is not `.trackingGranted`.

The tracking and link-token module manifests carry no `NSPrivacyTracking` and no
`NSPrivacyTrackingDomains` key, because the SDK cannot know the runtime `AttriKitEndpoint`
and Apple's TN3181 rejects a manifest that declares `NSPrivacyTracking=true` with an empty
domain list. Their collected data types still carry the tracking flag, which is what the
App Store answers below declare.

**Do not add `attrikit.io` to `NSPrivacyTrackingDomains`.** Keep the ingest host (`attrikit.io`)
out of `NSPrivacyTrackingDomains`, in your app's own privacy manifest as in AttriKit's. iOS
blocks every request to a domain listed there while the user has not allowed tracking, and that
host receives the first open, events, consent receipts and `deleteData()` (`/v1/privacy/delete`)
requests of every user: listing it stops measurement and erasure for everyone who declined ATT
or was never asked. AttriKit's module manifests have kept it out since 2.2.1 (2.2.0 listed it).
AttriKit gates the IDFA on ATT authorization at runtime instead.

**What your app's own manifest declares.** It depends on the other tracking domains your app
contacts, never on AttriKit:

- An app with other tracking SDKs sets `NSPrivacyTracking=true` and lists those SDKs' tracking
  domains in `NSPrivacyTrackingDomains`, never `attrikit.io`.
- An app with no other tracking domain omits `NSPrivacyTracking` and `NSPrivacyTrackingDomains`, or
  sets `NSPrivacyTracking=false`, rather than listing `attrikit.io`: TN3181 rejects
  `NSPrivacyTracking=true` with an empty domain list.
- Either way, the tracking use of what AttriKit sends is declared in App Store Connect, in the App
  Privacy answers under "What your app must declare" below, which must stay accurate, and
  `NSUserTrackingUsageDescription` stays in Info.plist. There is no separate host for IDFA traffic.

## Revocation and deletion identity

`AttriKit.setConsent(.revoked)` clears queued measurement data, rotates the install epoch,
and resets the persisted session counter so later consent cannot relink activity across
the revocation boundary. The stable `installation_id` remains only as the erasure anchor
for `AttriKit.deleteData()`. A deletion request persists that installation/epoch pair as a
retry tombstone, reports success only after the server confirms deletion, and then removes
the remaining local anchor.

## What your app must declare

App Store Connect answers are app-level and must include AttriKit plus the rest of the
host app. For a host using the SDK exactly as documented above, enter these rows under
**App Privacy > Data Collection**:

### Core only

| App Store Connect data type | Linked to user | Used for tracking | Purposes |
| --- | --- | --- | --- |
| Identifiers > Device ID | Yes | Yes when a Meta, TikTok or Google destination is connected; otherwise No | App Functionality; Analytics; Developer's Advertising or Marketing |
| Usage Data > Product Interaction | Yes | Yes when a Meta, TikTok or Google destination is connected; otherwise No | Analytics; Developer's Advertising or Marketing |
| Location > Coarse Location | Yes | Yes when a Meta or Google destination is connected; otherwise No | Analytics; App Functionality; Developer's Advertising or Marketing |
| Contact Info > Email Address | Yes | Yes when a Meta or TikTok destination is connected; otherwise No | Analytics; Developer's Advertising or Marketing |
| Contact Info > Phone Number | Yes | Yes when a Meta or TikTok destination is connected; otherwise No | Analytics; Developer's Advertising or Marketing |
| Contact Info > Name | Yes | Yes when a Meta destination is connected; otherwise No | Analytics; Developer's Advertising or Marketing |
| Other Data > Other Data Types | Yes | Yes when a Meta destination is connected; otherwise No | Analytics; Developer's Advertising or Marketing |

Declare these contact and demographic rows only when the host calls `setFunnelIdentity` with
the matching fields (`email`, `phone`, `firstName`/`lastName`, or `dateOfBirth`/`gender`).
The values are hashed on-device, but Apple still treats them as their underlying data types.

"Connected" means you set the destination up for this app in AttriKit. Answer a
conditional row Yes when one of the named destinations is connected, otherwise No. "What
AttriKit sends to the destinations you connect" below lists what each one receives.

The Device ID row also covers the IP address and user agent AttriKit's servers keep and
send: App Store Connect has no data type of its own for them, and Apple says to declare an
IP address under the type that matches its use, such as Device ID.

### Core + tracking

| App Store Connect data type | Linked to user | Used for tracking | Purposes |
| --- | --- | --- | --- |
| Identifiers > Device ID | Yes | Yes | App Functionality; Analytics; Developer's Advertising or Marketing |
| Usage Data > Product Interaction | Yes | Yes when a Meta, TikTok or Google destination is connected; otherwise No | Analytics; Developer's Advertising or Marketing |
| Location > Coarse Location | Yes | Yes when a Meta or Google destination is connected; otherwise No | Analytics; App Functionality; Developer's Advertising or Marketing |
| Contact Info > Email Address | Yes | Yes when a Meta or TikTok destination is connected; otherwise No | Analytics; Developer's Advertising or Marketing |
| Contact Info > Phone Number | Yes | Yes when a Meta or TikTok destination is connected; otherwise No | Analytics; Developer's Advertising or Marketing |
| Contact Info > Name | Yes | Yes when a Meta destination is connected; otherwise No | Analytics; Developer's Advertising or Marketing |
| Other Data > Other Data Types | Yes | Yes when a Meta destination is connected; otherwise No | Analytics; Developer's Advertising or Marketing |

If the host or another SDK links any other data with third-party data for targeted
advertising or advertising measurement, mark those rows as used for tracking too.

If the host sends purchase or subscription events, it must additionally declare
**Purchases > Purchase History**, linked to the user, used for tracking when a Meta,
TikTok or Google destination is connected (otherwise not), for **Analytics**, **App
Functionality** and **Developer's Advertising or Marketing**. Reconcile these rows
whenever host behavior or enabled SDK products change; an SDK privacy manifest does not
replace the app's answers in App Store Connect.

### What AttriKit sends to the destinations you connect

A Tracking "Yes" means Apple requires your app to get the user's permission through App
Tracking Transparency before tracking them. AttriKit's servers do not check that
permission. They send each event you map to a connected Meta, TikTok or Google
destination, with the data listed below, once the consent your app gave AttriKit for the
install allows measurement, whether the user allowed tracking, declined it or was never
asked. The integration shown above gives a user who declines the ATT prompt that
measurement consent. Of what destinations receive, only the IDFA, the tracking status sent
to each network and, when your app sets no Google consent of its own, Google's consent flags
follow the tracking consent your app passes to AttriKit. A declined tracking consent does not keep the IP address from Google: Google
loses it only in the cases its entry below names. No setting in AttriKit's dashboard or
API holds the rest back for a user who declined tracking.

AttriKit's servers send these, not the SDK, and only to the destinations you connect in
AttriKit. A destination receives only the events you map to it, and nothing for an install
whose AttriKit consent does not allow measurement. The country is the one AttriKit's
servers derive from the IP address the install's first open arrived from, else the ad
click's, unless the event carries its own `country_code` property. Properties you attach
to an event go to every destination you map the event to, so any personal data in them, a
country included, must be declared for those destinations too. They leave as you attached
them, with these changes: a purchase that carries `price_minor_units` and a currency but
no `value` gains a decimal `value` (Meta and TikTok then drop `price_minor_units`; Google
receives it as `value` and `currency_code`); a refund or chargeback leaves without
`price_minor_units`, and without `value`, `currency` or `currency_code` when it carried an
amount; and Meta and TikTok also receive the ID of the ad AttriKit attributed the install
to.

- **Meta (Conversions API).** The event's name, time and ID and its properties, including
  a purchase's value and currency. The IP address the install's first open arrived from,
  else the ad click's, and a user agent: that of the browser that clicked the ad when
  AttriKit has the click, else the app's. Both are unhashed, as Meta requires. A SHA-256
  hash of the install's country. A SHA-256 hash derived from the installation ID, as
  `external_id`. The SHA-256 email, phone, first-name, last-name, date-of-birth and gender
  hashes your app sent with `setFunnelIdentity`, or that your AttriKit link page captured.
  Meta's own click and browser IDs (`fbc`, `fbp`) when the ad click carried them. For an
  install matched on device signals, AttriKit's match confidence. Only when the user
  authorized tracking: the IDFA. Events sent to a dataset linked to a Meta app (`actionSource` set to `app`) also carry the bundle ID, the
  app and OS versions and whether the user authorized tracking.
- **TikTok (Events API 2.0).** The event's name, time, ID and properties, including a
  purchase's value and currency. The same IP address and user agent as Meta. The SHA-256
  email and phone hashes. On web events, the default: the installation-ID hash as
  `external_id`, and TikTok's own click and browser IDs (`ttclid`, `ttp`). On app events:
  the App Store ID, the app version and the user's ATT status, and the IDFA only when the
  user authorized tracking. For an install matched on device signals, AttriKit's match
  confidence. AttriKit sends TikTok no country of its own; a country in the event's
  properties reaches TikTok with them.
- **Google (App Conversion Tracking API).** Not sent today: until Google approves AttriKit as an
  app analytics provider, every Google upload is refused with `google_certification_required`
  and Google receives nothing. Once it is approved: the event type, time and properties, including
  value and currency. A first-open time and the app, OS and SDK versions, read from the
  event's own `first_open_at`, `app_version`, `os_version` and `sdk_version` properties: an
  event without them sends `unknown` for each version and its own time as the first-open
  time. The install's country as a plain two-letter code, and whether EU rules apply. One
  device ID: the IDFA when the user authorized tracking, else the IDFV when your app links
  `AttriKitTracking`, whatever the user answered to the ATT prompt, else an all-zero ID. A
  limit-ad-tracking flag, set unless the user authorized tracking, and Google's
  `ad_user_data` and `ad_personalization` consent flags. Google's click IDs (`gclid`,
  `gbraid`) when the ad click carried them. The user agent. The IP address, except where
  EU rules apply (by default, a user in the EEA, the UK or Switzerland, or whose country
  is unknown) and `ad_user_data` was not granted, or wherever your app or its consent
  platform passed an explicit `ad_user_data` denial (`setGoogleConsent` or IAB TCF).
  Outside EU rules and without that explicit denial, a user who declined tracking still has
  the IP address sent: the `ad_user_data` denial AttriKit derives from a declined tracking
  consent does not withhold it. Google receives no email, phone or installation-ID hash.

## Deferred link tokens (optional)

`AttriKitLinkToken` only accepts the server's versioned `ak1_` token format. The URL
query parameter remains `attrkit_token` for wire compatibility.

## License

MIT. See [LICENSE](LICENSE).
