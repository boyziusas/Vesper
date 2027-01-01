import SwiftUI

/// The languages to watch in, and where subtitles missing from a video are looked for.
struct AudioSubtitleSettingsView: View {
    @Environment(AppStore.self) private var store
    @AppStorage(PlaybackLanguagePreferences.audioKey) private var audio = ""
    @AppStorage(PlaybackLanguagePreferences.subtitlesKey) private var subtitles = ""
    @AppStorage("openSubtitlesAutoFetch") private var autoFetch = true
    @AppStorage("openSubtitlesLanguage") private var openSubtitlesLanguage =
        PlaybackLanguagePreferences.subtitleSearch

    var body: some View {
        Form {
            Section {
                LanguagePicker("Audio", selection: $audio, none: "Video’s default")
                LanguagePicker("Subtitles", selection: $subtitles, none: "Off")
            } header: {
                Text("Preferred Languages")
            } footer: {
                Text("Used whenever a video includes them.")
            }
            Section {
                SettingsToggle(
                    "OpenSubtitles v3 Auto-fetch",
                    detail: "Fetch and turn on subtitles for every video",
                    isOn: $autoFetch)
                LanguagePicker("OpenSubtitles v3 Language", selection: $openSubtitlesLanguage)
                NavigationLink {
                    SubDLSettingsView()
                } label: {
                    SettingsRow(
                        title: "SubDL", symbol: "captions.bubble",
                        value: store.subdlConfigured ? "On" : "Off")
                }
            } header: {
                Text("Find Subtitles Online")
            } footer: {
                Text("Finds subtitles when a video has none.")
            }
        }
        .appScrollEdges().navigationTitle("Audio & Subtitles").navigationBarTitleDisplayMode(.inline)
    }
}
