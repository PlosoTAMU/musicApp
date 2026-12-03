import Foundation

// Song title / artist guesser. Pure (no I/O): the download code hands it what
// yt-dlp reported plus what the library already knows, and gets back a clean
// title, the artists, featured artists, a version tag and a confidence score.
// Verbatim twin of desktop/src/songMeta.ts; both are pinned by the same
// fixture (musicAppTests/Fixtures/song-titles.json).
//
// Order of trust, highest first: user edit > YouTube Music metadata (yt-dlp
// `artists` + `track`) > title parse. LRCLIB never overrides on its own: it
// only says which of the two title orders it recognises.

enum SongSource: String, Codable { case user, ytm, parse }

struct SongMeta: Codable, Equatable {
    var title: String
    var artists: [String]
    var feat: [String]
    var version: String?
    var src: SongSource
    /// 0...100. `SongMeta.showThreshold` and up is shown in the library.
    var score: Int
    /// What yt-dlp called the video, and its channel — kept for Song Info.
    var ytTitle: String?
    var channel: String?
    /// LRCLIB's order counts when they were fetched; nil = not checked (or
    /// the check failed — the backfill retries those).
    var lrclib: LrclibCheck? = nil

    static let showThreshold = 70

    var isShown: Bool { score >= Self.showThreshold }
    var artistLine: String { artists.joined(separator: ", ") }

    enum Conf: String { case high, med, low }
    var conf: Conf { score >= 85 ? .high : score >= Self.showThreshold ? .med : .low }
}

/// What yt-dlp knows about one video.
struct RawSongInfo {
    var ytTitle: String
    var ytArtists: [String]? = nil
    var ytTrack: String? = nil
    var channel: String? = nil
    /// Song name from another source (Spotify oEmbed) — when it equals one
    /// side of "A - B", the other side is the artist.
    var titleHint: String? = nil
}

/// LRCLIB result counts for the two orders of an "A - B" title: `ab` = results
/// naming A as artist and B as title, `ba` the reverse. LRCLIB holds
/// user-submitted entries with the fields swapped, so both are often > 0; the
/// real order wins by a wide margin (measured: 20 vs 1–7).
struct LrclibCheck: Codable, Equatable {
    var ab: Int
    var ba: Int

    enum Order { case ab, ba }
    /// The order LRCLIB clearly prefers, or nil when it can't tell.
    var order: Order? {
        let hi = max(ab, ba), lo = min(ab, ba)
        if hi < 3 || hi < 3 * lo { return nil }
        return ab > ba ? .ab : .ba
    }
}

enum SongGuesser {

    // MARK: Keys

    /// Comparison key: compatibility-normalised, diacritics folded, lowercase,
    /// letters and digits only. Twin of songMeta.ts `artistKey`.
    static func key(_ s: String) -> String {
        let folded = s.precomposedStringWithCompatibilityMapping
            .folding(options: [.diacriticInsensitive], locale: nil)
            .lowercased()
        return String(folded.unicodeScalars.filter {
            CharacterSet.letters.contains($0) || CharacterSet.decimalDigits.contains($0)
                || $0.properties.numericType != nil
        }.map(Character.init))
    }

    // MARK: Regex helpers (NSRegularExpression mirrors the JS semantics we need)

    private static func re(_ p: String, _ ci: Bool = false) -> NSRegularExpression {
        // Patterns are compile-time constants; a bad one is a programming error.
        try! NSRegularExpression(pattern: p, options: ci ? [.caseInsensitive] : [])
    }
    private static func ns(_ s: String) -> NSRange { NSRange(s.startIndex..., in: s) }
    private static func sub(_ s: String, _ r: NSRange) -> String {
        Range(r, in: s).map { String(s[$0]) } ?? ""
    }
    private static func replace(_ s: String, _ r: NSRegularExpression, _ with: String) -> String {
        r.stringByReplacingMatches(in: s, range: ns(s), withTemplate: with)
    }
    private static func test(_ r: NSRegularExpression, _ s: String) -> Bool {
        r.firstMatch(in: s, range: ns(s)) != nil
    }
    /// JS `String.split(regex)` without capture groups.
    private static func split(_ s: String, _ r: NSRegularExpression) -> [String] {
        var out: [String] = []
        var last = s.startIndex
        for m in r.matches(in: s, range: ns(s)) {
            guard let rg = Range(m.range, in: s) else { continue }
            if rg.isEmpty { continue }
            out.append(String(s[last..<rg.lowerBound]))
            last = rg.upperBound
        }
        out.append(String(s[last...]))
        return out
    }

