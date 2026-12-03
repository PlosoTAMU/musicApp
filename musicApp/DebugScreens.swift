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
///
/// Also: nowplaying-fx (effects on), queue (8 songs, 3 already played),
/// playlists (three seeded playlists).
///
/// Stats screens read Documents/plays-sample.json (copied in by
/// ci/screenshots.sh), with "now" fixed at Dec 3 2026 noon Chicago:
/// stats, stats-lower, stats-sound, stats-effects, stats-song, stats-history,
/// stats-check, stats-early (December, 2 days in), stats-empty (September).
/// `-PulsorMonth YYYY-MM` overrides the month. Rewind: `rewind-<card>`
/// (intro, minutes, topSong, topArtists, clock, sound, effects, share) for
/// November, `rewind-year-<card>` for the 2026 Rewind (adds year).
struct DebugScreens: ViewModifier {
    let audioPlayer: AudioPlayerManager
    let downloadManager: DownloadManager
    @Binding var showNowPlaying: Bool
    var statsStore: StatsStore? = nil
    var tab: Binding<Int>? = nil
    var playlistManager: PlaylistManager? = nil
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

    private func runStats(_ screen: String) {
        guard let store = statsStore else { return }
        let url = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("plays-sample.json")
        var (y, m) = screen == "stats-early" ? (2026, 12) : screen == "stats-empty" ? (2026, 9) : (2026, 11)
        if let mm = UserDefaults.standard.string(forKey: "PulsorMonth")?.split(separator: "-"), mm.count == 2,
           let yy = Int(mm[0]), let mo = Int(mm[1]) { (y, m) = (yy, mo) }
        guard store.useSample(url, nowMs: 1_796_320_800_000, year: y, month: m) else {
            print("DebugScreens: no plays sample at \(url.path)"); return
        }
        tab?.wrappedValue = 3
        Task {
            await store.load()
            try? await Task.sleep(nanoseconds: 700_000_000)
            switch screen {
            case "stats-lower": store.debugAction = "scroll:clock"
            case "stats-sound": store.debugAction = "sound"
            case "stats-effects": store.debugAction = "effects"
            case "stats-song": store.debugAction = "song"
            case "stats-history": store.debugAction = "history"
            case "stats-check": store.debugAction = "check"
            case "stats-check-gate": store.debugAction = "check-gate"
            case let s where s.hasPrefix("rewind-year-"): store.debugAction = "rewind:\(s.dropFirst(12)):year"
            case let s where s.hasPrefix("rewind-"): store.debugAction = "rewind:\(s.dropFirst(7))"
            default: break
            }
        }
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
        case "nowplaying-fx":
            if let d = pick(low: false) {
                play(d)
                showNowPlaying = true
                // After the track has loaded: loading applies the song's own
                // saved effects and would undo these.
                Task {
                    try? await Task.sleep(nanoseconds: 1_500_000_000)
                    audioPlayer.playbackSpeed = 0.8
                    audioPlayer.reverbAmount = 40
                    audioPlayer.effectsBypass = false
                    NSLog("DebugScreens fx: bypass=%d speed=%.2f", audioPlayer.effectsBypass ? 1 : 0, audioPlayer.playbackSpeed)
                }
            }
        case "queue":
            // 8 songs: play the first, queue 7, skip ahead 3 so the queue
            // shows history above Now playing.
            let songs = downloadManager.sortedDownloads.filter { $0.displayArtist != nil }.prefix(8)
            guard let first = songs.first else { return }
            play(first)
            tab?.wrappedValue = 2
            Task {
                // addToQueue is async and auto-starts when nothing plays yet:
                // let the first song start before queueing the rest.
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                for d in songs.dropFirst() {
                    audioPlayer.addToQueue(Track(id: d.id, name: d.name, url: d.url, folderName: "YouTube",
                                                 cropStartTime: d.cropStartTime, cropEndTime: d.cropEndTime))
                }
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                for _ in 0..<3 {
                    audioPlayer.next()
                    try? await Task.sleep(nanoseconds: 500_000_000)
                }
                NSLog("DebugScreens queue: current=%@ queue=%d previous=%d",
                      audioPlayer.currentTrack?.name ?? "nil", audioPlayer.queue.count, audioPlayer.previousQueue.count)
            }
        case "playlists":
            guard let pm = playlistManager else { return }
            let all = downloadManager.sortedDownloads
            for (name, range) in [("Late night", 0..<12), ("Gym", 12..<40), ("Two songs", 40..<42)]
            where !pm.playlists.contains(where: { $0.name == name }) && all.count >= range.upperBound {
                let p = pm.createPlaylist(name: name)
                for d in all[range] { pm.addToPlaylist(p.id, downloadID: d.id) }
            }
            tab?.wrappedValue = 1
        case let s where s.hasPrefix("stats") || s.hasPrefix("rewind"):
            runStats(s)
        default:
            print("DebugScreens: unknown screen \(screen)")
        }
    }
}
#endif
