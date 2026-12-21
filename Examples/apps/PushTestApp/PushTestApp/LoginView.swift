import SwiftUI
import HightouchPush

struct LoginView: View {
    @EnvironmentObject private var session: TestSession
    @State private var userId: String = ""
    @State private var showSettings = false

    var body: some View {
        if let config = session.config {
            NavigationStack {
                ScrollView {
                    VStack(spacing: 16) {
                        TextField("User ID", text: $userId)
                            .textFieldStyle(.roundedBorder)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .accessibilityIdentifier("login.userIdField")
                        Button(config.jwtHost.isEmpty || config.region.isEmpty ? "Identify without JWT" : "Identify with JWT") {
                            session.identify(userId)
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(userId.isEmpty || session.identifying)
                        .accessibilityIdentifier("login.loginButton")

                        if session.identifying {
                            ProgressView("Identifying…")
                        } else if !session.identifyResult.isEmpty {
                            Text("Identify: \(session.identifyResult)")
                                .font(.callout.monospaced())
                                .accessibilityIdentifier("login.result")
                        }

                        Button("Logout", role: .destructive) {
                            session.cancelLogin()
                            HightouchPush.logout()
                            userId = ""
                        }
                        .accessibilityIdentifier("home.logoutButton")

                        NavigationLink("Subscription consent") { ConsentView(config: config) }
                        NavigationLink("Push data log") { SilentPushLogView() }

                        HomeView(onWipe: { userId = "" })
                            .id(config.writeKey)
                    }
                    .padding()
                }
                .navigationTitle("Push Test App")
                .toolbar {
                    Button("Settings", systemImage: "gearshape") { showSettings = true }
                }
                .sheet(isPresented: $showSettings) { SettingsView() }
            }
        } else {
            SettingsView()
        }
    }
}
