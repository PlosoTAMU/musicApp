# Listening stats, Rewind, and UI cleanup

Status: proposed, reviewed (self-audit + external review by GPT-5.6 Sol, 2026-12-02).
Mockups: Slides artifact "Pulsor redesign: screens".

## Goals

1. Log every listen once, correctly, across iOS and desktop, online or offline.
2. A Stats tab (month view) and a Rewind story (monthly and yearly).
3. Pulsor-only stats are limited to Sound Persona and effect specifics.
4. Clean up the current UI: fewer red elements, plain rows, readable tabs, honest copy.

Non-goals: social features, server-side jobs (Cloud Functions), recommendations.

---

## Part 1: Play logging

### 1.1 Terms

- **Listen**: one continuous engagement with one queue entry. It starts when the
  track first becomes audible and ends on track change, stop, queue end, or a
  pause longer than 30 minutes (resuming after that starts a new listen).
  Repeat-one: each wrap to the start begins a new listen.
- **Segment**: the part of a listen played on one device. A listen has one
  segment unless playback is handed off or paused and resumed.
- **wallMs**: real time audio was audible. Excludes paused and buffering time.
- **mediaMs**: track content actually played: the sum of played intervals in
  the media timeline. A seek adds nothing; replaying a section counts again.
  At 0.5× speed, 60 s of wallMs is 30 s of mediaMs.
- **dur**: track length after crop, in media ms, captured when the segment opens.

### 1.2 Listen identity across devices

Add `listenId` (UUID v4) to the shared playback state next to `epoch` and `rev`
(`desktop/src/protocol.ts`, `musicApp/Sync/`). The owner sets a new `listenId`
whenever the current track changes. A handoff keeps it, so the new owner's
segment joins the same listen. Only the device that owns audio
(`ownerDeviceID`) writes segments.

### 1.3 Segment record

```
{
  v: 1,                       // schema version
  lid: string,                // listenId
  dev: "ios" | "desktop",
  did: string,                // DEVICE_ID (short form)
  seq: number,                // segment index within the listen on this device
  k: string,                  // song key: YouTube id, else library UUID
  t: number,                  // segment start, server-corrected UTC ms
  tq: 0 | 1,                  // 1 = ServerClock synced this session, 0 = device clock
  tz: string,                 // IANA time zone, e.g. "America/Chicago"
  z: number,                  // UTC offset in minutes at t
  wall: number,               // wallMs
  media: number,              // mediaMs
  dur: number,                // cropped duration, media ms
  end: "done" | "next" | "prev" | "stop" | "handoff" | "pause" | "crash",
  ctx: "pl" | "queue" | "shuffle" | "single",
  fx: [{ s, p, b, r, ms }]    // see 1.6; empty when effects were never on
}
```

`end` records what closed the segment. Listen-level outcomes (play, skip) are
derived when segments are merged (1.5).

### 1.4 Storage

- Firestore: `users/{uid}/plays/{YYYY-MM}` where the month is the **UTC** month
  of `t`. Segments live in a map field `e`, keyed `"{lid}_{did}_{seq}"`, written
  with `update({ "e.<key>": segment })`. Writing the same key twice overwrites,
  so retries and journal replays are idempotent. Two devices writing different
  keys to one doc do not conflict.
- Deletions: `update({ "e.<key>": deleteField(), "x.<key>": true })`. The
  tombstone map `x` stops a journal replay from re-adding a deleted segment.
- Size: about 200 bytes per segment. Roll over to `{YYYY-MM}-2` when the doc
  passes 700 KB (about 3,500 segments). Readers load every doc with the prefix.
- Indexing: add a single-field index exemption for `e` and `x` on collection
  group `plays` (new `firestore.indexes.json`, `fieldOverrides`). Without it,
  every subfield counts toward the 20,000 index entries per document limit
  and writes start failing at around 1,500 segments.
- Local journal: `plays.jsonl` on each device. Append on segment open, then a
  checkpoint every 10 s (wall, media, fx), then the close. On launch, any open
  segment without a close is closed with `end: "crash"` at its last checkpoint
  and queued for upload. Upload is the same idempotent `update`.
- Rules: existing `users/{uid}/{document=**}` rule covers `plays`, `meta`, and
  `recaps`. No change.

### 1.5 Merging segments into listens

Group segments by `lid`. A listen's totals are the sums of `wall` and `media`;
its start is the earliest `t`; its device is the one with the most `wall`.

- **Play**: `wall >= 30_000`, or, for tracks with `dur < 60_000`,
  `media >= 0.5 * dur`. A listen whose segments are each below the threshold
  but whose sum passes it counts once.
