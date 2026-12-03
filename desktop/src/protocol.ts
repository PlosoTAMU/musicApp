// Wire-format twin of musicApp/Sync/SyncModels.swift.
// FIELD NAMES ARE THE CONTRACT — any change here must land in Swift too.

export interface TrackRef {
  id: string;        // UUID string (uppercase from iOS; compare case-insensitively)
  name: string;
  folder: string;
  yt?: string;       // YouTube videoId — strongest cross-device key
}

export interface PlaybackState {
  track?: TrackRef;
  playing: boolean;
  pos: number;       // media position ms at the anchor instant
  anchor: number;    // ServerClock ms when pos was true
  rate: number;      // effective rate ×1000
  dur: number;       // cropped track length ms
  rev: number;       // per-epoch monotonic
  // Repeat-current-track, owned by whoever holds the audio. Published so a
  // remote's loop button shows the owner's real state instead of its own dead
  // local flag. Optional: sessions written before this field simply read false.
  loop?: boolean;
  /** Listening-history listen id of the playing track (spec §2.4). A device
   *  taking over the same track continues this listen. Optional. */
  lid?: string;
}

// Shared-secret model: the secret derives one Firebase account, so every
// device shares ONE uid. The session is a singleton doc at
// users/{uid}/sync/session — no pairing, no membership. Device-level
// ownership (who plays audio) is still epoch-fenced.
/** Bluetooth-handoff beacon: the owner's headphones just disconnected. Any
 *  device that gains an audio output within the window auto-takes-over —
 *  "switch the Bluetooth connection to switch playback". */
export interface Handoff {
  by: string;    // device that lost its route
  atMs: number;  // ServerClock ms when it happened
  /** Explicit "play on the other device" request from the owner (the banner
   *  button), as opposed to the Bluetooth beacon: a follower that can play
   *  the track claims the seat on its next snapshot, no route change needed.
   *  Optional on the wire — absent ⇒ Bluetooth semantics (sync-audit-6). */
  transfer?: boolean;
}

export interface SessionState {
  epoch: number;
  ownerDeviceID: string;   // "" = idle, nobody owns playback yet
  leaseMs: number;
  playback: PlaybackState;
  queue: TrackRef[];
  queueVersion: number;
  updatedBy: string;
  handoff?: Handoff;
}

/** Doc shape under users/{uid}/library — written by LibraryReplicator.swift.
 *  LINK-SYNC model: `yt` is the source of truth; each device downloads its
 *  own audio via yt-dlp. `path` only exists on legacy docs from the old
 *  Storage-upload model and is no longer read. */
export interface TrackMeta {
  name: string;
  folder: string;
  yt?: string;
  ext: string;
  path?: string;
  by: string;
  // Mutable metadata (sync-completeness, 2026-07). Absent on legacy docs.
  // LWW: last metadata writer wins; metaBy breaks echo loops (a device
  // ignores changes it authored). Folder authority is DESKTOP — iOS never
  // writes `folder`, only displays it.
  cropStartMs?: number;  // crop window start ms — playback metadata, file untouched
  cropEndMs?: number;
  deleted?: boolean;     // revivable tombstone: re-mirroring the same yt revives the doc
  metaAt?: unknown;      // serverTimestamp of the last metadata write
  metaBy?: string;       // device id of the last metadata writer
  deletedBy?: string;    // device id that wrote the tombstone
  /** Guessed or user-edited title/artists (songMeta.ts SongWire). Absent on
   *  docs written before the song guesser. */
  song?: unknown;
}

export const LEASE_TTL_MS = 45_000;
export const HANDOFF_WINDOW_MS = 60_000;

/** True when another device's headphones dropped recently enough that an
 *  audio-output gain HERE should auto-continue playback. */
export const handoffActive = (s: SessionState, nowMs: number): boolean =>
  !!s.handoff && !sameId(s.handoff.by, DEVICE_ID) &&
  nowMs - s.handoff.atMs < HANDOFF_WINDOW_MS;

/** Another device asked for playback to move off it. A follower that can
 *  resolve the track takes over immediately (engine.maybeAcceptTransfer).
 *  Twin of SessionState.transferPending(nowMs:). */
