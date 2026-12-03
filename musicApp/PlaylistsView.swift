import SwiftUI
import AVFoundation

struct PlaylistsView: View {
    @ObservedObject var playlistManager: PlaylistManager
    @ObservedObject var downloadManager: DownloadManager
    var audioPlayer: AudioPlayerManager
    @ObservedObject var syncManager: SyncSessionManager
    @State private var showCreatePlaylist = false
    @State private var refreshID = UUID()
    @State private var cachedDurations: [UUID: TimeInterval] = [:]
    @State private var hasCurrentTrack = false
    @State private var renamingPlaylist: Playlist? = nil
    @State private var renameText: String = ""
    
    var body: some View {
        NavigationView {
            ZStack {
                AppBackground()
                
                Group {
                    if playlistManager.playlists.isEmpty {
                        EmptyStateView(
                            icon: "music.note.list",
                            title: "No playlists yet",
                            message: "Tap + to create your first playlist from your downloaded songs."
                        )
                    } else {
                        List {
                            ForEach(playlistManager.playlists) { playlist in
                                NavigationLink {
                                    PlaylistDetailView(
                                        playlist: playlist,
                                        playlistManager: playlistManager,
                                        downloadManager: downloadManager,
                                        audioPlayer: audioPlayer,
                                        syncManager: syncManager
                                    )
                                } label: {
                                    PlaylistCardLabel(
                                        playlist: playlist,
                                        coverPaths: coverPaths(for: playlist),
                                        duration: cachedDurations[playlist.id] ?? 0
                                    )
                                }
                                .listRowInsets(EdgeInsets(top: 9, leading: 28, bottom: 9, trailing: 24))
                                .listRowBackground(
                                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                                        .fill(Theme.smoke)
                                        .overlay(
                                            RoundedRectangle(cornerRadius: 16, style: .continuous)
                                                .strokeBorder(Theme.seam, lineWidth: 1)
                                        )
                                        .padding(.vertical, 4)
                                        .padding(.horizontal, 14)
                                )
                                .listRowSeparator(.hidden)
                                .contextMenu {
                                    Button {
                                        renameText = playlist.name
                                        renamingPlaylist = playlist
                                    } label: {
                                        Label("Rename", systemImage: "pencil")
                                    }
                                    Button(role: .destructive) {
                                        playlistManager.deletePlaylist(playlist)
                                        refreshID = UUID()
                                        computeDurationsAsync()
                                    } label: {
                                        Label("Delete", systemImage: "trash")
                                    }
                                }
                            }
                            .onDelete(perform: deletePlaylists)
                        }
                        .id(refreshID)
                        .listStyle(.plain)
                        .scrollContentBackground(.hidden)
                        .scrollIndicators(.visible)
                    }
                }
            }
            .navigationTitle("Playlists")
            .safeAreaInset(edge: .bottom) {
                Color.clear.frame(height: (hasCurrentTrack || syncManager.engine.isRemoteControlled) ? 65 : 0)
            }
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button {
                        showCreatePlaylist = true
                    } label: {
                        Image(systemName: "plus")
                    }
                    .buttonStyle(CircleControlButtonStyle(diameter: 32, tint: Theme.emberLight))
                }
            }
            .onAppear {
                hasCurrentTrack = audioPlayer.currentTrack != nil
                refreshID = UUID()
                computeDurationsAsync()
            }
            .onReceive(audioPlayer.$currentTrack) { track in
                hasCurrentTrack = track != nil
            }
            .themedTextPrompt(
                "Rename Playlist",
                placeholder: "Playlist name",
                text: $renameText,
                isPresented: Binding(
                    get: { renamingPlaylist != nil },
                    set: { if !$0 { renamingPlaylist = nil } }
                ),
                confirmLabel: "Rename"
            ) {
                if let playlist = renamingPlaylist {
                    playlistManager.renamePlaylist(playlist, newName: renameText)
                    refreshID = UUID()
                }
                renamingPlaylist = nil
            }
        }
        .sheet(isPresented: $showCreatePlaylist) {
            CreatePlaylistSheet(
                playlistManager: playlistManager,
                downloadManager: downloadManager,
                onDismiss: { 
                    showCreatePlaylist = false
                    refreshID = UUID()
                    computeDurationsAsync()
                }
            )
        }
    }
    
    /// Cover: the first four distinct artworks (a 2×2 collage), else the first.
    private func coverPaths(for playlist: Playlist) -> [String] {
        var out: [String] = []
        for trackID in playlist.trackIDs {
            if let path = downloadManager.getDownload(byID: trackID)?.artworkPath, !out.contains(path) {
                out.append(path)
                if out.count == 4 { break }
            }
        }
        return out
    }
    
    /// Compute all playlist durations off the main thread
    private func computeDurationsAsync() {
        let playlists = playlistManager.playlists
        let dm = downloadManager
        
        Task {
            var durations: [UUID: TimeInterval] = [:]
            
            for playlist in playlists {
                var total: TimeInterval = 0
                for trackID in playlist.trackIDs {
                    if let download = dm.getDownload(byID: trackID) {
                        let asset = AVAsset(url: download.url)
                        if let duration = try? await asset.load(.duration) {
                            let seconds = duration.seconds
                            if seconds.isFinite {
                                total += seconds
                            }
                        }
                    }
                }
                durations[playlist.id] = total
            }
            
            await MainActor.run {
                cachedDurations = durations
            }
        }
    }
    
    func deletePlaylists(at offsets: IndexSet) {
        for index in offsets {
            playlistManager.deletePlaylist(playlistManager.playlists[index])
        }
        refreshID = UUID()
        computeDurationsAsync()
    }
}

