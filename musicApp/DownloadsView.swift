import SwiftUI

struct DownloadsView: View {
    @ObservedObject var downloadManager: DownloadManager
    @ObservedObject var playlistManager: PlaylistManager
    // Plain reference, not @ObservedObject: this view and its rows never need
    // to react to currentTime/duration (ticking every 0.5s during playback),
    // only to currentTrack/isPlaying — mirrored below via onReceive instead
    // of subscribing to the whole object's combined objectWillChange.
    let audioPlayer: AudioPlayerManager
    @ObservedObject var syncManager: SyncSessionManager
    @Binding var showFolderPicker: Bool
    @Binding var showYouTubeDownload: Bool
    @State private var showAddToPlaylist: Download?
    @State private var showHomeSync = false
    @State private var searchText = ""
    @State private var hasCurrentTrack = false
    @State private var hasActiveDownload = false
    @State private var currentTrack: Track?
    @State private var isPlaying = false
    
    var filteredDownloads: [Download] {
        if searchText.isEmpty {
            return downloadManager.sortedDownloads
        } else {
            return downloadManager.sortedDownloads.filter { 
                $0.name.localizedCaseInsensitiveContains(searchText)
            }
        }
    }
    
    var body: some View {
        // Explicit `let`s so the body can compute remote-mode effective
        // values up front — this re-evaluates whenever syncManager (an
        // @ObservedObject) changes, same as any other read of it here.
        let isRemote = syncManager.engine.isRemoteControlled
        let effPlayingID: UUID? = isRemote ? syncManager.engine.mirrorTrack?.id : currentTrack?.id
        let effPlaying = isRemote ? (syncManager.engine.mirror?.isPlaying ?? false) : isPlaying

        return NavigationView {
            ZStack {
                AppBackground()

                VStack(spacing: 0) {
                    // Always-visible search bar
                    ThemedSearchField(placeholder: "Search downloads", text: $searchText)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 8)

                    List {
                        ForEach(filteredDownloads) { download in
                            DownloadRow(
                                download: download,
                                audioPlayer: audioPlayer,
                                isCurrentlyPlaying: effPlayingID == download.id,
                                isEnginePlaying: effPlaying,
                                onToggleCurrent: {
                                    if isRemote {
                                        if effPlaying { syncManager.engine.requestPause() }
                                        else { syncManager.engine.requestPlay() }
                                    } else if audioPlayer.isPlaying {
                                        audioPlayer.pause()
                                    } else {
                                        audioPlayer.resume()
                                    }
                                },
                                onAddToPlaylist: {
                                    showAddToPlaylist = download
                                },
                                onDelete: {
                                    downloadManager.markForDeletion(download) { deletedDownload in
                                        if audioPlayer.currentTrack?.id == deletedDownload.id {
                                            audioPlayer.stop()
                                        }
                                        playlistManager.removeFromAllPlaylists(deletedDownload.id)
                                    }
                                },
                                onRename: { newName in
                                    downloadManager.renameDownload(download, newName: newName)
                                    // Force refresh to show new name immediately
                                    downloadManager.objectWillChange.send()
                                },
                                onEditSong: { title, artists, feat, version in
                                    downloadManager.setUserSongMeta(id: download.id, title: title,
                                                                    artists: artists, feat: feat, version: version)
                                },
                                onRedownload: {
                                    downloadManager.redownload(download) {
                                        // Old song is being deleted, update UI if needed
                                        if audioPlayer.currentTrack?.id == download.id {
                                            audioPlayer.stop()
                                        }
                                        playlistManager.removeFromAllPlaylists(download.id)
                                    }
                                }
                            )
                            .opacity(download.pendingDeletion ? 0.55 : 1.0)
                            .listRowInsets(EdgeInsets(top: 4, leading: 14, bottom: 4, trailing: 14))
                            .listRowBackground(Color.clear)
                            .listRowSeparator(.hidden)
                        }
                    }
                    .listStyle(.plain)
                    .scrollContentBackground(.hidden)
                    .scrollIndicators(.visible)
                }
            }
            .navigationTitle("Downloads")
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button {
                        showHomeSync = true
                    } label: {
                        Image(systemName: "antenna.radiowaves.left.and.right")
                    }
                    .buttonStyle(CircleControlButtonStyle(diameter: 32, tint: Theme.emberLight))
                }
            }
            .sheet(isPresented: $showHomeSync) {
                HomeSyncSheet(manager: syncManager)
            }
            .safeAreaInset(edge: .bottom) {
                Color.clear.frame(height: (hasCurrentTrack || isRemote) ? (hasActiveDownload ? 130 : 65) : (hasActiveDownload ? 65 : 0))
            }
            .onReceive(audioPlayer.$currentTrack) { track in
                hasCurrentTrack = track != nil
                currentTrack = track
            }
            .onReceive(audioPlayer.$isPlaying) { playing in
                isPlaying = playing
            }
            .onReceive(downloadManager.$activeDownloads) { active in
                hasActiveDownload = !active.isEmpty
            }
            .toolbar {
                ToolbarItem(placement: .principal) {
                    VStack(spacing: 1) {
                        Text("Downloads")
                            .font(Theme.title(17))
                            .foregroundColor(Theme.bone)
                        Text("\(downloadManager.downloads.filter { !$0.pendingDeletion }.count) songs")
                            .font(Theme.caption(11))
                            .foregroundColor(Theme.boneDim)
                    }
                }
                
                ToolbarItem(placement: .navigationBarLeading) {
                    Button {
                        showYouTubeDownload = true
                    } label: {
                        Image(systemName: "arrow.down.circle")
                            .font(.system(size: 17, weight: .semibold))
                            .foregroundColor(Theme.emberLight)
                    }
                }
                
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button {
                        showFolderPicker = true
                    } label: {
                        Image(systemName: "folder.badge.plus")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundColor(Theme.emberLight)
                    }
                }
            }
        }
        .sheet(item: $showAddToPlaylist) { download in
            AddToPlaylistSheet(
                download: download,
                playlistManager: playlistManager,
                onDismiss: { showAddToPlaylist = nil }
            )
        }
    }
}

