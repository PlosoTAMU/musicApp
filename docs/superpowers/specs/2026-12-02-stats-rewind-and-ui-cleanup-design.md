# Listening stats, Rewind, song metadata, and UI cleanup

Status: implementation spec, v2 (2026-12-03). Supersedes the v1 summary spec
reviewed on 2026-12-02 (self-audit + external review by GPT-5.6 Sol). Every
decision from v1 stands unless this document says otherwise; each change is
marked **v2**.
Mockups: Slides artifact "Pulsor redesign: screens".
Branch: `stats-rewind`. CI: `.github/workflows/ios-ci.yml`.

## 0. Scope, decisions, conventions

### 0.1 Decisions made with the user

| Decision | Source |
|---|---|
| Plays stored in Firestore, merged across iOS and desktop | 2026-12-02 |
| Recaps: monthly **and** yearly | 2026-12-02 |
| Pulsor-only stats limited to Sound Persona and effect specifics | 2026-12-02 |
| No history exists before this feature; nothing to backfill | 2026-12-02 |
| Scope: everything in this spec, **iOS and desktop** | 2026-12-03 |
| Library rows show the guessed title and artist only when confidence is at least 70; otherwise the YouTube title | 2026-12-03 |
| Verification: push branch `stats-rewind`, GitHub macOS runner builds, runs XCTest and screenshots the real app in the simulator | 2026-12-03 |

### 0.2 Platform split

| Feature | iOS | Desktop |
|---|---|---|
| Song title/artist guess at download + backfill | yes | yes |
| Song Info: source, confidence, edit title/artist | yes | yes (dialog) |
| Play logging (journal + Firestore) | yes | yes |
| Stats (month view, Song Stats, Sound, Effects) | Stats tab | Stats page in the sidebar |
| Check artists | yes | yes (dialog) |
| History settings (pause, effects logging, recap time zone, export, delete) | yes | yes |
| Rewind story + share card | yes | no (**v2**: Rewind is a phone format; desktop shows "Open Rewind on your phone") |
| UI cleanup, Part 6 | yes | yes, desktop rows |

### 0.3 Conventions

- **Twins.** Every pure module exists in Swift and TypeScript with the same
  name stem and the same behaviour: `SongMeta.swift` / `songMeta.ts`,
  `PlayLog.swift` / `playLog.ts`, `StatsEngine.swift` / `statsEngine.ts`.
  Each pair is pinned by a shared JSON fixture in `musicAppTests/Fixtures/`.
  The TS test writes the expected output; the Swift test compares against it.
- **Pure core, thin glue.** State machines and maths take an injected clock and
  return values; journals, Firestore and UI are glue around them.
- **Tests.** Desktop: `desktop/tests/*.test.ts`, run by `node tests/run.js`
  (async suites register in `globalThis.__asyncTests`). iOS: `musicAppTests/`,
  hosted XCTest, run in CI.
- **Screenshots.** `ci/screens.txt` lists screens. `ci/screenshots.sh` seeds the
  simulator container with the 166-song library fixture, launches the real app
  once (so the backfill runs against live LRCLIB), then relaunches with
  `-PulsorScreen <name>`. `DebugScreens.swift` (compiled only in DEBUG) maps a
  name to a tab, sheet or Rewind card, and seeds play history from
  `musicAppTests/Fixtures/plays-sample.json` when the screen needs it.

---

## 1. Song metadata

### 1.1 Status

Done in phase 1 (commit "Guess song title and artist at download time"):
`SongMeta.swift`, `SongMetaService.swift`, `desktop/src/songMeta.ts`,
`desktop/src/songStore.ts`, wired into every download path and a one-time
backfill on both platforms. Measured on the 166-title fixture:

| | Right (of 145 known) | Shown (score ≥ 70) | Shown but wrong |
|---|---|---|---|
| Title parse + channel + library artists | 142 | 143 / 166 | 3 |
| + LRCLIB order check | 145 | 147 / 166 | 0 |

### 1.2 The guess

Input (`RawSongInfo`): yt-dlp `title`, `artists`, `track`, `channel`, and an
optional title hint (Spotify oEmbed song name). Output (`SongMeta`):

