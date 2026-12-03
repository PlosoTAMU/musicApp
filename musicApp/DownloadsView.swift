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
    @State private var selecting = false
    @State private var selection = Set<UUID>()
    @State private var showAddSelection = false
    @State private var sourceFilter: DownloadSource?

    var filteredDownloads: [Download] {
        var all = downloadManager.sortedDownloads
        if let sourceFilter { all = all.filter { $0.source == sourceFilter } }
        guard !searchText.isEmpty else { return all }
        return all.filter {
            $0.name.localizedCaseInsensitiveContains(searchText)
                || $0.displayTitle.localizedCaseInsensitiveContains(searchText)
                || ($0.displayArtist ?? "").localizedCaseInsensitiveContains(searchText)
        }
    }

    private func delete(_ download: Download) {
        downloadManager.markForDeletion(download) { deletedDownload in
            if audioPlayer.currentTrack?.id == deletedDownload.id {
                audioPlayer.stop()
            }
            playlistManager.removeFromAllPlaylists(deletedDownload.id)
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
                    // Always-visible search bar, with the source filter beside it.
                    HStack(spacing: 10) {
                        ThemedSearchField(placeholder: "Search downloads", text: $searchText)
                        Menu {
                            Picker("Source", selection: $sourceFilter) {
                                Text("All sources").tag(DownloadSource?.none)
                                Text("YouTube").tag(DownloadSource?.some(.youtube))
                                Text("Spotify").tag(DownloadSource?.some(.spotify))
                                Text("Files").tag(DownloadSource?.some(.folder))
                            }
                        } label: {
                            Image(systemName: sourceFilter == nil ? "line.3.horizontal.decrease.circle"
                                                                  : "line.3.horizontal.decrease.circle.fill")
                                .font(.system(size: 20, weight: .medium))
                                .foregroundColor(sourceFilter == nil ? Theme.boneDim : Theme.emberLight)
                        }
                        .accessibilityLabel("Filter by source")
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)

                    List(selection: $selection) {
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
                                onDelete: { delete(download) },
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
                                },
                                // Select mode: a tap toggles the row (the row's own
                                // tap gesture would otherwise start playback).
                                onSelectTap: selecting ? {
                                    if selection.contains(download.id) { selection.remove(download.id) }
                                    else { selection.insert(download.id) }
                                } : nil
                            )
                            .opacity(download.pendingDeletion ? 0.55 : 1.0)
                            .listRowInsets(EdgeInsets(top: 8, leading: 16, bottom: 8, trailing: 12))
                            .listRowBackground(Color.clear)
                            .listRowSeparatorTint(Theme.seam)
                            .alignmentGuide(.listRowSeparatorLeading) { _ in 60 }
                            .tag(download.id)
                        }
                    }
                    .listStyle(.plain)
                    .environment(\.editMode, .constant(selecting ? .active : .inactive))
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
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button(selecting ? "Done" : "Select") {
                        selecting.toggle()
                        selection = []
                    }
                    .font(Theme.body(15, weight: .semibold))
                    .foregroundColor(Theme.emberLight)
                }
                if selecting {
                    ToolbarItemGroup(placement: .bottomBar) {
                        Button("Add to playlist") { showAddSelection = true }
                            .disabled(selection.isEmpty)
                        Spacer()
                        Text(selection.isEmpty ? "Select songs" : "\(selection.count) selected")
                            .font(Theme.caption(13)).foregroundColor(Theme.boneDim)
                        Spacer()
                        Button("Delete", role: .destructive) {
                            for d in downloadManager.downloads where selection.contains(d.id) { delete(d) }
                            selection = []
                            selecting = false
                        }
                        .disabled(selection.isEmpty)
                    }
                }
            }
            .sheet(isPresented: $showAddSelection) {
                AddManyToPlaylistSheet(ids: Array(selection), playlistManager: playlistManager) {
                    showAddSelection = false
                    selection = []
                    selecting = false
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
    var onSelectTap: (() -> Void)? = nil

    @State private var showRenameAlert = false
    @State private var newName: String = ""
    @State private var showSongInfo = false
    
    @ObservedObject private var durations = DurationCache.shared

    var body: some View {
        HStack(spacing: 12) {
            ZStack {
                AsyncThumbnailView(
                    thumbnailPath: download.artworkPath,
                    size: 44,
                    cornerRadius: 8,
                    grayscale: download.pendingDeletion
                )
                // Pause icon overlay while this track is playing
                if isCurrentlyPlaying && isEnginePlaying {
                    RoundedRectangle(cornerRadius: 8)
                        .fill(Color.black.opacity(0.4))
                        .frame(width: 44, height: 44)
                    Image(systemName: "pause.fill")
                        .foregroundColor(Theme.bone)
                        .font(.system(size: 13))
                }
            }
            .frame(width: 44, height: 44)

            VStack(alignment: .leading, spacing: 3) {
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
                        .font(Theme.caption(11, weight: .semibold))
                        .foregroundColor(Theme.emberLight)
                } else {
                    HStack(spacing: 6) {
                        if let artist = download.displayArtist {
                            Text(artist)
                                .font(Theme.body(13))
                                .foregroundColor(Theme.boneDim)
                                .lineLimit(1)
                        }
                        if let v = download.songMeta.flatMap({ $0.isShown ? $0.version : nil }), !v.isEmpty {
                            OutlineTag(v).layoutPriority(1)
                        }
                    }
                }
            }

            Spacer(minLength: 4)

            if isCurrentlyPlaying && isEnginePlaying {
                EQIndicator()
            }

            if let secs = durations.seconds[download.id], !download.pendingDeletion {
                Text(DurationCache.format(cropped(secs)))
                    .font(Theme.caption(12))
                    .monospacedDigit()
                    .foregroundColor(Theme.boneFaint)
            }

            if download.pendingDeletion {
                Button(action: onDelete) {
                    Image(systemName: "arrow.uturn.backward.circle.fill")
                        .font(.system(size: 18, weight: .medium))
                        .foregroundColor(Theme.emberLight)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Undo delete")
            } else {
                Menu {
                    Button { onAddToPlaylist() } label: { Label("Add to playlist", systemImage: "text.badge.plus") }
                    Button { showSongInfo = true } label: { Label("Song info", systemImage: "info.circle") }
                    Button {
                        newName = download.name
                        showRenameAlert = true
                    } label: { Label("Rename", systemImage: "pencil") }
                    if download.originalURL != nil {
                        Button { onRedownload() } label: { Label("Redownload", systemImage: "arrow.clockwise") }
                    }
                    Button(role: .destructive) { onDelete() } label: { Label("Delete", systemImage: "trash") }
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundColor(Theme.boneDim)
                        .frame(width: 32, height: 36)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("More for \(download.displayTitle)")
            }
        }
        .contentShape(Rectangle())
        .onTapGesture { if let onSelectTap { onSelectTap() } else { handleTap() } }
        .task(id: download.id) { durations.load(download.id, url: download.url) }
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            if !download.pendingDeletion {
                Button(role: .destructive) { onDelete() } label: { Label("Delete", systemImage: "trash") }
                Button { onAddToPlaylist() } label: { Label("Playlist", systemImage: "text.badge.plus") }
                    .tint(Theme.smokeRaised)
            }
        }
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
    
    /// Length as played: a cropped song shows its cropped length.
    private func cropped(_ secs: Double) -> Double {
        let a = download.cropStartTime ?? 0
        let b = download.cropEndTime ?? secs
        return max(0, min(b, secs) - a)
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

                    Section {
                        HStack(alignment: .firstTextBaseline, spacing: 12) {
                            Text("Source").font(Theme.caption(12)).foregroundColor(Theme.boneDim)
                                .frame(width: 96, alignment: .leading)
                            SourceChip(source: download.source)
                            Spacer(minLength: 0)
                        }
                        InfoRow(label: "Video title", value: download.name)
                        if download.source == .spotify {
                            InfoRow(label: "Spotify link", value: download.originalURL ?? "None")
                            InfoRow(label: "Spotify title", value: download.spotifyTitle ?? "None")
                            InfoRow(label: "Searched for", value: download.youtubeSearchQuery ?? "None")
                            InfoRow(label: "YouTube link", value: download.youtubeURL ?? "None")
                        } else {
                            InfoRow(label: "Link", value: download.originalURL ?? download.youtubeURL ?? "None")
                        }
                        InfoRow(label: "Video ID", value: download.videoID ?? "None")
                        if download.cropStartTime != nil || download.cropEndTime != nil {
                            InfoRow(label: "Cropped", value: "\(download.cropStartTime.map { DurationCache.format($0) } ?? "0:00") to \(download.cropEndTime.map { DurationCache.format($0) } ?? "the end")")
                        }
                        InfoRow(label: "File", value: download.url.lastPathComponent)
                    }
                    .listRowBackground(Theme.smoke)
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

    /// Label and value on one line; a long value wraps under itself.
    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(label)
                .font(Theme.caption(12))
                .foregroundColor(Theme.boneDim)
                .frame(width: 96, alignment: .leading)
            Text(value)
                .font(Theme.body(14))
                .foregroundColor(Theme.bone)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.vertical, 1)
    }
}

/// "Add to playlist" for a multi-selection.
struct AddManyToPlaylistSheet: View {
    let ids: [UUID]
    @ObservedObject var playlistManager: PlaylistManager
    let onDone: () -> Void
    @State private var newName = ""

    var body: some View {
        NavigationStack {
            ZStack {
                AppBackground()
                List {
                    Section {
                        HStack {
                            TextField("New playlist", text: $newName)
                                .foregroundColor(Theme.bone)
                            Button("Create") {
                                let p = playlistManager.createPlaylist(name: newName.trimmingCharacters(in: .whitespaces))
                                add(to: p.id)
                            }
                            .disabled(newName.trimmingCharacters(in: .whitespaces).isEmpty)
                        }
                    }
                    .listRowBackground(Theme.smoke)
                    Section {
                        ForEach(playlistManager.playlists) { p in
                            Button { add(to: p.id) } label: {
                                HStack {
                                    Text(p.name).foregroundColor(Theme.bone)
                                    Spacer()
                                    Text("\(p.trackIDs.count) songs").font(Theme.caption(12)).foregroundColor(Theme.boneDim)
                                }
                            }
                        }
                    }
                    .listRowBackground(Theme.smoke)
                }
                .scrollContentBackground(.hidden)
            }
            .navigationTitle("Add \(ids.count) \(ids.count == 1 ? "song" : "songs")")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel", action: onDone) } }
        }
    }

    private func add(to playlist: UUID) {
        let have = Set(playlistManager.playlists.first { $0.id == playlist }?.trackIDs ?? [])
        for id in ids where !have.contains(id) { playlistManager.addToPlaylist(playlist, downloadID: id) }
        onDone()
    }
}
