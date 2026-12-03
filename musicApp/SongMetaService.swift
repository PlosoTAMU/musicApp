import Foundation

/// Runs the song guesser at download time: asks LRCLIB which title order it
/// recognises (only for plain uploads — YouTube Music metadata already names
/// the artists), counts the library's artists, and resolves. Never throws:
/// offline or a failing LRCLIB just means the parse stands alone.
enum SongMetaService {
    static let userAgent = "Pulsor (https://github.com/PlosoTAMU/musicApp)"

    static func guess(_ info: RawSongInfo, library: [Download], excluding videoID: String?) async -> SongMeta {
        if let videoID, let existing = library.first(where: { $0.videoID == videoID })?.songMeta,
           existing.src == .user {
            return existing  // a user edit always wins over a re-download's guess
        }
        let known = SongGuesser.artistCounts(library.compactMap { d -> SongMeta? in
            guard d.videoID != videoID, let m = d.songMeta, m.isShown else { return nil }
            return m
        })
        let hasYtm = !(info.ytArtists ?? []).isEmpty && !(info.ytTrack ?? "").isEmpty
        let lrclib = hasYtm ? nil : await lrclibCheck(info.ytTitle)
        return SongGuesser.resolve(info, knownArtists: known, lrclib: lrclib)
    }

    /// Two LRCLIB searches, one per order. Nil when offline or LRCLIB fails.
    static func lrclibCheck(_ ytTitle: String, session: URLSession = .shared) async -> LrclibCheck? {
        guard let c = SongGuesser.lrclibCandidates(ytTitle) else { return nil }
        async let ab = count(artist: c.a, title: c.b, session: session)
        async let ba = count(artist: c.b, title: c.a, session: session)
        guard let x = await ab, let y = await ba else { return nil }
        return LrclibCheck(ab: x, ba: y)
    }

    private struct Row: Decodable { let trackName: String?; let artistName: String? }

    private static func count(artist: String, title: String, session: URLSession) async -> Int? {
        var comps = URLComponents(string: "https://lrclib.net/api/search")!
        comps.queryItems = [URLQueryItem(name: "track_name", value: title),
                            URLQueryItem(name: "artist_name", value: artist)]
        guard let url = comps.url else { return nil }
        var req = URLRequest(url: url, timeoutInterval: 8)
        req.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        guard let (data, resp) = try? await session.data(for: req),
              (resp as? HTTPURLResponse)?.statusCode == 200,
              let rows = try? JSONDecoder().decode([Row].self, from: data) else { return nil }
        return rows.filter {
            SongGuesser.lrclibMatches(trackName: $0.trackName, artistName: $0.artistName, artist: artist, title: title)
        }.count
    }
}