```
{ title, artists: [String], feat: [String], version: String?, src: "user"|"ytm"|"parse",
  score: 0..100, ytTitle, channel, lrclib: {ab, ba}? }
```

Scoring, first rule that applies:

| Evidence | Score |
|---|---|
| User edit | 100 |
| YouTube Music `artists` + `track`, and the title parse names one of them | 95 |
| YouTube Music `artists` + `track` | 85 |
| LRCLIB prefers one order (≥ 3 results and ≥ 3× the other order) | 90 |
| Spotify song name equals one side of "A - B" | 90 |
| Channel name matches side A / side B (B → flip) | 90 / 85 |
| Side A is an artist elsewhere in the library, B is not / the reverse (flip) | 85 / 75 |
| Only side A had a removed tag ("(Slowed)") → A is the title (flip) | 55 |
| "A - B", both sides all caps | 45 |
| "A - B" otherwise | 70 |
| No separator | 30 (artists empty) |

Shown in place of the YouTube title when `score ≥ 70` (`SHOW_THRESHOLD`).
Confidence words, for Song Info and Check artists: high ≥ 85, medium 70 to 84,
low < 70.

**v2:** LRCLIB returns user-submitted rows with artist and title swapped, so
"both orders found" is common. The check counts matching rows per order instead
of using booleans. Measured: the real order gets 20 (the API cap), the swapped
order 0 to 7.

### 1.3 Storage and sync

- iOS: `Download.songMeta` in `downloads.json`. Desktop: `localStorage`
  `pulsor.songMeta.v1`, keyed by YouTube id.
- **v2, phase 2 (done):** the library doc `users/{uid}/library/{docId}` gains a
  map field `song` in compact keys:
  `{ t: title, a: [artists], f?: [feat], v?: version, src, s: score, yt?: ytTitle, ch?: channel }`
  (`SongMeta.wire` / `songToWire`; `lrclib` stays local). Written when a doc is
  first mirrored, when a guess or backfill changes the value, and on a user edit
  (iOS: `metaFields`, `pushMeta` skips song-only writes the doc already holds;
  desktop: `Replicator.pushSong`, `updateDoc` on the canonical doc). Read from
  every snapshot written by another device. The merge rule (`SongMeta.pick` /
  `pickSong`), applied on receive and before a local guess is stored:
  a user edit beats any guess; between two user edits the incoming one wins
  (the doc is last-writer-wins); between two guesses the higher score wins and
  a tie goes to the incoming value, so all devices converge. A remote value is
  applied without re-broadcast. This replaces v1's separate `meta/songs` doc:
  the library doc already exists per song on both platforms and is already
  synced, so there is one record per song instead of two.
- Artist identity is the comparison key (`SongGuesser.key` / `artistKey`:
  compatibility-normalised, accents folded, lowercase, letters and digits).
  "DJ HOLANDA", "Dj Holanda" and "dj holanda" are one artist; the name shown
  is the spelling used by the most songs, ties broken by the most recent edit.
- **Artist merges** (user says "Mc Jhey" and "MC Jhey JJ" are the same):
  `users/{uid}/meta/artists` `{ merges: { fromKey: toKey } }`. Applied when
  stats are computed.

### 1.4 Display rules

| Surface | Title | Second line |
|---|---|---|
| Library row (iOS, desktop) | `displayTitle` | artist line; version tag as a small outline tag |
| Mini player | `displayTitle` | artist line, else nothing |
| Now Playing | `displayTitle` | artist line |
| Queue rows | `displayTitle` | artist line (iOS); desktop queue rows are one line |
| Up Next strip, playlists, song picker, lyrics header | `displayTitle` | unchanged |
| Lock screen / Control Center (`MPNowPlayingInfoCenter`) | `displayTitle` | artist |
| Sorting | by `displayTitle` | |
| Search | YouTube name, guessed title, artists, featured artists, accent-folded | |

The file name and `Download.name` never change; rename still edits `name`.

Every iOS player surface goes through `SongDisplay.title(id, fallback:)` /
`SongDisplay.artist(id)` (`Download.swift`), wired to `DownloadManager` like
`TrackRef.ytIDProvider`. Lyrics lookup tries the shown guess first
(`LyricsQueryBuilder.candidates(…, song:)`).

