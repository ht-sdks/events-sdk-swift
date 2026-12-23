# Events SDK Swift

## Installing the SDK

This SDK is available through [**Swift Package Manager (SPM)**](https://www.swift.org/package-manager/).

### [Option 1] Xcode

1. Xcode 12: **File > Swift Packages > Add Package Dependency**
2. Xcode 13: **File > Add Packages…**
3. Search for `git@github.com:ht-sdks/events-sdk-swift.git`
4. Click **Add Package**.

### [Option 2] Package.swift

Add `git@github.com:ht-sdks/events-sdk-swift.git` to your package.swift file

### Braze destination

Starting with `events-sdk-swift` 2.0.0, add the `HightouchBraze` product from the
[separate Braze package](https://github.com/ht-sdks/events-sdk-swift-braze).
See [BrazeExample](https://github.com/ht-sdks/events-sdk-swift-braze/tree/main/Examples/apps/BrazeExample)
for an app that integrates both packages.

### Privacy manifest

The `Hightouch` and `HightouchPush` products each ship a `PrivacyInfo.xcprivacy` declaring the
data the SDK itself collects: User ID, Device ID, and Product Interaction. Xcode merges them into
your app's privacy report.

Data you pass in yourself, such as email, name, or phone number in `identify` traits or `track`
properties, is specific to your app. Declare those data types in your app's own privacy manifest.

## Mobile push (iOS and Mac Catalyst)

Add the `HightouchPush` product. Match the SDK mode to the push app's **immutable**
`registration_method`:

- `legacy`: keep `HightouchPushConfig(appId:)` without a region. Token events still
  work. Mobile registration returns `403 mobile_not_enabled` for these apps.
- `mobile_api`: set `mobileRegion`. The backend ignores legacy token events, including
  `deleted`. The Mobile API is separate from the events host and never falls back to
  legacy on error.

To migrate, **create a new Mobile push app** and use its UUID, topic grants and JWT
settings. Legacy preferences and Analytics identity do not migrate. The first Mobile
launch starts as a guest unless you explicitly identify the signed-in user.

```swift
import Hightouch
import HightouchPush

var push = HightouchPushConfig(appId: mobileAppUUID, mobileRegion: .awsUsEast1)
push.authDelegate = authDelegate // retain it; fetch JWTs from your authenticated backend
HightouchPush.initialize(analytics: analytics, config: push)

// At signed-in launch, before forwarding a fresh APNs callback:
if let pkid = appSession.signedInProfileID {
    HightouchPush.identify(userId: pkid)
}

// In application(_:didRegisterForRemoteNotificationsWithDeviceToken:) only:
HightouchPush.register(token: deviceToken)
```

Use `.awsUsEast1` or `.awsUsEast2`. If you parse a region with
`HightouchMobileRegion(rawValue:)`, reject unknown values rather than initializing a
legacy app. Set `push.installationObserver` to a retained `HightouchPushInstallationObserver`
to handle installation resets and deletion updates independently of authentication.
`hightouchPush(didReceiveAuthenticationNotice:)` distinguishes rejected operations
from accepted warnings. Never replay an accepted write.

The messages host is configured separately;
the regional east-2 gateway does not serve inbox requests. A user inbox sync waits
for confirmation of both the link and the token it will present. App extensions
never start the Mobile engine. Other platforms report `.unavailable(.unsupportedPlatform)`.

### Sign-in and recovery

- Pass the exact profile ID and matching JWT subject, including case, spaces and Unicode
  composition. Profile lookup may trim and lowercase the ID; authentication does not.
  The SDK never calls your backend or stores the JWT on disk. Never ship signing keys.
- `identify(userId:)` and the traits variants remain synchronous. Pass `jwt: nil`
  to get an async result without supplying a JWT directly. The SDK can still reuse
  a JWT held in memory for this sign-in or request one from the auth delegate.
  `.registrationRequired` keeps the sign-in pending and automatically continues
  after registration. Check `linkState` for the acknowledged state; `userId` is the
  desired local user. Direct calls to `Analytics` do not sign in or out of push.
- `HightouchPush.setJWT(jwt, forUserId: pkid)` resumes a blocked link for the current
  sign-in. Implement `HightouchPushAuthDelegate.hightouchPushJWT(forUserId:reason:)`
  for unattended recovery, including after relaunch. A rejected link stays pending;
  an accepted warning is a completed, unverified operation.
- To upgrade an unverified link, supply a fresh JWT through `identify` or `setJWT`.
  Calling `identify` without a JWT can also request one from the delegate. The SDK
  remembers tried tokens in memory for the current sign-in so an unverified reply
  doesn't trigger another link attempt with the same token. No logout is required.

When you already have a JWT, use the async overload. Reusing an existing link
does **not** verify the supplied JWT.

```swift
let result = await HightouchPush.identify(userId: pkid, jwt: jwt)
if case .reusedLink = result {
    // Consult HightouchPush.linkState for the existing link's verification status.
}
```

### Consent

Keep the choice with the preference displayed on screen. Copies share one use;
never replace it with a newer choice behind the user’s back. A full profile read needs a verified JWT.

```swift
if case .loaded(let displayed) = await HightouchPush.getSubscription(
    profileId: pkid, topicId: topicId, jwt: jwt
) {
    // After the user confirms this choice:
    let result = await HightouchPush.updateSubscription(
        displayed.choice, status: .unsubscribed, jwt: jwt
    )
}
```

For changes without display, use `.prepared(let choice)` from
`prepareSubscriptionUpdate(profileId:topicId:jwt:)`, or import a Consent Center version
with `HightouchPushSubscriptionChoice(profileId:topicId:externalVersion:)`.
For guests, pass the choice returned by `getGuestSubscription(topicId:)` to
`updateGuestSubscription(_:status:)`. A failed profile call never becomes a guest
call. Re-read and reconfirm after `.needsVersion` or `.staleConsent`.
`.savedUnverified` is complete. `.indeterminate(current:)` means a write may have
committed: the SDK never automatically repeats it, and a later read cannot prove who wrote.

### Cutover and deletion

**Release note — breaking change when opting into Mobile:** `context.device.token`
is omitted from all analytics events on that `Analytics` instance, including custom
events and push engagement. If your warehouse queries use the APNs token to group
events by installation, switch to `context.htevents.device_id` before cutover.
Legacy instances still include the token when available.

The installation gets a new device ID and a device-only Keychain secret. Only a
fresh OS callback can claim a token. If sign-in is already desired, registration
sets `startLinkIntent: true` and returns `link_pending` instead of enrolling a guest.
Otherwise the guest can make topic choices. Engagement stays on analytics.

`logout()` cancels a pending link or unlinks the device. The guest starts again at
topic defaults: subscribed for `opt_out`, unsubscribed for `opt_in`. Logout is not
an unsubscribe. `wipeData()` disables collection and requests
revocation. Check `dataDeletionStatus` or listen for the installation observer's callback.
If `linkState` after logout or `dataDeletionStatus` after a wipe reports
`.unavailable(.credentialStorage)`, the SDK retries when storage recovers in the
same process. If the app exits first, the request may not have reached disk.
On launch, retry any outstanding logout or wipe before signing in again.

`.noServerRecord` is not proof this request erased the record. Background delivery
is not guaranteed if the app never runs again. Delivered and queued analytics and
cached messages are not erased. After wipe or credential invalidation, enrollment
requires collection enabled and a new OS callback. The old identity and choices
are not replayed; explicitly identify again. A login during a wipe waits for the next installation.

With data collection off, logout, cancellation, wipe, unsubscribe and required
state/version reads still work. `analytics.enabled = false` suspends Mobile requests.
Setting it back to `true` wakes pending work, including safety requests even if
collection remains off. Changing or removing the Mobile configuration
revokes the previous installation first. **Roll forward after cutover**: binaries
without Mobile support cannot revoke a live link; pause server-side if needed.
See [PushTestApp](Examples/apps/PushTestApp/README.md) for local TLS setup and QA.

### Push notification permission

Mobile registration and token refresh include `osNotificationPermission` metadata.
Legacy mode includes the last known `os_notification_permission` on `registered` and `disabled`
push token events. It mirrors `UNAuthorizationStatus`: `authorized`, `provisional`, `ephemeral`,
`denied` or `not_determined`. If no permission is available yet or the status is unknown, the SDK
omits the property. This setting doesn't affect silent pushes.

The SDK checks automatically on initialization, when the app becomes active, and when a silent
push reaches `HightouchAppIntegration.application(_:didReceiveRemoteNotification:fetchCompletionHandler:)`.
Silent push handling waits up to one second for the check. If it times out, the SDK checks again
at the next opportunity.

With an APNs token and data collection enabled, a permission change triggers a token update
without waiting for the heartbeat. Only legacy foreground updates use the normal analytics batch.
You don't need to call the SDK after the permission prompt. To check immediately from your
authorization callback, you can optionally call `refreshNotificationPermission()`:

```swift
UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .badge, .sound]) { _, _ in
    HightouchPush.refreshNotificationPermission()
}
```

## Example

For example, in a lifecycle method such as `didFinishLaunchingWithOptions` in iOS:

```swift
import Hightouch

// ...

  var analytics: Analytics? = nil

  func application(_ application: UIApplication, didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?) -> Bool {
          // Override point for customization after application launch.
          let configuration = Configuration(writeKey: "WRITE_KEY")
              .trackApplicationLifecycleEvents(true)
              .flushInterval(10)

          analytics = Analytics(configuration: configuration)
          analytics?.track(name:"test track event")
          analytics?.track(name: "track with traits", properties:[
            "key_1" : "value_1",
            "key_2" : "value_2"
          ])
          analytics?.screen(title: "home")
  }
```