- **Skip**: the listen ended with `next` (user action) and `wall < 30_000`.
- **Finished**: the last segment ended with `done`.
- **Minutes** (everywhere in Stats and Rewind): sum of `wall` over listens that
  count as plays, divided by 60,000. Labelled "minutes listened".

### 1.6 Effects telemetry

`fx` lists the distinct effect settings used during the segment, with the
wall time spent at each: `s` speed ×1000, `p` pitch cents, `b` bass dB ×10,
`r` reverb %, `ms` wall ms. Settings that differ only by slider jitter
(speed ±0.01, pitch ±10 cents, bass ±0.5 dB, reverb ±2 %) merge. Cap 8 entries;
merge the two smallest into the nearer one. Default settings are omitted, so
`wall - sum(fx.ms)` is time at normal sound.

Only effects applied in Pulsor count. A download whose title says "Slowed" is
**not** treated as a speed change. Its version tag is metadata (2.1) and is
reported separately ("14 of your songs are slowed versions").

### 1.7 Time

- `t` is UTC from `ServerClock` (median-offset NTP twin on both platforms).
  Offline, `ServerClock` keeps its last offset; `tq` marks whether it synced
  this session.
- **Hour-of-day and weekday stats** use each segment's own `tz`, so a listen at
  11 PM local time is 11 PM wherever the user was.
- **Month and year buckets** use one **recap time zone** (setting, default:
  device time zone at first launch). A reader for month M loads the UTC docs
  for M-1, M, and M+1 and filters by recap-zone month, so plays near midnight
  on the 1st land in the right month.

### 1.8 Privacy controls

Settings doc `users/{uid}/meta/settings`:

- `history`: on/off. Off stops all logging on every device (checked before each
  segment opens). Existing data stays until deleted.
- `fx`: on/off. Off logs listens without the `fx` field.
- `recapTz`: IANA name.
- **Delete history**: deletes all `plays` and `recaps` docs and the local journals.
- **Remove a play**: from Song Stats, list the song's listens and delete one
  (deletes its segments with tombstones).
- **Export**: JSON file of all segments, song metadata, and settings.

---

## Part 2: Song metadata

### 2.1 Canonical songs and artists

`users/{uid}/meta/songs` (map keyed by song key, split by first character of
the key if it passes 700 KB):

```
{ title, artists: [canonicalArtistId], feat: [..], ver: "Slowed + Reverb" | null,
  src: "parse" | "ytm" | "lrclib" | "user", conf: "high" | "med" | "low" }
```

`users/{uid}/meta/artists`: `{ id: { name, aliases: [..] } }`. Aliases fold
"DJ HOLANDA", "Dj Holanda" and "dj holanda" into one artist.

Stats always join plays to metadata **when computed**, so a correction fixes
every past month too (except frozen recaps, 3.4).

### 2.2 Resolver

Order, highest first: user edit > yt-dlp `artists`/`track` (YouTube Music) >
title parse > LRCLIB. LRCLIB never overrides a parse on its own; it only raises
confidence when it agrees.

Title parse: NFKC, strip noise brackets ("Official Video", "Lyrics", "4K"),
extract `feat.` and version tags, split on the dash. Order (Artist - Title vs
Title - Artist) uses library self-consistency: a side that matches a known
artist elsewhere in the library is the artist.

Confidence:
- **high**: user-edited, or two sources agree.
- **med**: YouTube Music metadata alone.
- **low**: title parse alone, or sources disagree.

Measured on the 166-song library: 76 % correct from titles, 84 % with yt-dlp,
87 % with LRCLIB agreement.

### 2.3 Review before ranking

Before Stats shows a month and before a Rewind plays, if any top-20 song or
any song behind a top-5 artist is `low`, show **Check artists**: the flagged
songs with the guessed artist, a one-tap swap, and Edit. Skippable. Edits apply
to "other songs from the same uploader" when the user turns that on.

Source (YouTube, Spotify, Files) stays visible in Song Info and as a library
filter; it is removed only from the list rows.

---

## Part 3: Stats and Rewind

### 3.1 Stats tab

Fourth tab. Opens on the current month in the recap time zone. Sections:
minutes listened (vs last month), top songs, top artists, listening by hour,
Sound, Effects. Tapping a song opens Song Stats (plays, minutes, rank, skips,
plays per day, effects used, first played, remove a play).

### 3.2 Ranking

Songs: plays, then minutes, then earliest first play. Artists: minutes, then
plays, then name. A song with several artists credits each one in full.

### 3.3 Sound Persona and effect claims

