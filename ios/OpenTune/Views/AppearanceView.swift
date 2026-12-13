import SwiftUI

/** Local appearance preferences; shared by the app and its player. */
struct AppearanceView: View {
    @EnvironmentObject private var library: Library
    @AppStorage("appearance.scheme") private var scheme = "system"
    @AppStorage("appearance.font") private var font = "system"
    @AppStorage("appearance.weight") private var weight = "regular"
    @AppStorage("player.background") private var background = "artwork"
    @AppStorage("player.lyricsPreview") private var lyricsPreview = true

    @State private var supaUrl = ""
    @State private var supaKey = ""
    @State private var displayName = ""
    @State private var email = ""
    @State private var password = ""
    @State private var advanced = false
    @State private var cloudBusy = false
    @State private var cloudNote: String?

    var body: some View {
        Form {
            Section {
                if library.cloudSignedIn {
                    LabeledContent("Account", value: library.cloudDisplayName ?? library.cloudEmail ?? "Signed in")
                    if let email = library.cloudEmail, !email.isEmpty {
                        LabeledContent("Email", value: email)
                    }
                    LabeledContent("Live sync", value: library.cloudRealtimeConnected ? "Connected" : "Idle")
                    Button(library.cloudSyncing ? "Syncing…" : "Sync now") {
                        Task { await library.syncCloudNow() }
                    }.disabled(library.cloudSyncing)
                    Button("Sign out", role: .destructive) {
                        library.signOutCloud()
                        cloudNote = "Signed out"
                    }
                } else {
                    Text(library.cloudConfigured ? "OpenMusic Cloud: Configured · Sign in or create an account" : "OpenMusic Cloud: Not configured")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    DisclosureGroup("Custom server (advanced)", isExpanded: $advanced) {
                        TextField("Supabase URL", text: $supaUrl)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                        SecureField("Anon / Publishable Key", text: $supaKey)
                        Button("Save Custom Server") {
                            library.configureCloudSync(url: supaUrl, anonKey: supaKey)
                            cloudNote = "Saved custom server"
                        }
                        .disabled(supaUrl.isEmpty || supaKey.isEmpty)
                    }
                    TextField("Display name (for new accounts)", text: $displayName)
                        .autocorrectionDisabled()
                    TextField("Email", text: $email)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    SecureField("Password", text: $password)
                    HStack {
                        Button(cloudBusy ? "Signing in…" : "Sign In") {
                            cloudBusy = true
                            if !supaUrl.isEmpty && !supaKey.isEmpty {
                                library.configureCloudSync(url: supaUrl, anonKey: supaKey)
                            }
                            Task {
                                let res = await library.signInCloud(email: email, password: password)
                                cloudBusy = false
                                switch res {
                                case .success: cloudNote = "Signed in and synced"
                                case let .failure(e): cloudNote = e.localizedDescription
                                }
                            }
                        }.disabled(cloudBusy || email.isEmpty || password.isEmpty)
                        Spacer()
                        Button("Create Account") {
                            cloudBusy = true
                            if !supaUrl.isEmpty && !supaKey.isEmpty {
                                library.configureCloudSync(url: supaUrl, anonKey: supaKey)
                            }
                            Task {
                                let res = await library.signUpCloud(email: email, password: password, displayName: displayName)
                                cloudBusy = false
                                switch res {
                                case let .success(ok): cloudNote = ok ? "Account created and synced" : "Check email to confirm"
                                case let .failure(e): cloudNote = e.localizedDescription
                                }
                            }
                        }.disabled(cloudBusy || email.isEmpty || password.isEmpty)
                    }
                }
                if let msg = cloudNote ?? library.cloudError {
                    Text(msg).font(.footnote).foregroundStyle(.secondary)
                }
            } header: {
                Text("OpenMusic Account")
            } footer: {
                Text("Sync playlists, liked songs, settings, and listening history across iOS, Android, and Windows. YouTube Music sign-in is optional — OpenMusic streams without a Google account.")
            }
            .onAppear {
                if supaUrl.isEmpty && supaKey.isEmpty && !library.cloudConfigured { advanced = true }
            }
            Section {
                Picker("Appearance", selection: $scheme) {
                    Text("Automatic").tag("system")
                    Text("Light").tag("light")
                    Text("Dark").tag("dark")
                }
            } footer: {
                Text("The player always shows on the colours of what's playing.")
            }
            Section("Fonts & readability") {
                Picker("Font", selection: $font) {
                    Text("System sans").tag("system")
                    Text("Rounded").tag("rounded")
                    Text("Serif").tag("serif")
                    Text("Monospace").tag("monospaced")
                }
                Picker("Text weight", selection: $weight) {
                    Text("Regular").tag("regular")
                    Text("Medium").tag("medium")
                    Text("Bold").tag("bold")
                }
                Text("OpenMusic").font(.system(size: 28, weight: chosenWeight, design: chosenDesign))
            }
            Section("Player") {
                Picker("Background", selection: $background) {
                    Text("Artwork colours").tag("artwork")
                    Text("Gradient").tag("gradient")
                    Text("AMOLED black").tag("amoled")
                }
                Toggle("Lyrics preview", isOn: $lyricsPreview)
            }
        }
        .navigationTitle("Settings")
    }

    private var chosenDesign: Font.Design { appFontDesign(font) }
    private var chosenWeight: Font.Weight { textWeight(weight) }
}

func appFontDesign(_ name: String) -> Font.Design {
    switch name { case "rounded": return .rounded; case "serif": return .serif; case "monospaced": return .monospaced; default: return .default }
}
func textWeight(_ name: String) -> Font.Weight {
    switch name { case "bold": return .bold; case "medium": return .medium; default: return .regular }
}
/** Light or dark as chosen; nil follows the phone. */
func appColorScheme(_ name: String) -> ColorScheme? {
    switch name { case "light": return .light; case "dark": return .dark; default: return nil }
}

/** The chosen look applied to the whole app: light or dark, the font's design and weight. */
struct AppReadability: ViewModifier {
    @AppStorage("appearance.scheme") private var scheme = "system"
    @AppStorage("appearance.font") private var font = "system"
    @AppStorage("appearance.weight") private var weight = "regular"
    func body(content: Content) -> some View {
        // Regular leaves each text's own weight alone.
        let chosen: Font.Weight? = weight == "regular" ? nil : textWeight(weight)
        if #available(iOS 16.1, *) {
            content.fontDesign(appFontDesign(font)).fontWeight(chosen).preferredColorScheme(appColorScheme(scheme))
        } else {
            content.font(.system(.body, design: appFontDesign(font))).fontWeight(chosen).preferredColorScheme(appColorScheme(scheme))
        }
    }
}