export const transferPending = (s: SessionState, nowMs: number): boolean =>
  handoffActive(s, nowMs) && s.handoff!.transfer === true;

/** THIS device posted a transfer nobody has claimed yet (the claiming
 *  takeover deletes `handoff`). Twin of SessionState.outgoingTransfer(nowMs:). */
export const outgoingTransfer = (s: SessionState | undefined, nowMs: number): boolean =>
  !!s?.handoff && s.handoff.transfer === true && sameId(s.handoff.by, DEVICE_ID)
  && nowMs - s.handoff.atMs < HANDOFF_WINDOW_MS;

/** The length to draw for a mirrored track: the owner's `dur`, or — when
 *  that is 0 — the last non-zero length seen for the SAME track. The owner
 *  publishes the instant it swaps src, before the element knows its length,
 *  and republishes once it does; a follower can see the first frame alone
 *  for a beat (sync-audit-6, task 4). Twin of PlaybackSyncEngine.mirrorDurationMs. */
export const knownDurationMs = (
  pb: PlaybackState | undefined, known: Map<string, number>,
): number => {
  if (!pb) return 0;
  if (pb.dur > 0) return pb.dur;
  if (!pb.track) return 0;
  for (const [id, dur] of known) if (sameId(id, pb.track.id)) return dur;
  return 0;
};

/** The ONE way both apps compare track names when no YouTube id can settle
 *  it: letters and digits only, lowercased, everything else dropped. Anything
 *  narrower broke in practice — desktop writes Windows-illegal chars as "_",
 *  iOS's neutralizeName turns "_" into a space and deletes * ~ ` #, and
 *  yt-dlp titles carry all of those. A mismatch here is a re-download (the
 *  down-sync's last rung is this comparison). Verbatim twin of Swift
 *  SyncNames.key — pinned by tests/audit6-sync.test.ts. */
export const nameKey = (s: string): string =>
  s.toLowerCase().replace(/[^\p{L}\p{N}]/gu, "");

/** Same extrapolation as PlaybackState.positionMs(atServerMs:) in Swift.
 *  Clamped to track length — a dead owner stops publishing, and unbounded
 *  extrapolation shows 7:41 of a 3:05 song. */
export const positionAt = (pb: PlaybackState, serverNowMs: number): number => {
  if (!pb.playing) return pb.pos;
  const raw = pb.pos + (Math.max(0, serverNowMs - pb.anchor) * pb.rate) / 1000;
  return pb.dur > 0 ? Math.min(raw, pb.dur) : raw;
};

export const leaseExpired = (s: SessionState, serverNowMs: number): boolean =>
  serverNowMs > s.leaseMs + LEASE_TTL_MS;

// > the 20s lease-renewal cadence (renewLease in coordinator.ts) + margin,
// well under LEASE_TTL_MS — a fresh owner should never renew this late.
export const SUSPECT_DEAD_MS = 25_000;

/** Softer, client-only-display signal that a remote owner has probably died —
 *  fires well before the hard LEASE_TTL_MS expiry that still gates the actual
 *  server-side ownership clear (F3) and command routing (hasLiveRemoteOwner).
 *  Never used for fencing or to justify auto-taking-over playback — only to
 *  warn the UI sooner instead of leaving transport controls looking broken
 *  for up to 45s with zero feedback. */
export const ownerSuspectDead = (s: SessionState, serverNowMs: number): boolean =>
  serverNowMs > s.leaseMs + SUSPECT_DEAD_MS;

/** A device other than us holds the seat AND is still heartbeating, so a
 *  command sent now will actually be executed. Twin of
 *  PlaybackSyncEngine.hasLiveRemoteOwner. Everything that hands work to the
 *  owner — transport commands, "the owner will start this track" — must gate
 *  on this, not on "is there an ownerDeviceID". */
export const liveRemoteOwner = (
  s: SessionState | undefined, serverNowMs: number,
): boolean =>
  !!s && !!s.ownerDeviceID && !sameId(s.ownerDeviceID, DEVICE_ID)
  && !leaseExpired(s, serverNowMs);

