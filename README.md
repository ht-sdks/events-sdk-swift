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

`HightouchPush` reports whether the user lets your app show notifications, so Hightouch can skip
visible pushes to devices that cannot show them. Every `registered` and `disabled` push token
event carries `os_notification_permission`, which mirrors `UNAuthorizationStatus`: `authorized`,
`provisional`, `ephemeral`, `denied` or `not_determined`. Silent pushes are sent regardless.

The SDK reads the permission on `initialize`, whenever the app becomes active (which includes the
moment the system permission alert closes), and when a silent push reaches
`HightouchAppIntegration.application(_:didReceiveRemoteNotification:fetchCompletionHandler:)`.
A change is sent straight away, without waiting for the token heartbeat.

To report the user's answer as soon as your own permission request returns, call
`refreshNotificationPermission()`:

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