### 1.5 Song Info edit (phase 2, done)

Song Info gains rows **Title**, **Artist**, **Source** (YouTube, Spotify, Files),
**Artist from** ("YouTube Music", "Title, checked with LRCLIB", "Title",
"You"), **Confidence** (High, Medium, Low) and an **Edit** button. The edit sheet
has a Title field, an Artists field (comma separated), a Featured field and a
Version field. Saving sets `src: "user"`, `score: 100`, writes `song` to the
library doc, and recomputes open stats. "Swap title and artist" is one tap.

### 1.6 Check artists (phase 4)

Before the Stats month view and before a Rewind plays: if any top-20 song, or
any song credited to a top-5 artist, has score < 70, show **Check artists**:
each flagged song with its guessed title and artist, a swap button, an Edit
button, and "Looks right" (sets score 100 without changing values). "Skip for
now" continues. The sheet appears at most once per period per day.

---

## 2. Play logging

### 2.1 Terms

- **Listen**: one continuous engagement with one queue entry. Starts when the
  track first becomes audible; ends on track change, stop, queue end, or a pause
  longer than 30 minutes (resuming after that starts a new listen).
  Repeat-one: each wrap to the start is a new listen.
- **Segment**: the part of a listen played on one device in one stretch. A
  listen has several segments when it is handed off or when the app is killed.
- **wall**: ms audio was playing. Excludes paused time.
- **media**: ms of track content played = Σ (wall interval × speed in force).
  A seek adds nothing; replaying a section counts again.
- **dur**: track length after crop, media ms, captured when the segment opens.

### 2.2 Segment record

```
{
  v: 1,
  lid: string,          // listen id, UUID
  dev: "ios" | "desktop",
  did: string,          // first 8 chars of the device id
  seq: number,          // 0, 1, … per (lid, did)
  k: string,            // song key: YouTube id, else "u:" + library UUID
  t: number,            // segment start, UTC ms (ServerClock)
  tq: 0 | 1,            // 1 = ServerClock synced this session
  tz: string,           // IANA zone at t
  z: number,            // UTC offset minutes at t
  wall: number,
  media: number,
  dur: number,
  end: "done" | "next" | "prev" | "stop" | "handoff" | "pause" | "crash",
  ctx: "pl" | "queue" | "single",
  fx: [{ s, p, b, r, ms }]
}
```

`fx`: distinct effect settings in force while playing, with wall ms at each.
`s` speed ×1000, `p` pitch cents, `b` bass dB ×10, `r` reverb %. Default sound
(speed 1, pitch 0, bass 0, reverb 0, or effects bypassed) is not listed, so
`wall − Σ fx.ms` is time at normal sound. Settings within jitter of each other
(speed ±10, pitch ±10, bass ±5, reverb ±2, in stored units) merge into the first.
At most 8 entries: when a 9th appears, the two entries with the least `ms`
merge into the one with more `ms`. With effects logging off (2.8), `fx` is `[]`.

**v2:** `ctx` drops "shuffle": shuffle is a property of how a playlist was
started, not of a listen, and nothing in Stats used it.

### 2.3 The listen state machine (`PlayLog`, pure twin)

```
PlaySession(key, dur, lid, ctx, dev, did, seq, startUtc, tz, z, tq, fx0)
  setPlaying(Bool, nowMono)       // accumulates wall + media + fx bucket
  setFx(FxSetting?, nowMono)      // nil = default sound / bypass
  snapshot(nowMono) -> Segment    // for checkpoints; does not close
  close(end, nowMono) -> Segment
```

`nowMono` is a monotonic clock (`ProcessInfo.systemUptime` /
`performance.now()`), so wall time is immune to clock changes. `t` comes from
ServerClock once, at open.

`PlayLogger` (glue, one per app) owns the current session and reacts to player
events:

| Event | Action |
|---|---|
| Track starts (any reason) | close the current session with the pending reason; open a new one: new `lid`, unless an adopted lid matches (2.4) |
| Play / pause | `setPlaying` |
| Pause lasting 30 min | on the next resume: close with `pause`, open a new listen for the same track |
| Effect change | `setFx` |
| Natural end | pending reason `done`, then the next track starts (or stop) |
| User next / row tap / Siri next | pending reason `next` |
| Previous | `prev` |
| Stop, queue end | close with `stop` |
| This device loses the seat (another device takes over) | close with `handoff` |
| Repeat-one wrap | close with `done`, open a new listen |
| App terminates / goes to background while paused | checkpoint |

