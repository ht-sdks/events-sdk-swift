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

### Push notification permission

`HightouchPush` includes the last known `os_notification_permission` on `registered` and `disabled`
push token events. It mirrors `UNAuthorizationStatus`: `authorized`, `provisional`, `ephemeral`,
`denied` or `not_determined`. If no permission is available yet or the status is unknown, the SDK
omits the property. This setting doesn't affect silent pushes.

The SDK checks automatically on initialization, when the app becomes active, and when a silent
push reaches `HightouchAppIntegration.application(_:didReceiveRemoteNotification:fetchCompletionHandler:)`.
Silent push handling waits up to one second for the check. If it times out, the SDK checks again
at the next opportunity.

With an APNs token and data collection enabled, a permission change queues a `registered` event
without waiting for the token heartbeat. Foreground updates use the normal analytics batch.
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
