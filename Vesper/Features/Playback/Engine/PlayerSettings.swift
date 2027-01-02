import SwiftUI
import UIKit
import VesperCore

/// The player's settings menu: speed, audio, subtitles and other players.
@MainActor struct PlayerSettings {
    let controller: AetherPlaybackController
    let players: [VideoPlayer]
    let canFetchSubtitles: Bool
    let hasSubtitleKey: Bool
    let fetchSubtitles: () -> Void
    let addSubtitleFile: () -> Void
    /// Opens the subtitle list. It is a list, not a submenu, so a fetched track can be
    /// swiped away; a UIMenu row cannot be swiped.
    let showSubtitles: () -> Void
    let openIn: (VideoPlayer) -> Void
    /// Called after a choice, to keep the controls up.
    let changed: () -> Void

    var menu: UIMenu {
        let speed = UIMenu(
            title: "Playback Speed", image: UIImage(systemName: "speedometer"), options: .singleSelection,
            children: PlaybackSpeed.values.map { value in
                choice("\(value.formatted())×", selected: controller.speed == value) {
                    controller.setSpeed(value)
                }
            })
        let audio: UIMenuElement =
            controller.audioTracks.isEmpty
            ? UIAction(title: "Audio", image: UIImage(systemName: "waveform"), attributes: .disabled) { _ in }
            : UIMenu(
                title: "Audio", image: UIImage(systemName: "waveform"), options: .singleSelection,
                children: controller.audioTracks.map { track in
                    choice(track.name, selected: controller.selectedAudio == track.id) {
                        Haptics.play(.selection)
                        controller.selectAudio(track.id)
                    }
                })
        let selectedName =
            controller.subtitleTracks.first { $0.id == controller.selectedSubtitle }?.name ?? "Off"
        let subtitles = UIAction(
            title: "Subtitles", subtitle: selectedName,
            image: UIImage(systemName: "captions.bubble")
        ) { _ in showSubtitles() }
        let otherPlayers = UIMenu(
            options: .displayInline,
            children: players.filter { $0 != .aether }.map { player in
                UIAction(
                    title: "Open in \(player.title)", image: UIImage(systemName: "arrow.up.right.square")
                ) { _ in openIn(player) }
            })
        return UIMenu(children: [speed, audio, subtitles, otherPlayers])
    }

    private func choice(
        _ title: String, selected: Bool, action: @escaping () -> Void
    ) -> UIAction {
        UIAction(
            title: title, state: selected ? .on : .off
        ) { _ in
            action()
            changed()
        }
    }
}

/// The subtitle tracks of the playing video. Fetched and added tracks swipe left to a red
/// Remove; the stream's own tracks and the Off/Add/Fetch rows cannot be removed.
struct SubtitleListView: View {
    let controller: AetherPlaybackController
    let canFetchSubtitles: Bool
    let hasSubtitleKey: Bool
    let fetchSubtitles: () -> Void
    let addSubtitleFile: () -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section {
                    row("Off", selected: controller.selectedSubtitle == -1) {
                        controller.selectSubtitle(-1)
                    }
                    ForEach(controller.subtitleTracks) { track in
                        row(track.name, selected: controller.selectedSubtitle == track.id) {
                            controller.selectSubtitle(track.id)
                        }
                        .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                            if track.isExternal {
                                Button(role: .destructive) {
                                    Haptics.play(.selection)
                                    controller.removeExternalSubtitle(track.id)
                                } label: {
                                    Label("Remove", systemImage: "xmark")
                                }
                            }
                        }
                        .contextMenu {
                            if track.isExternal {
                                Button(role: .destructive) {
                                    controller.removeExternalSubtitle(track.id)
                                } label: {
                                    Label("Remove", systemImage: "xmark")
                                }
                            }
                        }
                    }
                } footer: {
                    if controller.subtitleTracks.contains(where: \.isExternal) {
                        Text("Swipe left on a fetched subtitle to remove it.")
                    }
                }
                Section {
                    Button {
                        handOff(addSubtitleFile)
                    } label: {
                        Label("Add Subtitle File…", systemImage: "folder")
                    }
                    Button {
                        handOff(fetchSubtitles)
                    } label: {
                        Label {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Fetch Subtitles")
                                if !hasSubtitleKey {
                                    Text("OpenSubtitles v3, no key needed")
                                        .font(.footnote).foregroundStyle(.secondary)
                                }
                            }
                        } icon: {
                            Image(systemName: "magnifyingglass")
                        }
                    }
                    .disabled(!canFetchSubtitles)
                }
            }
            .navigationTitle("Subtitles")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }

    private func row(_ title: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button {
            Haptics.play(.selection)
            action()
            dismiss()
        } label: {
            HStack(spacing: 12) {
                Image(systemName: "checkmark")
                    .fontWeight(.semibold)
                    .opacity(selected ? 1 : 0)
                Text(title)
                    .foregroundStyle(.primary)
                    .multilineTextAlignment(.leading)
                Spacer(minLength: 0)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    /// Closes this sheet first, then opens the file picker or the fetch sheet: presenting
    /// both at once drops one of them.
    private func handOff(_ action: @escaping () -> Void) {
        dismiss()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { action() }
    }
}