struct DownloadRow: View {
    let download: Download
    // Plain reference — used only for method calls (play/pause/etc.) in
    // action closures below. Rendering state comes from the parent's
    // mirrored isCurrentlyPlaying/isEnginePlaying, not observed here.
    let audioPlayer: AudioPlayerManager
    let isCurrentlyPlaying: Bool
    let isEnginePlaying: Bool
    /// Toggles playback of the currently-playing row. Routed through the
    /// parent so remote-mode taps hit the owner instead of local audio.
    let onToggleCurrent: () -> Void
    let onAddToPlaylist: () -> Void
    let onDelete: () -> Void
    let onRename: (String) -> Void
    /// Saves a user edit of title / artists / featured / version.
    let onEditSong: (String, [String], [String], String?) -> Void
    let onRedownload: () -> Void

    @State private var showRenameAlert = false
    @State private var newName: String = ""
    @State private var showSongInfo = false
    
    var body: some View {
        HStack(spacing: 12) {
            HStack(spacing: 12) {
                ZStack {
                    AsyncThumbnailView(
                        thumbnailPath: download.artworkPath,
                        size: 48,
                        cornerRadius: 10,
                        grayscale: download.pendingDeletion
                    )
                    
                    // Pause icon overlay while this track is playing
                    if isCurrentlyPlaying && isEnginePlaying {
                        RoundedRectangle(cornerRadius: 10)
                            .fill(Color.black.opacity(0.4))
                            .frame(width: 48, height: 48)
                        Image(systemName: "pause.fill")
                            .foregroundColor(Theme.bone)
                            .font(.system(size: 14))
                    }
                }
                .frame(width: 48, height: 48)
                
                VStack(alignment: .leading, spacing: 4) {
                    Text(download.displayTitle)
                        .font(Theme.body(15, weight: isCurrentlyPlaying ? .bold : .medium))
                        .foregroundColor(
                            download.pendingDeletion
                                ? Theme.boneFaint
                                : (isCurrentlyPlaying ? Theme.emberLight : Theme.bone)
                        )
                        .lineLimit(1)
                    
                    if download.pendingDeletion {
                        Text("Tap to undo (5s)")
                            .font(Theme.caption(10, weight: .semibold))
                            .foregroundColor(Theme.emberLight)
                    } else if let artist = download.displayArtist {
                        Text(artist)
                            .font(Theme.body(13))
                            .foregroundColor(Theme.boneDim)
                            .lineLimit(1)
                    } else {
                        SourceChip(source: download.source)
                    }
                }
                
                Spacer()
            }
            .contentShape(Rectangle())
            .onTapGesture {
                handleTap()
            }
            .contextMenu {
                Button {
                    showSongInfo = true
                } label: {
                    Label("Song Info", systemImage: "info.circle")
                }
                
                Button {
                    newName = download.name
                    showRenameAlert = true
                } label: {
                    Label("Rename", systemImage: "pencil")
                }
                
                if download.originalURL != nil {
                    Button {
                        onRedownload()
                    } label: {
                        Label("Redownload", systemImage: "arrow.clockwise")
                    }
                }
            }
            
            // Animated EQ bars while this track is playing
            if isCurrentlyPlaying && isEnginePlaying {
                EQIndicator()
            }
            
            if !download.pendingDeletion {
                Button(action: onAddToPlaylist) {
                    Image(systemName: "plus.circle")
                        .font(.system(size: 19, weight: .medium))
                        .foregroundColor(Theme.emberLight)
                }
                .buttonStyle(.plain)
            }
            
            Button(action: onDelete) {
                Image(systemName: download.pendingDeletion ? "arrow.uturn.backward.circle.fill" : "trash")
                    .font(.system(size: 16, weight: .medium))
                    .foregroundColor(download.pendingDeletion ? Theme.emberLight : Theme.danger)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .surfaceCard()
        .swipeToQueue {
            let folderName = folderName(for: download.source)
            let track = Track(id: download.id, name: download.name, url: download.url, folderName: folderName, cropStartTime: download.cropStartTime, cropEndTime: download.cropEndTime)
            audioPlayer.addToQueue(track)
        }
        .themedTextPrompt(
            "Rename Song",
            message: "Enter a new name for this song",
            placeholder: "Song name",
            text: $newName,
            isPresented: $showRenameAlert,
            confirmLabel: "Rename"
        ) {
            onRename(newName)
        }
        .sheet(isPresented: $showSongInfo) {
            SongInfoSheet(download: download, onEditSong: onEditSong)
        }
    }
    
    private func handleTap() {
        guard !download.pendingDeletion else { return }

        if isCurrentlyPlaying {
            onToggleCurrent()
        } else {
            let folderName = folderName(for: download.source)
            let track = Track(id: download.id, name: download.name, url: download.url, folderName: folderName, cropStartTime: download.cropStartTime, cropEndTime: download.cropEndTime)
            audioPlayer.play(track)
        }
    }
    
    private func folderName(for source: DownloadSource) -> String {
        switch source {
        case .youtube: return "YouTube"
        case .spotify: return "Spotify"
        case .folder: return "Files"
        }
    }
}

// MARK: - Song Info Sheet

struct SongInfoSheet: View {
    let download: Download
    var onEditSong: ((String, [String], [String], String?) -> Void)? = nil
    @Environment(\.dismiss) private var dismiss
    @State private var editing = false

    private var meta: SongMeta? { download.songMeta }

    var body: some View {
        NavigationView {
            ZStack {
                AppBackground()
                
                List {
                    Section(header: SectionEyebrow("Song")) {
                        InfoRow(label: "Title", value: download.displayTitle)
                        InfoRow(label: "Artist", value: meta.map { $0.artists.isEmpty ? "Unknown" : $0.artistLine } ?? "Not checked yet")
                        if let feat = meta?.feat, !feat.isEmpty {
                            InfoRow(label: "Featuring", value: feat.joined(separator: ", "))
                        }
                        if let v = meta?.version {
                            InfoRow(label: "Version", value: v)
                        }
                        if let meta {
                            InfoRow(label: "Artist from", value: SongInfoSheet.provenance(meta))
                            InfoRow(label: "Confidence", value: SongInfoSheet.confidenceText(meta))
                        }
                        if onEditSong != nil {
                            Button("Edit title and artist") { editing = true }
                                .font(Theme.body(15, weight: .semibold))
                                .foregroundColor(Theme.emberLight)
                            if let meta, !meta.artists.isEmpty {
                                Button("Swap title and artist") {
                                    onEditSong?(meta.artistLine, [meta.title], meta.feat, meta.version)
                                }
                                .font(Theme.body(15))
                                .foregroundColor(Theme.bone)
                            }
                        }
                    }
                    .listRowBackground(Theme.smoke)

                    Section(header: SectionEyebrow("Display")) {
                        InfoRow(label: "YouTube title", value: download.name)
                        InfoRow(label: "Source", value: download.source.rawValue.capitalized)
                    }
                    .listRowBackground(Theme.smoke)
                    
                    if download.source == .spotify {
                        Section(header: SectionEyebrow("Spotify")) {
                            InfoRow(label: "Original URL", value: download.originalURL ?? "—")
                            InfoRow(label: "Spotify Title", value: download.spotifyTitle ?? "—")
                            InfoRow(label: "YouTube Search Query", value: download.youtubeSearchQuery ?? "—")
                        }
                        .listRowBackground(Theme.smoke)
                        Section(header: SectionEyebrow("YouTube")) {
                            InfoRow(label: "YouTube URL", value: download.youtubeURL ?? "—")
                            InfoRow(label: "YouTube Video ID", value: download.videoID ?? "—")
                        }
                        .listRowBackground(Theme.smoke)
                    } else {
                        Section(header: SectionEyebrow("YouTube")) {
                            InfoRow(label: "URL", value: download.originalURL ?? download.youtubeURL ?? "—")
                            InfoRow(label: "Video ID", value: download.videoID ?? "—")
                        }
                        .listRowBackground(Theme.smoke)
                    }
                    
                    Section(header: SectionEyebrow("File")) {
                        InfoRow(label: "Filename", value: download.url.lastPathComponent)
                        InfoRow(label: "File Path", value: download.url.path)
                    }
                    .listRowBackground(Theme.smoke)
                    
                    if download.cropStartTime != nil || download.cropEndTime != nil {
                        Section(header: SectionEyebrow("Crop")) {
                            InfoRow(label: "Start", value: download.cropStartTime.map { String(format: "%.2fs", $0) } ?? "—")
                            InfoRow(label: "End", value: download.cropEndTime.map { String(format: "%.2fs", $0) } ?? "—")
                        }
                        .listRowBackground(Theme.smoke)
                    }
                }
                .scrollContentBackground(.hidden)
            }
            .navigationTitle("Song Info")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("Done") { dismiss() }
                        .buttonStyle(ChipButtonStyle())
                }
            }
            .sheet(isPresented: $editing) {
                SongEditSheet(download: download) { title, artists, feat, version in
                    onEditSong?(title, artists, feat, version)
                }
            }
        }
    }

