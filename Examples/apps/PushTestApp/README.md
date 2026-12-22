# PushTestApp: Mobile push QA

Use a disposable workspace, mock app, test profiles and development signing credentials.
This is a source-built QA app: the Mobile URL override and diagnostics are SDK SPI, not
public configuration for binary consumers.

## Generate and build

From this directory, with Xcode and an iOS 17+ SDK:

```sh
brew install xcodegen
cp -n Config.xcconfig.example Config.xcconfig
xcodegen generate
xcodebuild -project PushTestApp.xcodeproj -scheme PushTestApp \
  -destination 'generic/platform=iOS Simulator' CODE_SIGNING_ALLOWED=NO build
```

This builds the app and its embedded notification service extension with the local Swift
package, not a released SDK. The unsigned build is a compile check. To run, open the
generated project, choose the PushTestApp scheme and select a simulator or device. For
a device set `PUSH_TEST_BUNDLE_ID` and `DEVELOPMENT_TEAM` in `Config.xcconfig` for
your provisioning profiles; enable Push Notifications on the app ID. The extension uses
the same bundle prefix. Regenerate after source or project spec changes. The generated
project and local xcconfig are ignored.

## Local services and TLS

1. In the backend checkout run `bin/cep-mobile-local` before Tilt reads the gateway
   environment. Start Tilt with `-l cep -l events` and
   `LD_FLAG_OVERRIDES='{"cepMobileApi":true,"cepPushMockSkipDynamo":false}'`.
   **Create a new mock push app after enabling the flag** and check its immutable
   `registration_method` is `mobile_api`. Configure JWT enforcement, grant `opt_in`
   and `opt_out` push topics, map the parent model and set up Push devices for guests.
2. Use the local TLS gateway. The Mac's `localhost:9097` is an upstream, **not an SDK
   base URL**. Route `https://cep-inapp-gateway.local.hightouch.dev` to that upstream,
   preserving paths (including `/v1/mobile` and `/v1/inapp`), methods, bodies and
   headers, without redirects. Add a separate private TLS route for the test token
   server below. If Tilt already supplies the gateway route, reuse it. For example, these
   are equivalent Caddy routes for a standalone simulator setup:

   ```caddyfile
   cep-inapp-gateway.local.hightouch.dev {
       bind 127.0.0.1
       tls internal
       reverse_proxy 127.0.0.1:9097
   }
   push-jwt.local.hightouch.dev {
       bind 127.0.0.1
       tls internal
       reverse_proxy 127.0.0.1:9098
   }
   ```

3. For the simulator, resolve both names on the Mac to the gateway (local DNS or
   `/etc/hosts`, `127.0.0.1` for the example). Use a certificate valid for each hostname.
   Trust the development CA on the Mac and install **only its public root certificate**
   into the booted simulator with `xcrun simctl keychain booted add-root-cert /path/to/root.crt`.
   On a device, localhost means the phone. Use private DNS resolving to the Mac's LAN
   address and a TLS listener reachable only from the test device (restrict access with
   your firewall or a private tunnel). Install the public CA profile and enable trust under
   Settings → General → About → Certificate Trust Settings. Allow local network access.
   Remove this test trust after QA. Never disable ATS or bypass certificate verification.
4. From the target's Safari check `https://cep-inapp-gateway.local.hightouch.dev/healthz`
   and `/readyz` without certificate warnings. A working Mac `curl` alone is not sufficient.

## Test JWT endpoint

Register a disposable RSA public key for the test app. Keep its private key outside the
checkout, app bundle and build settings. Run this Node.js fixture on the test backend:

```sh
QA_APP_ID='<mock app UUID>' QA_USERS='["test-a","test-b"," test-a "]' \
  QA_RSA_KEY_PATH='/private/path/to/test-key.pem' node test-token-server.mjs
```

Set `QA_KID` if needed for the registered key. The fixture binds `127.0.0.1:9098`,
accepts only the configured app and exact allowlisted IDs and issues five-minute tokens.
It **does not authenticate users**. Keep the proxy private too. Never use production keys
or expose it to the public network. Disable request/response and authorization logging.
An existing private backend can implement the same contract: `POST /push/jwt` with JSON
`{"userId":"test-a","appId":"<lowercase UUID>"}` returns `200 {"pkid":"test-a","jwt":"…"}`.
The app uses the returned `pkid` verbatim, including case and spaces. For re-identification
and profile consent it must match the existing profile byte-for-byte.

