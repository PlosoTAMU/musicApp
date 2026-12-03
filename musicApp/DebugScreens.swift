import SwiftUI

#if DEBUG
/// CI screenshot hook. `-PulsorScreen <name>` on the launch command line
/// (it lands in UserDefaults) opens that screen once the library has loaded,
/// so ci/screenshots.sh can capture it from the simulator. DEBUG builds only;
/// release builds never compile this file's body.
///
/// Screens: library (nothing to do), mini (play a song, stay on the list),
/// nowplaying, songinfo, songedit, songinfo-low (a song shown by its video
/// title). Optional `-PulsorSong <substring>` picks the song by video title.
struct DebugScreens: ViewModifier {
    let audioPlayer: AudioPlayerManager
    let downloadManager: DownloadManager
    @Binding var showNowPlaying: Bool
    @State private var sheet: Sheet?

    enum Sheet: Identifiable {
        case info(Download), edit(Download)
        var id: String {
            switch self {
            case .info(let d): return "info-\(d.id)"
            case .edit(let d): return "edit-\(d.id)"
            }
        }
    }

    static var screen: String? { UserDefaults.standard.string(forKey: "PulsorScreen") }

    func body(content: Content) -> some View {
        content
            .task {
                guard let screen = Self.screen, screen != "library" else { return }
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                run(screen)
            }
            .sheet(item: $sheet) { s in
                switch s {
                case .info(let d):
                    SongInfoSheet(download: d, onEditSong: { t, a, f, v in
                        downloadManager.setUserSongMeta(id: d.id, title: t, artists: a, feat: f, version: v)
                    })
                case .edit(let d):
                    SongEditSheet(download: d) { _, _, _, _ in }
                }
            }
    }

    /// The song to show: `-PulsorSong` match, else the first one whose
    /// artist line is known (or, for "-low", one shown by its video title).
    private func pick(low: Bool) -> Download? {
        let all = downloadManager.sortedDownloads
        if let q = UserDefaults.standard.string(forKey: "PulsorSong"),
           let d = all.first(where: { $0.name.localizedCaseInsensitiveContains(q) }) { return d }
        return low ? all.first { !($0.songMeta?.isShown ?? false) }
                   : all.first { $0.displayArtist != nil }
    }

    private func play(_ d: Download) {
        audioPlayer.play(Track(id: d.id, name: d.name, url: d.url, folderName: "YouTube",
                               cropStartTime: d.cropStartTime, cropEndTime: d.cropEndTime))
    }

    private func run(_ screen: String) {
        switch screen {
        case "mini":
            if let d = pick(low: false) { play(d) }
        case "nowplaying":
            if let d = pick(low: false) { play(d); showNowPlaying = true }
        case "songinfo":
            if let d = pick(low: false) { sheet = .info(d) }
        case "songinfo-low":
            if let d = pick(low: true) { sheet = .info(d) }
        case "songedit":
            if let d = pick(low: false) { sheet = .edit(d) }
        default:
            print("DebugScreens: unknown screen \(screen)")
        }
    }
}
#endif