    static func provenance(_ m: SongMeta) -> String {
        switch m.src {
        case .user: return "You"
        case .ytm: return "YouTube Music"
        case .parse: return m.lrclib?.order != nil ? "Video title, checked with LRCLIB" : "Video title"
        }
    }

    static func confidenceText(_ m: SongMeta) -> String {
        switch m.conf {
        case .high: return "High"
        case .med: return "Medium"
        case .low: return "Low. The library shows the video title until you check it."
        }
    }
}

/// Edit title, artists, featured artists and version. Saving makes this the
/// song's answer everywhere (src "user", synced to the other devices).
struct SongEditSheet: View {
    let download: Download
    let onSave: (String, [String], [String], String?) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var title = ""
    @State private var artists = ""
    @State private var feat = ""
    @State private var version = ""

    private static func list(_ s: String) -> [String] {
        s.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    var body: some View {
        NavigationView {
            ZStack {
                AppBackground()
                Form {
                    Section(header: SectionEyebrow("Song"),
                            footer: Text("Separate several artists with commas.")
                                .font(Theme.caption(12)).foregroundColor(Theme.boneDim)) {
                        TextField("Title", text: $title)
                        TextField("Artists", text: $artists)
                        TextField("Featuring (optional)", text: $feat)
                        TextField("Version, like Slowed + Reverb (optional)", text: $version)
                    }
                    .listRowBackground(Theme.smoke)
                    .foregroundColor(Theme.bone)
                    Section(header: SectionEyebrow("Video title")) {
                        Text(download.name)
                            .font(Theme.body(13))
                            .foregroundColor(Theme.boneDim)
                            .textSelection(.enabled)
                    }
                    .listRowBackground(Theme.smoke)
                }
                .scrollContentBackground(.hidden)
            }
            .navigationTitle("Edit Song")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button("Cancel") { dismiss() }
                        .foregroundColor(Theme.boneDim)
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("Save") {
                        onSave(title, Self.list(artists), Self.list(feat), version)
                        dismiss()
                    }
                    .buttonStyle(ChipButtonStyle())
                    .disabled(title.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
            .onAppear {
                let m = download.songMeta
                title = m?.title ?? download.displayTitle
                artists = m?.artists.joined(separator: ", ") ?? ""
                feat = m?.feat.joined(separator: ", ") ?? ""
                version = m?.version ?? ""
            }
        }
    }
}

struct InfoRow: View {
    let label: String
    let value: String
    
    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(label)
                .font(Theme.caption(11))
                .foregroundColor(Theme.boneDim)
            Text(value)
                .font(Theme.body(13))
                .foregroundColor(Theme.bone)
                .textSelection(.enabled)
        }
        .padding(.vertical, 2)
    }
}