## Connect

Fill in `Config.xcconfig` before building, or use Settings → Save & Connect. Settings
overrides persist; Reset to Defaults followed by Save & Connect restores build values.
Use hostnames without schemes (`//` starts an xcconfig comment).

| Setting | Local value |
| --- | --- |
| `HIGHTOUCH_WRITE_KEY`, `HIGHTOUCH_APP_ID` | Mock workspace events write key and push app UUID |
| `HIGHTOUCH_API_HOST` | Your local **events** endpoint, including its `/v1` prefix where applicable. Blank uses SDK defaults, not the local gateway. |
| `HIGHTOUCH_MOBILE_REGION` | `aws-us-east-1` or `aws-us-east-2`; independent of the events host |
| `HIGHTOUCH_MOBILE_BASE_URL_HOST` | `cep-inapp-gateway.local.hightouch.dev` → `https://cep-inapp-gateway.local.hightouch.dev/v1/mobile`; blank selects the regional endpoint |
| `HIGHTOUCH_MESSAGES_HOST` | `cep-inapp-gateway.local.hightouch.dev`; independent of Mobile. The regional east-2 gateway does not serve inbox requests. |
| `HIGHTOUCH_JWT_HOST` | `push-jwt.local.hightouch.dev`; clear to skip fetching a JWT |

Legacy requires a `legacy` app UUID and blank Mobile region and host. Changing environments
can revoke the previous Mobile installation. Use separate installs for unrelated apps.
On reconnect with a JWT host configured, the sample requests a fresh JWT for a restored
Mobile user if collection is enabled. A failed fetch stops identification.
**Identify without fetching JWT** passes `jwt: nil` in Mobile mode. The SDK can still
reuse a JWT from memory for that sign-in. To test a missing token, log out, clear the
JWT host, save and reconnect, then identify.

## Manual checks

- **Upgrade:** sign in on a legacy app, then connect with the new Mobile UUID and region.
  Expect guest registration after a fresh OS callback, not a link to the Analytics ID.
  A Mobile request using the legacy UUID gets `403 mobile_not_enabled`. Legacy token
  events, including `deleted`, have no effect on the Mobile app.
- **Signed-in launch:** on a fresh install set `PUSH_TEST_MANUAL_APNS=1` in the Xcode
  scheme. Identify first (`registrationRequired`), then tap **Request APNs callback**.
  Inspect the gateway: `startLinkIntent: true`, `link_pending`, link version 0, intent
  ID equal to the registration idempotency key, then PUT link without another intent.
  With Enforce and no JWT, log out while pending and confirm DELETE cancels the intent.
- **Link:** with no JWT, Off accepts unverified, Warn adds a warning, Enforce rejects.
  Retry a pending sign-in with a valid JWT. For an unverified link, switch to Enforce
  and identify the same user with a fresh JWT: expect one new intent and a verified
  link without logging out. Identify the verified user again: `reusedLink` is not
  fresh verification. Check inbox sync waits for confirmed link and token. A real
  APNs rotation advances `tokenVersion` without losing the link; simulated pushes alone
  don't establish ownership.
- **Consent:** as guest, change each topic, link a user, then log out. Read again:
  `opt_out` defaults to subscribed, `opt_in` to unsubscribed. As a verified profile,
  try Read and Prepare. Save the same topic on another device, then submit the old
  opaque version. Expect `409 stale_consent` or local `needsVersion`; read and reconfirm.
- **Resume:** disable **Analytics enabled**, stop data collection and log out. Re-enable
  Analytics without foregrounding or restarting collection. Check pending unlink runs
  once. Repeat with **Wipe Data** and watch deletion status. Test offline recovery
  across relaunch. Start collection and request a fresh OS callback for a new guest
  installation. Both DELETE routes must be bodyless with no Content-Type or
  Transfer-Encoding and absent or zero Content-Length.
- **Faults and dispatch:** in the private gateway drop the response *after commit* once for
  each write. Check state probes and idempotent lifecycle recovery, exact DELETE replay for
  wipe, and `indeterminate` without automatic replay for ambiguous consent. In a workspace
  with separate legacy and Mobile apps, wait for warehouse snapshots, then check mock
  sends reach each eligible device once and respect guest choices. Record only redacted outcomes.
- **Physical device:** check a silent push before first unlock after reboot and recovery
  on unlock, background completion of logout, reinstall, and backup restore to the same
  and a different device. Confirm no restored token alone can claim a new installation.