**v2 (built) details:** `stop()` closes with a pending `done` when there is
one (the last song of the queue played out is a play, not a stop).
`setDur(ms)` fills `dur` when the length is unknown at the start (desktop
learns it from metadata after `play()`). `ctx`: `queue` for queue-driven
starts and takeovers, `pl` while iOS is in playlist mode, else `single`.
Core: `desktop/src/playLog.ts` and `musicApp/PlayLog.swift`, both pinned by
the 10 scripts in `musicAppTests/Fixtures/playlog-scripts.json` (expected
ops in `playlog-expected.json`). Glue: `desktop/src/playHistory.ts`,
`musicApp/PlayHistory.swift`.

Hooks (iOS `AudioPlayerManager`): `next(reason:)` with `.done` from the six
completion-handler call sites and `.next` elsewhere; `previous()`; `play(_:)`;
`pause()`; `resume()`; `stop()`; the `didSet` of `playbackSpeed`, `pitchShift`,
`bassBoost`, `reverbAmount`, `effectsBypass`. Desktop `engine.ts`:
`trackEnded()` → `done`; `applyLocal` next/prev; `playLocal`; `LocalPlayer`
play/pause events; the effects store setter.

### 2.4 Listen identity across a handoff

`PlaybackState` gains `lid` (string, optional; wire key `"lid"`). The owner
publishes its logger's current `lid`. When a device takes over
(`takeOverHere` on iOS, `takeOverHere` on desktop) and starts the same track
that the remote state names, the logger adopts the state's `lid` and the next
segment uses it with `seq` continuing from 0 on this device. Old app versions
ignore the field, and the reader's fallback merge (2.6) covers them.

### 2.5 Journal and upload

- Journal: `plays.jsonl` (iOS: Application Support; desktop: `userData`). Lines:
  `{"op":"cp",seg}` every 10 s of playing, on pause and on background,
  `{"op":"close",seg}`, `{"op":"sent",id}`. **v2 (built):** no `open` line: a
  crash before the first checkpoint loses under 10 s, and a segment under 1 s
  is never logged anyway.
- Launch: replay the journal. An `open` or `cp` with no `close` becomes a
  segment closed with `end: "crash"` using its last snapshot. Every closed
  segment without `sent` is queued.
- Upload: `update(users/{uid}/plays/{YYYY-MM}, { "e.<lid>_<did>_<seq>": seg })`,
  UTC month of `t`; on not-found, `set(..., merge: true)`. Same key twice =
  same value, so retries and replays are idempotent. On success append `sent`.
  Compaction: when the journal passes 1 MB, rewrite it keeping only unsent
  segments.
- Segments shorter than 1 s of wall are not logged.
- Signed-out (no home): the journal still records; upload starts after sign-in.
- Doc size: ~250 B per segment; at 700 KB the writer moves to `{YYYY-MM}-2`
  (then `-3`…). It learns the current suffix by reading the doc's byte estimate
  kept in field `n` (segment count, incremented with `FieldValue.increment`).
- Tombstones: "Remove a play" (Song Stats) writes, for each segment of the
  listen, `{ "e.<id>": delete, "x.<id>": true }`. Readers ignore any `e` id
  present in `x` (a segment is uploaded once, after which no device writes it
  again, so uploaders need not read `x`).
- **v2 (built):** "Delete history" writes `historyClearedAt` (ServerClock ms)
  to `meta/settings`; every uploader drops queued segments with `t` before it,
  so a device that was offline during the delete cannot bring history back.
