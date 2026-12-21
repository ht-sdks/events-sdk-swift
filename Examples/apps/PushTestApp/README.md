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

1. Follow the backend's `core/cep/mobile-api/LOCAL.md`: run `bin/cep-mobile-local`, then
   start Tilt with `-l cep -l events` and
   `LD_FLAG_OVERRIDES='{"cepMobileJwtSettings":true,"cepPushMockSkipDynamo":false}'`.
   Use a Mobile-enabled mock app so dispatch reads real device rows. Configure a push
   topic granted to the app, a mapped parent model and a distinct Push devices model for guests.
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
| `HIGHTOUCH_JWT_HOST` | `push-jwt.local.hightouch.dev`; clear to explicitly exercise a missing JWT |

Changing Mobile environments or selecting Legacy (clear the Mobile host first) can
decommission the previous installation. Use separate test installs for unrelated apps.
Enabling the JWT host or toggling auto-clear reinitializes the SDK and requests a fresh
token for a restored local user when collection is enabled. A failed token fetch never
silently becomes an unauthenticated identify. To test a missing token after using a valid
one, log out first to clear the SDK's in-memory session cache.

## Manual checks

- **Register:** allow notifications and wait for an OS callback and confirmed guest
  registration in Mobile diagnostics. Check the base URL, installation ID, versions,
  provider status and token suffixes. Request APNs callback asks iOS again; an unchanged
  token is not rotation. For a genuine token change check that `tokenVersion` advances
  without losing the link. Simulated notifications alone do not establish APNs ownership.
- **Consent:** as guest, read a topic then subscribe/unsubscribe. After login repeat as
  profile with a verified JWT. Also try Prepare for an update without reading the value.
  For a conflict, read the same profile/topic on two devices, save on one, then submit
  the old version on the other. Expect `409 stale_consent` (`staleConsent`); read and
  confirm again. A local invalidation may instead give `needsVersion`.
- **Link:** test Off, Warn and Enforce in the backend, with and without JWT. Compare the
  identify result, local user and confirmed link. Without JWT expect unverified, unverified
  with warning, and pending/rejected respectively. Supply a valid JWT and re-identify,
  switch users, then log out. Confirm guest state and paused delivery after unlink.
  Verify user inbox sync only after both link and token are confirmed.
- **Wipe:** stop collection, log out or wipe while offline, then reconnect and relaunch.
  Watch deletion status until resolved. Start collection and request a fresh OS callback;
  check the new installation ID and guest state. Check both DELETE routes at the gateway:
  no body, Content-Type or Transfer-Encoding, and absent or zero Content-Length.
- **Faults and dispatch:** in the private gateway drop the response *after commit* once for
  each write. Check state probes and idempotent lifecycle recovery, exact DELETE replay for
  wipe, and `indeterminate` without automatic replay for ambiguous consent. Seed both a
  legacy and a Mobile row for one test token and confirm a real mock dispatch selects the
  active Mobile device exactly once. Record only redacted outcomes.
- **Physical device:** check a silent push before first unlock after reboot and recovery
  on unlock, background completion of logout, reinstall, and backup restore to the same
  and a different device. Confirm no restored token alone can claim a new installation.
