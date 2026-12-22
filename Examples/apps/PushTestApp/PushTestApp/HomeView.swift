import SwiftUI
import UIKit
import UserNotifications
@_spi(HightouchInternal) import HightouchPush

struct HomeView: View {
    @EnvironmentObject private var session: TestSession
    let onWipe: () -> Void
    @State private var badgeCount: String = "3"
    @State private var badgeStatus: String = "Set a badge, background the app, then inspect the app icon."

    private var parsedBadgeCount: Int? {
        Int(badgeCount.trimmingCharacters(in: .whitespaces))
    }

    var body: some View {
        DataCollectionPanel(onWipe: onWipe)
        badgeTestingPanel
    }

    private var badgeTestingPanel: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Badge Testing")
                .font(.headline)

            TextField("Badge count", text: $badgeCount)
                .textFieldStyle(.roundedBorder)
                .keyboardType(.numberPad)

            HStack {
                Button("Set Badge") {
                    setBadge()
                }
                .buttonStyle(.borderedProminent)
                .disabled(parsedBadgeCount == nil)

                Button("Reset Badge") {
                    resetBadge()
                }
                .buttonStyle(.bordered)
            }

            Toggle("Auto-clear on foreground", isOn: Binding(
                get: { session.config?.autoClearBadge ?? false },
                set: { newValue in
                    guard var config = session.config else { return }
                    config.autoClearBadge = newValue
                    config.save()
                    session.initialize(config)
                    badgeStatus = newValue
                        ? "Auto-clear enabled. Set a badge, background, then reopen the app."
                        : "Auto-clear disabled."
                }
            ))

            Text(badgeStatus)
                .font(.caption)
                .foregroundColor(.secondary)
        }
        .padding()
        .background(Color(.secondarySystemBackground))
        .cornerRadius(12)
    }

    private func setBadge() {
        guard let count = parsedBadgeCount else { return }
        Task {
            await HightouchPush.setBadge(count)
            await MainActor.run {
                badgeStatus = "Set badge to \(max(0, count)). Background the app to inspect the icon."
            }
        }
    }

    private func resetBadge() {
        Task {
            await HightouchPush.resetBadge()
            await MainActor.run {
                badgeStatus = "Reset badge to 0. Background the app to confirm it cleared."
            }
        }
    }
}

private struct SDKStatus {
    let isDataCollectionEnabled = HightouchPush.isDataCollectionEnabled
    let userId = HightouchPush.userId
    let anonymousId = HightouchPush.anonymousId
    let link = String(describing: HightouchPush.linkState)
    let deletion = String(describing: HightouchPush.dataDeletionStatus)
    let diagnostics = HightouchPush.mobileDiagnostics
}

private struct DataCollectionPanel: View {
    @EnvironmentObject private var session: TestSession
    let onWipe: () -> Void

    @State private var status = SDKStatus()
    @State private var pushPermission = "checking…"
    @State private var lastAction: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Local & server state")
                .font(.headline)

            statusRow(
                "Data Collection Enabled",
                value: status.isDataCollectionEnabled ? "true" : "false",
                identifier: "status.dataCollectionEnabled",
                valueColor: status.isDataCollectionEnabled ? .green : .red
            )
            statusRow("Local user ID", value: status.userId ?? "none", identifier: "status.userId")
            statusRow("Anonymous ID", value: status.anonymousId, identifier: "status.anonymousId")
            statusRow("Link state", value: status.link, identifier: "status.link")
            statusRow("Data deletion", value: status.deletion, identifier: "status.deletion")
            statusRow("Push Permission", value: pushPermission, identifier: "status.pushPermission")
            statusRow("APNs", value: session.apnsStatus, identifier: "status.apnsToken")
            Button("Request APNs callback") { session.requestAPNs() }
            DisclosureGroup("Mobile diagnostics") {
                ForEach(status.diagnostics.sorted(by: { $0.key < $1.key }), id: \.key) { key, value in
                    statusRow(key, value: value, identifier: "status.\(key)")
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }

            Divider()

            Toggle("Analytics enabled", isOn: $session.analyticsEnabled)
                .accessibilityIdentifier("analytics.enabled")

            Button {
                setDataCollectionEnabled(false)
            } label: {
                Text("Stop Data Collection")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            .accessibilityIdentifier("dataCollection.stopButton")

            Button {
                setDataCollectionEnabled(true)
            } label: {
                Text("Start Data Collection")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .accessibilityIdentifier("dataCollection.startButton")

            Button(role: .destructive) {
                wipeData()
            } label: {
                Text("Wipe Data")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            .accessibilityIdentifier("dataCollection.wipeButton")

            Text(lastAction ?? hint)
                .font(.caption)
                .foregroundColor(.secondary)
                .accessibilityIdentifier("dataCollection.lastAction")
        }
        .padding()
        .background(Color(.secondarySystemBackground))
        .cornerRadius(12)
        .onAppear {
            refresh()
        }
        .onReceive(Timer.publish(every: 1, on: .main, in: .common).autoconnect()) { _ in
            status = SDKStatus()
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
            refresh()
        }
    }

    private var hint: String {
        status.isDataCollectionEnabled
            ? "Stop pauses collection and keeps the user. Wipe Data also asks Hightouch to delete this device's record and logs out."
            : "Data collection is off: events are dropped on this device. Tap Start Data Collection before logging in to resume."
    }

    private func statusRow(
        _ label: String,
        value: String,
        identifier: String,
        valueColor: Color = .primary
    ) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label)
                .font(.caption)
                .foregroundColor(.secondary)
            Text(value)
                .font(.caption.monospaced())
                .foregroundColor(valueColor)
                .textSelection(.enabled)
                .accessibilityIdentifier(identifier)
        }
    }

    private func setDataCollectionEnabled(_ enabled: Bool) {
        if !enabled { session.cancelLogin() }
        HightouchPush.setDataCollectionEnabled(enabled)
        lastAction = enabled
            ? "Started data collection. Request an APNs callback to re-enroll after deletion."
            : "Stopped data collection. Events are dropped on this device; the user is kept."
        refresh()
    }

    private func wipeData() {
        session.cancelLogin()
        HightouchPush.wipeData()
        lastAction = "Stopped collection and logged out. Check Data deletion for the server outcome."
        refresh()
        onWipe()
    }

    private func refresh() {
        status = SDKStatus()
        Task {
            let description = await Self.pushPermissionDescription()
            await MainActor.run {
                pushPermission = description
            }
        }
    }

    nonisolated private static func pushPermissionDescription() async -> String {
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        switch settings.authorizationStatus {
        case .notDetermined: return "not determined"
        case .denied: return "denied"
        case .authorized: return "authorized"
        case .provisional: return "provisional"
        default: return "other (\(settings.authorizationStatus.rawValue))"
        }
    }
}