- Index exemption: `firestore.indexes.json` with `fieldOverrides` for `e` and
  `x` on collection group `plays` (indexes off). Deploy with the Firebase CLI
  (the user's step; documented in the PR).

### 2.6 Merging segments into listens (`StatsEngine`)

1. Group by `lid`.
2. **Fallback merge** for segments from old clients or failed adoption: two
   groups with the same `k` on different devices merge when the earlier one's
   last segment ended `handoff`, `stop` or `pause` and the later one starts
   within 120 s of `t + wall` of the earlier.
3. A listen: `wall` = Σ, `media` = Σ, start = min `t`, device = the one with
   the most wall, `end` = last segment's `end`, `fx` = merged buckets.
4. **Play**: `wall ≥ 30 000`, or for `dur < 60 000`, `media ≥ dur / 2`.
5. **Skip**: listen ends `next` and `wall < 30 000`.
6. **Minutes listened**: Σ `wall` of plays / 60 000, rounded down.

### 2.7 Time

- `t` from ServerClock; `tq` = whether it synced this session.
- Hour and weekday stats use each segment's own `tz`.
- Months and years use the **recap time zone** (2.8). Readers for month M load
  UTC docs for M−1, M, M+1 (with suffixes) and keep listens whose start falls in
  M in the recap zone.

### 2.8 Settings and privacy

`users/{uid}/meta/settings` (merged with the existing settings doc fields
untouched):

| Field | Default | Effect |
|---|---|---|
| `history` | true | false: the logger opens no sessions on any device |
| `fxLog` | true | false: segments carry `fx: []` |
| `recapTz` | device zone at first Stats open | month/year boundaries |

History screen (iOS: Stats ⋯ → Listening history; desktop: sidebar
"Listening history…"): the three settings, **Export** (JSON of all segments,
song metadata and settings; iOS share sheet, desktop save dialog), **Delete
history** (confirm; deletes `plays/*`, `recaps/*`, the local journal), and a
count ("1,284 plays since March 2026").

---

## 3. Stats engine (`StatsEngine`, pure twin)

Input: listens (2.6) for a period, song metadata by key, artist merges,
settings, the period's bounds and zone, and the previous period's listens.

Output (`PeriodStats`):

```
minutes, plays, skips, uniqueSongs, uniqueArtists, daysListened, longestStreak,
minutesDelta (vs previous period, %), topSongs [{k, plays, minutes, rank}],
topArtists [{key, name, plays, minutes, rank}], hours [24 plays],
weekdays [7 plays], firstListen, sound: SoundSummary?, fxClaims [...],
months [12 minutes] (year only), eligibility: Eligibility
```

- Ranking songs: plays desc, minutes desc, earliest first play, key.
  Artists: minutes desc, plays desc, name. A song with two artists credits
  both in full. Songs with no artist are left out of artist rankings.
- **Streak**: longest run of consecutive recap-zone days with ≥ 1 play.
- **Sound** (needs ≥ 60 min of plays with `fxLog` on): duration-weighted mean
  of speed, pitch, bass, reverb over all play wall time (default sound counts
  as 1×, 0, 0, 0). Persona name, first match:

  | Persona | Rule |
  |---|---|
  | Slowed + Reverb | speed < 0.95 and reverb > 15 % for > 50 % of minutes |
  | Slowed | speed < 0.95 for > 50 % of minutes |
  | Sped Up | speed > 1.05 for > 50 % of minutes |
  | Bass Heavy | bass > +3 dB for > 50 % of minutes |
  | Pitched | pitch ≠ 0 for > 50 % of minutes |
  | Mostly Untouched | effects on for < 20 % of minutes |
  | Mixed | otherwise |

- **Effect claims**: "never at normal speed" = songs with ≥ 5 plays where every
  play spent ≥ 95 % of its wall time at speed ≠ 1. "Never changed" = ≥ 5 plays,
  no `fx` at all. "Favourite setting" = the `fx` bucket with the most ms.
- **Slowed downloads** (version tag from metadata, not effects): count of songs
  played whose `version` contains slowed, reported as its own line.
- **Eligibility** (v1 table, unchanged):

  | Part | Minimum |
  |---|---|
  | Monthly Rewind | 60 min, 20 plays, 5 days |
  | Yearly Rewind | 3 months that meet the monthly minimum |
  | Top song card | top song has 3 plays |
  | Top artists card | 3 artists with 3+ plays |
  | Listening clock | 30 plays |
  | Your sound | 60 min with effects logging on |
  | Effects card | one qualifying claim |
  | Your year | months with data only |

  Stats tab below the monthly minimum: "Not enough yet" with three progress
  bars (minutes, plays, days).

---

## 4. Stats UI

### 4.1 iOS Stats tab (4th tab, `chart.bar` icon, label "Stats")

Scroll view, from the top:

1. Header: month name ("December"), chevrons for previous/next month, ⋯ menu
   (Listening history, Recap time zone, Check artists).
2. If the month is eligible and ended ≥ 1 day ago, or it is the current year's
   Rewind week (Dec 1 to Jan 7): a **Rewind** banner card ("Your November
   Rewind" / "Your 2026 Rewind").
3. Minutes: large number, "minutes listened", delta vs last month ("+18 % from
   November"), plays and days as a caption.
4. Top songs: five rows (rank, art, title, artist, plays), "See all".
5. Top artists: five rows (rank, circle art from the artist's top song, name,
   minutes).
6. Listening clock: 24 bars, current hour labels at 12 AM, 6 AM, 12 PM, 6 PM.
7. Sound: persona name, three bars (speed, reverb, bass) with the average, "See
   more" → Sound screen.
8. Effects: up to three claims, "See more" → Effects screen.
9. Footnote: "Counted on this phone and your desktop. A play is 30 seconds or
   more."

Early in the month (not eligible): sections 3 to 5 still show with what exists;
a "Not enough yet" card replaces the Rewind banner with three progress bars.
Empty month: "No listening in December yet."

Song Stats sheet (tap a song anywhere in Stats): art, title, artist, plays,
minutes, rank this month, skips, first played, plays per day bar chart for the
month, effects used (top buckets), and **Remove a play** (list of listens with
date and time, swipe to delete).

### 4.2 Desktop Stats page

Sidebar item "Stats" (between Queue and playlists). Main area: same sections as
iOS in a two-column grid; tables instead of rows; month picker. Rewind banner
says "Your November Rewind is ready on your phone".

**As built:** the desktop has no sidebar (Now Playing rail + one content
column), so "Stats" is a link in the content header beside Lyrics; it swaps the
content column for the Stats page and reads "Library" to go back. "Listening
history…" is in the bottom status bar and in the Stats header, beside "Check
artists". Song Stats opens as a dialog from a top-song row.

---

## 5. Rewind (iOS)

- Full-screen cover from the Stats banner. Story player: progress segments at
  the top, tap right = next, tap left = back, press and hold = pause, swipe down
  = close, 6 s per card, VoiceOver: each card is one element with a full
  sentence label, and "Next card" / "Previous card" actions.
- Monthly cards: 1 Intro (plays, songs, artists, days), 2 Minutes (+ longest
  streak), 3 Top song, 4 Top artists, 5 Listening clock, 6 Your sound,
  7 Effects, 9 Share. Yearly adds 8 Your year (12 month bars). Cards below their
  minimum are skipped, never shown empty.
- Colours come from the top song's artwork (sampled, darkened to 7:1 with bone
  text), as in the mockups.
- **Snapshots**: opening a Rewind ≥ 3 days after the period ends writes
  `users/{uid}/recaps/{YYYY-MM | YYYY}` with the computed `PeriodStats`, song
  titles/artists as shown, and `at`. Later opens read the snapshot. ⋯ on the
  share card: "Update with corrections" recomputes and overwrites.
- **Share card**: a 1080×1920 image rendered with `ImageRenderer`: top 5 songs,
  top 5 artists, minutes, persona. "Hide songs" lets the user untick songs (the
  next one moves up). Buttons: Share (share sheet), Save image (Photos, add-only
  permission), Make playlist (top 25 songs as "November 2026 Rewind"; if it
  exists, offer Replace), Watch again.

---

## 6. UI cleanup (existing screens)

Colour roles: red = play button, progress, current item, selected tab;
destructive red only inside confirmations and swipe actions.

| Screen | Change |
|---|---|
| All (iOS) | Remove the two red radial glows in `AppBackground`. Unselected tab labels 55 % opacity. |
| Downloads | Plain rows with inset dividers. Row: art, title, artist, version tag, duration, quiet ⋯ (Add to playlist, Song info, Rename, Delete). Swipe: Playlist, Delete. "Select" in the toolbar: multi-select with Add to playlist / Delete. Source chip removed from rows (kept in Song Info and as a filter). |
| Mini player | Second line: artist (sentence case) or nothing. Paused remote: "Paused. Tap to play here." |
| Now Playing | Labelled control row under the transport (Repeat, Effects, Lyrics, Add, Crop), all first-class. Effects shows its value in red when on. Background: flat tint sampled from artwork, darkened to 7:1. Artist under the title. "Cropped" as an outline tag. |
| Queue | Header "Playing from your queue, 6 songs left". Last 2 played shown dimmed above Now playing, "Show all 8". Clear as text. |
| Playlists | 2×2 cover collage; length "1 hr 18 min". |
| Song Info | 1.5 rows; fewer eyebrows. |
| Desktop | Row: title + artist line + version tag; ⋯ on every row; Play and Queue on hover and keyboard focus; search field and a separate "Download link" button; "Listening history…" in the sidebar. |
| Copy | No em dashes or middle dots in new UI strings. |

**As built (phase 6):** iOS Downloads keeps swipe right to queue alongside the
new trailing swipe (Playlist, Delete); the source filter is a menu beside the
search field. Desktop library rows drop the folder chip (folder stays
searchable and in Song info); Play and Queue show on hover and keyboard focus,
everything else is in ⋯ (same items as right-click). The desktop paste row is
hidden until "Download link" is pressed or a download is running.

Rejected review suggestions: one Firestore doc per play (12× the reads for a
year view; the keyed month map is idempotent); moving Lyrics/Crop into a ⋯ menu
(every Now Playing option stays first-class by design).

---

## 7. Firestore

| Path | Writer | Notes |
|---|---|---|
| `users/{uid}/library/{docId}.song` | downloader / editor | 1.3 |
| `users/{uid}/plays/{YYYY-MM}[-n]` | owner device | `e` map, `x` tombstones, `n` count |
| `users/{uid}/meta/settings` | any | `history`, `fxLog`, `recapTz` |
| `users/{uid}/meta/artists` | any | `merges` |
| `users/{uid}/recaps/{period}` | the phone | snapshot |

Rules: the existing `users/{uid}/{document=**}` owner rule covers all of these.
Indexes: `firestore.indexes.json` (2.5).

---

## 8. Build order and test gates

Each phase ends with its gate passing: desktop `node tests/run.js` green, CI
green (build, XCTest, screenshots), and the screenshots reviewed.

| Phase | Work | Gate |
|---|---|---|
| 1 ✓ | Song guess at download + backfill, both platforms | 166-title fixture: 145/145 with LRCLIB, 0 shown-but-wrong, Swift = TS per case; live yt-dlp + LRCLIB run; library screenshot |
| 2 | `song` on library docs (both directions), Song Info rows + edit, display rules 1.4 on mini player / Now Playing / queue / lock screen | round-trip tests of the doc field; user edit survives a re-download and a remote guess; screenshots: library, Song Info, edit sheet, Now Playing |
| 3 | `PlayLog` twins, `PlayLogger` glue, journal, upload, `lid` in `PlaybackState`, settings fields | scripted sessions in both twins (pause, seek, speed change, crash replay, handoff adoption, 30-min pause, repeat-one, < 1 s ignored); journal replay idempotent; segment JSON identical between twins |
| 4 | `StatsEngine` twins, Stats tab, Song Stats, Sound, Effects, history screen, Check artists; desktop Stats page | engine fixture (`plays-sample.json`) with hand-checked expected values; Swift = TS; screenshots of every Stats screen, early-month and empty states |
| 5 | Rewind player, cards, minimums, snapshots, share card, make playlist | card selection per minimum; snapshot write/read; screenshots of every card and the share card |
| 6 | UI cleanup (Part 6) | screenshots of every touched screen, before and after |

## 9. Open questions

- "minutes listened" on the share card in full, or "min"? Default: in full.
- Ask for the recap time zone during Stats onboarding, or only in settings?
  Default: settings only, defaulting to the device zone.
- Desktop yt-dlp in `~/.pulsor` is never updated; it is old enough that
  YouTube answers 403. Out of scope here, but the desktop should run
  `yt-dlp -U` weekly (noted for the user).