    // MARK: Normalisation

    private static let junk = ["official", "video", "audio", "lyric", "visualizer", "visualiser",
        "hd", "hq", "4k", "8k", "mv", "m/v", "explicit", "remaster", "out now",
        "premiere", "copyright free", "ncs", "eurodance", "soundtrack", "vietsub",
        "unnerfed", "from "]
    private static let junkPart = ["copyright free", "eurodance", "lyrics video", "vietsub",
        "soundtrack", "drumstep", "ncs"]
    private static let junkShort: [String: NSRegularExpression] = Dictionary(uniqueKeysWithValues:
        junk.filter { $0.count <= 3 }.map { ($0, re("(^|[^a-z0-9])\(NSRegularExpression.escapedPattern(for: $0))([^a-z0-9]|$)")) })
    private static let versionRE = re(#"\b(?:super |ultra |mega |very )?(?:slowed|sped up|nightcore|reverb|hardstyle|extended|bass boosted|version)\b"#, true)
    private static let featRE = re(#"[(\[]?\s*\b(?:feat\.?|ft\.?|featuring)\s+([^()\[\]\x{0001}]+?)\s*(?:[)\]]|$|(?=\s[(\[])|(?=\s*\x{0001}))"#, true)
    private static let bracketRE = re(#"[(\[]([^()\[\]]*)[)\]]"#)
    private static let sepRE = re(#"\s+[-–—|]\s+|\s*[-–—]\s+|(?<=\S)\s*\|\s*"#)
    private static let tag = "\u{0001}"

    private static func isJunk(_ inner: String) -> Bool {
        let low = inner.lowercased()
        if inner.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return true }
        return junk.contains { j in
            if let r = junkShort[j] { return test(r, low) }
            return low.contains(j)
        }
    }

    static func normalizeTitle(_ raw: String) -> String {
        var s = raw.precomposedStringWithCompatibilityMapping
        s = replace(s, re(#"\s\[[A-Za-z0-9_-]{11}\]$"#), "")
        s = String(String.UnicodeScalarView(s.unicodeScalars.filter { u in
            !((0x1F300...0x1FAFF).contains(u.value) || (0x2600...0x27BF).contains(u.value) || u.value == 0xFE0F)
        }))
        let spaced = re(#"\b(?:[a-z] ){3,}[a-z]\b"#)
        for m in spaced.matches(in: s, range: ns(s)).reversed() {
            guard let rg = Range(m.range, in: s) else { continue }
            s.replaceSubrange(rg, with: s[rg].replacingOccurrences(of: " ", with: ""))
        }
        s = s.replacingOccurrences(of: "“", with: "\"").replacingOccurrences(of: "”", with: "\"")
            .replacingOccurrences(of: "‘", with: "'").replacingOccurrences(of: "’", with: "'")
        return s
    }

    private static let multiSpace = re(#"\s{2,}"#)
    private static let edges = re(#"^[\s\-|:]+|[\s\-|]+$"#)
    private static func tidy(_ s: String) -> String {
        var t = s.replacingOccurrences(of: tag, with: "")
        t = replace(t, multiSpace, " ")
        t = replace(t, edges, "")
        return t.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static let artistSep = re(#",\s*|\s+&\s+|\s+x\s+|\s+vs\.?\s+|\s+_\s+"#, true)
    static func splitArtists(_ a: String) -> [String] {
        split(a, artistSep).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
    }
    private static let featSep = re(#",\s*|\s*&\s*|\s+and\s+"#, true)
    private static func splitFeat(_ s: String) -> [String] {
        split(s, featSep).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
    }

    /// Remove "feat. X" from one segment; anything trailing an unbracketed
    /// feat clause goes too ("ft. Charlie Puth Furious 7 Soundtrack").
    private static func takeFeat(_ seg: String) -> (rest: String, feat: [String]) {
        guard let m = featRE.firstMatch(in: seg, range: ns(seg)),
              let whole = Range(m.range, in: seg) else { return (seg, []) }
        let matched = String(seg[whole]).trimmingCharacters(in: .whitespacesAndNewlines)
        let bracketed = matched.hasPrefix("(") || matched.hasPrefix("[")
        let end = bracketed ? whole.upperBound : seg.endIndex
        return (String(seg[..<whole.lowerBound]) + " " + String(seg[end...]),
                splitFeat(sub(seg, m.range(at: 1))))
    }

    struct ParsedTitle {
        var parts: [String]     // 1 = no separator; 2 = "A - B"
        var hadTag: [Bool]      // per part: a version/junk bracket was removed from it
        var feat: [String]
        var versions: [String]
    }

    static func parseTitle(_ raw: String) -> ParsedTitle {
        var s = normalizeTitle(raw)
        s = replace(s, re(#""[^"]*"\s*$"#), "")
        var versions: [String] = []
        // Bracket pass: version tags and junk become a marker; the rest stays.
        var rebuilt = ""
        var last = s.startIndex
        for m in bracketRE.matches(in: s, range: ns(s)) {
            guard let rg = Range(m.range, in: s) else { continue }
            rebuilt += s[last..<rg.lowerBound]
            let whole = String(s[rg]), inner = sub(s, m.range(at: 1))
            if test(featRE, whole) {
                rebuilt += whole
            } else if test(versionRE, inner) {
                versions.append(replace(inner, re(#"\s+"#), " ").trimmingCharacters(in: .whitespaces))
                rebuilt += tag
            } else if isJunk(inner) {
                rebuilt += tag
            } else {
                rebuilt += whole
            }
            last = rg.upperBound
        }
        rebuilt += s[last...]
        s = rebuilt
        if let bare = re(#"\s(slowed(?: \+ reverb)?)$"#, true).firstMatch(in: s, range: ns(s)),
           let rg = Range(bare.range, in: s) {
            versions.append(sub(s, bare.range(at: 1)))
            s = String(s[..<rg.lowerBound]) + tag
        }

        var feat: [String] = []
        var segs: [(text: String, tag: Bool)] = split(s, sepRE).filter { !tidy($0).isEmpty }.map { p in
            let r = takeFeat(p)
            feat += r.feat
            return (r.rest, p.contains(tag))
        }
        segs = segs.filter { g in
            !tidy(g.text).isEmpty && !junkPart.contains { g.text.lowercased().contains($0) }
        }
        if segs.count == 1, let c = segs[0].text.firstIndex(of: ":") {
            let t = segs[0].text
            let off = t.distance(from: t.startIndex, to: c)
            if off > 0 && off < 12 {
                segs = [(String(t[..<c]), false), (String(t[t.index(after: c)...]), segs[0].tag)]
            }
        }
        if segs.count > 2 {
            let rest = segs.dropFirst()
            segs = [segs[0], (rest.map { $0.text }.joined(separator: " - "), rest.contains { $0.tag })]
        }
        let parts = segs.map { tidy($0.text.replacingOccurrences(of: tag, with: " ")) }
        return ParsedTitle(parts: parts.isEmpty ? [tidy(s)] : parts,
                           hadTag: segs.map { $0.tag }, feat: feat, versions: versions)
    }

    /// A bare track name (yt-dlp `track`): strip tags and feat, never split.
    static func cleanTrack(_ track: String) -> (title: String, versions: [String], feat: [String]) {
        let p = parseTitle(replace(track, re(#"\s+[-–—]\s+"#), " \u{2010} "))
        let title = p.parts.joined(separator: " - ").replacingOccurrences(of: " \u{2010} ", with: " - ")
        return (title, p.versions, p.feat)
    }

    // MARK: Channel

    private static func channelKey(_ channel: String) -> String {
        var c = replace(normalizeTitle(channel), re(#"\s-\sTopic$"#, true), "")
        c = replace(c, re(#"vevo|official|music|\btv\b"#, true), "")
        return key(c)
    }

    private static func channelMatches(_ channel: String?, _ side: String) -> Bool {
        guard let channel else { return false }
        let c = channelKey(channel)
        if c.count < 3 { return false }
        return splitArtists(side).contains { a in
            let k = key(a)
            if k.count < 2 { return false }
            return c == k || (k.count >= 4 && c.hasPrefix(k)) || (c.count >= 4 && k.hasPrefix(c))
        }
    }

    private static func isAllCaps(_ s: String) -> Bool {
        let letters = String(s.unicodeScalars.filter { CharacterSet.letters.contains($0) }.map(Character.init))
        return letters.count > 1 && letters == letters.uppercased()
    }

    private static func dedupe(_ names: [String]) -> [String] {
        var seen = Set<String>(), out: [String] = []
        for n in names {
            let k = key(n)
            if k.isEmpty || seen.contains(k) { continue }
            seen.insert(k); out.append(n.trimmingCharacters(in: .whitespaces))
        }
        return out
    }

    // MARK: Resolver

    static func resolve(_ info: RawSongInfo, knownArtists: [String: Int] = [:],
                        lrclib: LrclibCheck? = nil) -> SongMeta {
        let parsed = parseTitle(info.ytTitle)
        let version = parsed.versions.isEmpty ? nil : parsed.versions.joined(separator: ", ")
        func meta(_ title: String, _ artists: [String], _ feat: [String], _ version: String?,
                  _ src: SongSource, _ score: Int) -> SongMeta {
            SongMeta(title: title, artists: artists, feat: feat, version: version, src: src,
                     score: score, ytTitle: info.ytTitle, channel: info.channel, lrclib: lrclib)
        }

        if let ytArtists = info.ytArtists, !ytArtists.isEmpty, let ytTrack = info.ytTrack, !ytTrack.isEmpty {
            let t = cleanTrack(ytTrack)
            let artists = dedupe(ytArtists)
            let parsedArtists = parsed.parts.count == 2
                ? (splitArtists(parsed.parts[0]) + splitArtists(parsed.parts[1])).map(key) : []
            let agrees = artists.contains { parsedArtists.contains(key($0)) }
            let versions = t.versions.isEmpty ? parsed.versions : t.versions
            return meta(t.title, artists, dedupe(t.feat + parsed.feat),
                        versions.isEmpty ? nil : versions.joined(separator: ", "), .ytm, agrees ? 95 : 85)
        }

        if parsed.parts.count < 2 {
            return meta(parsed.parts.first ?? tidy(info.ytTitle), [], dedupe(parsed.feat), version, .parse, 30)
        }

        let a = parsed.parts[0], b = parsed.parts[1]
        func known(_ side: String) -> Bool { splitArtists(side).contains { (knownArtists[key($0)] ?? 0) >= 1 } }
        var flip = false
        let score: Int
        let hint = info.titleHint.map(key) ?? ""
        if let order = lrclib?.order { flip = order == .ba; score = 90 }
        else if !hint.isEmpty && hint == key(b) { score = 90 }
        else if !hint.isEmpty && hint == key(a) { flip = true; score = 90 }
        else if channelMatches(info.channel, a) { score = 90 }
        else if channelMatches(info.channel, b) { flip = true; score = 85 }
        else if known(a) && !known(b) { score = 85 }
        else if known(b) && !known(a) { flip = true; score = 75 }
        else if parsed.hadTag[0] && !parsed.hadTag[1] { flip = true; score = 55 }
        else { score = isAllCaps(a) && isAllCaps(b) ? 45 : 70 }

        let artistSide = flip ? b : a, titleSide = flip ? a : b
        return meta(titleSide, dedupe(splitArtists(artistSide)), dedupe(parsed.feat), version, .parse, score)
    }

    // MARK: LRCLIB helpers

    /// The two (artist, title) readings worth asking LRCLIB about.
    static func lrclibCandidates(_ ytTitle: String) -> (a: String, b: String)? {
        let p = parseTitle(ytTitle)
        return p.parts.count == 2 ? (p.parts[0], p.parts[1]) : nil
    }

    /// True when an LRCLIB search result names this artist and title.
    static func lrclibMatches(trackName: String?, artistName: String?, artist: String, title: String) -> Bool {
        let ta = key(artistName ?? ""), tt = key(trackName ?? ""), wantT = key(title)
        if ta.isEmpty || tt.isEmpty || wantT.isEmpty { return false }
        let artistHit = splitArtists(artist).contains { a in
            let k = key(a)
            return k.count >= 2 && (ta == k || ta.contains(k))
        }
        return artistHit && (tt == wantT || tt.hasPrefix(wantT))
    }

    /// Count of songs per artist key, for `resolve(knownArtists:)`.
    static func artistCounts<S: Sequence>(_ metas: S) -> [String: Int] where S.Element == SongMeta {
        var m: [String: Int] = [:]
        for s in metas { for a in s.artists { let k = key(a); if !k.isEmpty { m[k, default: 0] += 1 } } }
        return m
    }
}

// MARK: - Cloud wire format (library doc field `song`) — twin of songMeta.ts

extension SongMeta {
    /// Compact dictionary written to `users/{uid}/library/{doc}.song`.
    var wire: [String: Any] {
        var w: [String: Any] = ["t": title, "a": artists, "src": src.rawValue, "s": score]
        if !feat.isEmpty { w["f"] = feat }
        if let version, !version.isEmpty { w["v"] = version }
        if let ytTitle, !ytTitle.isEmpty { w["yt"] = ytTitle }
        if let channel, !channel.isEmpty { w["ch"] = channel }
        return w
    }

    /// Parse a `song` field; nil when it is missing or malformed.
    init?(wire: Any?) {
        guard let o = wire as? [String: Any], let t = o["t"] as? String,
              let a = o["a"] as? [Any], let s = wireInt(o["s"]) else { return nil }
        let strs: (Any?) -> [String] = { ($0 as? [Any])?.compactMap { $0 as? String } ?? [] }
        let src = SongSource(rawValue: o["src"] as? String ?? "") ?? .parse
        self.init(title: t, artists: a.compactMap { $0 as? String }, feat: strs(o["f"]),
                  version: o["v"] as? String, src: src == .user || src == .ytm ? src : .parse,
                  score: max(0, min(100, s)), ytTitle: o["yt"] as? String, channel: o["ch"] as? String)
    }

    enum Pick { case local, incoming }

    /// Which of a local and an incoming (cloud) value to keep. A user edit
    /// beats any guess; between two user edits the incoming one is newer;
    /// between two guesses the higher score wins, ties go to the incoming
    /// value, so every device converges on the same answer.
    static func pick(local: SongMeta?, incoming: SongMeta?) -> Pick {
        guard let incoming else { return .local }
        guard let local else { return .incoming }
        let lu = local.src == .user, iu = incoming.src == .user
        if lu != iu { return lu ? .local : .incoming }
        if lu { return .incoming }
        return incoming.score >= local.score ? .incoming : .local
    }

    /// Same title/artists/feat/version/source/score (ignores provenance).
    func sameValue(as o: SongMeta?) -> Bool {
        guard let o else { return false }
        return title == o.title && artists == o.artists && feat == o.feat
            && (version ?? "") == (o.version ?? "") && src == o.src && score == o.score
    }
}
