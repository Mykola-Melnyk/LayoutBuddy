import SwiftUI
import ServiceManagement

struct SettingsView: View {
    @ObservedObject var dictionary: UserDictionary

    init(dictionary: UserDictionary = .shared) {
        self.dictionary = dictionary
    }

    var body: some View {
        TabView {
            GeneralSettingsView()
                .tabItem { Text("General") }
            ShortcutsSettingsView()
                .tabItem { Text("Shortcuts") }
            DictionarySettingsView(dictionary: dictionary)
                .tabItem { Text("Dictionary") }
        }
        .padding(20)
        .frame(width: 860)
    }
}

private struct DictionarySettingsView: View {
    @ObservedObject var dictionary: UserDictionary

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("English and Ukrainian: words treated as correctly spelled, so LayoutBuddy won't auto-convert them. Add words via right-click → Services, or below.\nAlways convert: words to convert into whenever they come out typed in the other layout — add “claude” and “сдфгву” always becomes “claude”.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            HStack(alignment: .top, spacing: 16) {
                DictionaryColumn(title: UserDictionary.Language.english.displayName,
                                 words: dictionary.english,
                                 add: { dictionary.add($0, to: [.english]) },
                                 remove: { dictionary.remove($0, from: .english) })
                DictionaryColumn(title: UserDictionary.Language.ukrainian.displayName,
                                 words: dictionary.ukrainian,
                                 add: { dictionary.add($0, to: [.ukrainian]) },
                                 remove: { dictionary.remove($0, from: .ukrainian) })
                DictionaryColumn(title: "Always convert",
                                 words: dictionary.alwaysConvert,
                                 add: { dictionary.addAlwaysConvert($0) },
                                 remove: { dictionary.removeAlwaysConvert($0) })
            }
            Spacer()
        }
    }
}

private struct DictionaryColumn: View {
    let title: String
    let words: [String]
    let add: (String) -> Void
    let remove: (String) -> Void
    @State private var newWord = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(title).font(.headline)
                Spacer()
                Text("\(words.count)").foregroundStyle(.secondary)
            }

            List {
                ForEach(words, id: \.self) { word in
                    HStack {
                        Text(word)
                        Spacer()
                        Button {
                            remove(word)
                        } label: {
                            Image(systemName: "minus.circle.fill")
                        }
                        .buttonStyle(.borderless)
                        .foregroundStyle(.secondary)
                    }
                }
            }
            .frame(height: 260)

            HStack {
                TextField("Add a word…", text: $newWord)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit(submit)
                Button("Add", action: submit)
                    .disabled(newWord.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .frame(maxWidth: .infinity)
    }

    private func submit() {
        add(newWord)
        newWord = ""
    }
}

private struct GeneralSettingsView: View {
    @AppStorage("PlaySoundAtLayoutConversion") private var playSoundAtConversion = true
    @AppStorage(LayoutPreferences.fixTwoInitialCapitalsKey) private var fixTwoInitialCapitals = true
    @State private var launchAtLogin = SMAppService.mainApp.status == .enabled
    // Sparkle's own defaults keys (see UpdateController).
    @AppStorage("SUEnableAutomaticChecks") private var checkForUpdates = true
    @AppStorage("SUAutomaticallyUpdate") private var installUpdates = false

    var body: some View {
        VStack(alignment: .leading) {
            Toggle("Play sound at layout conversion", isOn: $playSoundAtConversion)
                .toggleStyle(.checkbox)
            Toggle("Fix two capitals at the start of a word (ПЕрших → Перших)", isOn: $fixTwoInitialCapitals)
                .toggleStyle(.checkbox)
            Toggle("Launch LayoutBuddy at login", isOn: $launchAtLogin)
                .toggleStyle(.checkbox)
                .onChange(of: launchAtLogin) { _, enabled in
                    if enabled {
                        try? SMAppService.mainApp.register()
                    } else {
                        try? SMAppService.mainApp.unregister()
                    }
                }
            Divider().padding(.vertical, 4)
            Toggle("Check for updates automatically (daily)", isOn: $checkForUpdates)
                .toggleStyle(.checkbox)
            Toggle("Download and install updates automatically", isOn: $installUpdates)
                .toggleStyle(.checkbox)
                .disabled(!checkForUpdates)
                .padding(.leading, 18)
            Text("Without it, LayoutBuddy asks before installing. Updates are checked for in the menu too.")
                .font(.caption)
                .foregroundStyle(.secondary)
            Spacer()
        }
    }
}

private struct ShortcutsSettingsView: View {
    @State private var toggleHotkey = LayoutPreferences().toggleHotkey
    @State private var convertHotkey = LayoutPreferences().convertHotkey
    @State private var forceCorrectHotkey = LayoutPreferences().forceCorrectHotkey
    @State private var undoCorrectionHotkey = LayoutPreferences().undoCorrectionHotkey
    @State private var convertSelectionHotkey = LayoutPreferences().convertSelectionHotkey
    private let prefs = LayoutPreferences()

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Toggle conversion on/off")
                Spacer()
                HotkeyRecorder(hotkey: $toggleHotkey)
                    .frame(width: 160)
            }
            HStack {
                Text("Convert last ambiguous word")
                Spacer()
                HotkeyRecorder(hotkey: $convertHotkey)
                    .frame(width: 160)
            }
            HStack {
                Text("Force-correct last word")
                Spacer()
                HotkeyRecorder(hotkey: $forceCorrectHotkey)
                    .frame(width: 160)
            }
            HStack {
                Text("Undo last correction")
                Spacer()
                HotkeyRecorder(hotkey: $undoCorrectionHotkey)
                    .frame(width: 160)
            }
            HStack {
                Text("Convert selected text")
                Spacer()
                HotkeyRecorder(hotkey: $convertSelectionHotkey)
                    .frame(width: 160)
            }
            Text("Also in the LayoutBuddy menu, and on right-click → Services → LayoutBuddy: Convert Layout.")
                .font(.caption)
                .foregroundStyle(.secondary)
            Spacer()
        }
        .onChange(of: toggleHotkey) { _, newValue in
            prefs.toggleHotkey = newValue
        }
        .onChange(of: convertHotkey) { _, newValue in
            prefs.convertHotkey = newValue
        }
        .onChange(of: forceCorrectHotkey) { _, newValue in
            prefs.forceCorrectHotkey = newValue
        }
        .onChange(of: undoCorrectionHotkey) { _, newValue in
            prefs.undoCorrectionHotkey = newValue
        }
        .onChange(of: convertSelectionHotkey) { _, newValue in
            prefs.convertSelectionHotkey = newValue
        }
    }
}

#Preview {
    SettingsView()
}