// MARK: - Playlist card label

private struct PlaylistCardLabel: View {
    let playlist: Playlist
    let coverPaths: [String]
    let duration: TimeInterval

    var body: some View {
        HStack(spacing: 14) {
            PlaylistCover(paths: coverPaths, size: 56)

            VStack(alignment: .leading, spacing: 4) {
                Text(playlist.name)
                    .font(Theme.title(16, weight: .semibold))
                    .foregroundColor(Theme.bone)
                    .lineLimit(1)

                Text(PlaylistLength.summary(songs: playlist.trackIDs.count, seconds: duration))
                    .font(Theme.caption(12))
                    .foregroundColor(Theme.boneDim)
            }

            Spacer(minLength: 0)
        }
        .padding(.vertical, 6)
    }
}

/// 2×2 collage of the first four artworks; one image when there are fewer.
struct PlaylistCover: View {
    let paths: [String]
    let size: CGFloat
    var body: some View {
        Group {
            if paths.count >= 4 {
                let half = size / 2
                VStack(spacing: 0) {
                    HStack(spacing: 0) {
                        AsyncThumbnailView(thumbnailPath: paths[0], size: half, cornerRadius: 0)
                        AsyncThumbnailView(thumbnailPath: paths[1], size: half, cornerRadius: 0)
                    }
                    HStack(spacing: 0) {
                        AsyncThumbnailView(thumbnailPath: paths[2], size: half, cornerRadius: 0)
                        AsyncThumbnailView(thumbnailPath: paths[3], size: half, cornerRadius: 0)
                    }
                }
            } else {
                AsyncThumbnailView(thumbnailPath: paths.first, size: size, cornerRadius: 0)
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .accessibilityHidden(true)
    }
}

enum PlaylistLength {
    /// "1 hr 18 min", "42 min", "Under a minute".
    static func text(_ seconds: TimeInterval) -> String {
        let m = Int(seconds) / 60
        if m == 0 { return seconds > 0 ? "Under a minute" : "0 min" }
        return m >= 60 ? "\(m / 60) hr \(m % 60) min" : "\(m) min"
    }

    static func summary(songs: Int, seconds: TimeInterval) -> String {
        "\(songs) \(songs == 1 ? "song" : "songs"), \(text(seconds))"
    }
}