/** Nothing is playing anywhere in the session — no owner, the owner published
 *  an empty playback (queue drained / stopped), or the owner is DEAD (lease
 *  expired). Queue-adds while idle start playback instead of parking (twin of
 *  iOS addToQueue / queuePlaylist's currentTrack == nil branch).
 *
 *  The lease term matters: without it, an owner that died mid-track left the
 *  session permanently "busy", so adding a song to the queue on this device
 *  parked it behind a track nobody would ever finish (sync-audit-4 B2). iOS's
 *  sessionHasRemotePlayback already required a LIVE owner; this is the twin. */
export const sessionIdle = (
  s: SessionState | undefined, serverNowMs: number,
): boolean =>
  !s || !s.ownerDeviceID || !s.playback.track
  || (!sameId(s.ownerDeviceID, DEVICE_ID) && leaseExpired(s, serverNowMs));

// Queue ops are CLIENT-LOCAL intents (rebased against the live queue inside a
// transaction, never serialized) — extending this union does not touch the
// wire contract. append/injectFront twin queuePlaylist/injectAtFrontOfQueue.
export type QueueOp =
  | { kind: "insert"; ref: TrackRef; afterId: string | null }
  | { kind: "remove"; id: string }
  | { kind: "move"; id: string; afterId: string | null }
  | { kind: "consumeHead"; expected: string }
  // consumeHead over a RUN: the track the owner just started, preceded by any
  // leading entries it couldn't resolve. Those are invisible to the local
  // player, so without consuming them the ghost stays pinned at the head and
  // every later advance's CAS misses (sync-audit-4 B5). Same CAS discipline —
  // all-or-nothing against the live head.
  | { kind: "consumeHeadRun"; expected: string[] }
  | { kind: "replaceAll"; queue: TrackRef[] }
  | { kind: "append"; refs: TrackRef[] }
  | { kind: "injectFront"; refs: TrackRef[]; removeIds: string[] }
  // Multi-select delete, rebased per id — twin of iOS removeFromQueue(at:).
  | { kind: "removeMany"; ids: string[] };

export const sameId = (a: string, b: string) =>
  a.toLowerCase() === b.toLowerCase();

// Stable per-install device id (twin of SyncDevice.id).
export const DEVICE_ID: string = (() => {
  const KEY = "sync.device.id";
  let v = localStorage.getItem(KEY);
  if (!v) {
    v = crypto.randomUUID().toUpperCase();
    localStorage.setItem(KEY, v);
  }
  return v;
})();

export const FENCED = new Error("fenced");
export const QUEUE_STALE = new Error("queueStale");
/** A fenced write failed because the seat was CLEARED (owner "" at our own
 *  epoch) rather than TAKEN (epoch bumped). A peer ran the expired-lease clear
 *  while we were unreachable; nobody else owns the audio, so an owner that is
 *  still playing may reclaim instead of yielding (sync-audit-5 S3). */
export const SEAT_CLEARED = new Error("seatCleared");
/** takeOver({ onlyIfIdle }) refused: another device holds the seat. */
export const SEAT_TAKEN = new Error("seatTaken");

/** The playback record a peer writes when it clears a dead owner's seat, or
 *  an owner writes when it releases the seat voluntarily: paused, frozen where
 *  the audio was last known to be. Freezing at `leaseMs` (last heartbeat)
 *  errs early by ≤ one renewal period; leaving `playing: true` with a dead
 *  anchor extrapolated to the END of the track, so the next "Play Here"
 *  started at the last second and skipped the song (sync-audit-5 S2). */
export const frozenPlayback = (
  pb: PlaybackState, leaseMs: number, nowMs: number,
): PlaybackState => ({
  ...pb,
  playing: false,
  pos: positionAt(pb, leaseMs),
  anchor: nowMs,
});

/** True when a fresh snapshot shows OUR epoch with an EMPTY seat — the
 *  expired-lease clear ran against us (a takeover would have bumped the
 *  epoch). Strictly "empty": a same-epoch doc naming a DIFFERENT device can't
 *  be produced by any writer today, and if it ever were, "cleared" (keep
 *  playing, reclaim) would be the wrong reading — the epoch gate demotes
 *  instead. Pure so the coordinator gate is pinned by tests. */
export const seatClearedUnderOwner = (s: SessionState, myEpoch: number): boolean =>
  s.epoch === myEpoch && !s.ownerDeviceID;