- Persona: named from duration-weighted in-app effects, e.g. "Slowed + Reverb"
  when average speed < 0.95× and reverb > 15 % for more than half the minutes.
  Needs 60 minutes listened in the period with `fx` logging on; otherwise the
  Sound card and screen show "Not enough listening with effects yet."
- "Never at normal speed": songs with 5+ plays where every play spent at least
  95 % of its wall time at a non-default speed.
- "Never changed": 5+ plays with no `fx` at all.

### 3.4 Rewind

Story player: tap right for next, left for back, hold to pause, 6 s per card.

Monthly: cards 1 to 7 and 9. Yearly: adds card 8. Each card has its own
minimum and is dropped (not shown empty) below it:

| Card | Minimum |
|---|---|
| Whole monthly Rewind | 60 min, 20 plays, 5 different days |
| Whole yearly Rewind | 3 months that meet the monthly minimum |
| 3 Top song | 3 plays of the top song |
| 4 Top artists | 3 artists with 3+ plays each |
| 5 Listening clock | 30 plays |
| 6 Your sound | 60 min with effects logging on |
| 7 Effects | at least one qualifying song (3.3) |
| 8 Your year | shows only months with data |

Below the whole-Rewind minimum, the Stats tab shows a "Not enough yet" card with
progress toward each part of the minimum.

**Snapshots**: a recap is frozen to `users/{uid}/recaps/{YYYY-MM}` or
`{YYYY}` the first time it is opened at least 3 days after the period ends (late
syncs land first). Later metadata fixes don't change it. "Update with
corrections" recomputes on request.

**Share card**: preview before sharing; the user can hide songs from it. Buttons:
Share, Save image, Make playlist (the top 25 songs as a new playlist), Watch
again.

New in Rewind cards 1 and 2: unique songs and artists, days listened, longest
daily streak.

---

## Part 4: UI cleanup (existing screens)

Rationale: the app-wide audit of 2026-12-02. Colour roles after this change:
red = play button, progress, current item, and selected tab; destructive red only
inside confirmation and swipe actions.

| Screen | Change |
|---|---|
| All | Remove the two red radial glows in `AppBackground`. Unselected tab labels from 32 % to 55 % opacity. Remove `ember`/`mint` aliases. |
| All | Section eyebrows (red tick + uppercase) only where a screen has 3+ sections. |
| Downloads | Plain rows with inset dividers instead of a card per row. Rows show title, artist, version tag, duration, and a quiet `⋯` button (Add to playlist, Song info, Delete). Swipe gives Playlist and Delete. "Select" in the toolbar enables multi-select. Source chip removed from rows. |
| Downloads | Large title, inline download progress row, plain toolbar icons. |
| Mini player | Second line is the artist, sentence case. Paused on another device: "Paused. Tap to play here." |
| Now Playing | The five round top-bar buttons become one labelled row under the transport (Repeat, Effects, Lyrics, Add, Crop). All five stay first-class, as today. Effects shows its value ("0.85×") in red when on. |
| Now Playing | Background: a flat tint sampled from the artwork, darkened until bone text reaches 7:1. No live blur. Artist under the title. "Cropped" as an outline tag. |
| Queue | Header line "Playing from your queue, 6 songs left". The last 2 played songs show dimmed above Now playing, with "Show all 8". Reorder handles. Clear as a text button. |
| Playlists | 2×2 cover collage. Length as "1 hr 18 min". |
| Song Info | Source row (YouTube, Spotify, Files) and the resolver's confidence. Fewer eyebrows. |
| Desktop | Sidebar + library table + now-playing panel. Search field and a separate "Download link" button. `⋯` visible on every row; Play and Queue appear on hover **and** keyboard focus. Sync status as a labelled line. |
| Copy | No em dashes or middle dots in UI strings. Replace emoji in Swift comments and `print` with `os.Logger` categories. |

Rejected review suggestions, with reasons:
- One Firestore doc per play: 12× the reads for a year view, and the month
  map is idempotent once keyed (1.4).
- Moving Lyrics/Crop into a `⋯` menu: the current design keeps every option
  first-class on purpose (`ContentView.swift`, top bar comment).

---

## Part 5: Build order

1. `listenId` in playback state, segment journal, and Firestore writes (both platforms).
   Test: handoff mid-song gives one play; crash replay gives no duplicate.
2. Metadata resolver and `meta/songs`, `meta/artists`; Song Info source and edit.
3. Stats tab, Song Stats, Sound, Effects, settings and privacy.
4. Rewind player, cards, minimums, snapshots, share card.
5. UI cleanup (Part 4), screen by screen.

## Open questions

- Should "minutes" on the share card say "minutes listened" in full?
- Recap time zone: ask once during Stats onboarding, or only in Settings?
