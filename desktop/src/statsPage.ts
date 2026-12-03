// Desktop Stats glue: loads plays from Firestore (plus this device's unsent
// segments), feeds StatsView, and owns the Listening history and Check
// artists dialogs. Spec §2.8, §1.6, §4.2.
import { Firestore, doc, getDoc, getDocFromServer, getDocs, getDocsFromServer, setDoc, deleteDoc, collection, runTransaction } from "firebase/firestore";
import { StatsView, StatsSource } from "./statsView";
import { mergeListens, segmentsFromDocs, monthsToLoad, previousPeriod, Listen, Period, SongInfo,
  monthPeriod, computeStats } from "./statsEngine";
import { Segment, segId, playsDocId, monthKey, byteEstimate } from "./playLog";
import type { PlayHistory } from "./playHistory";
import type { SongStore } from "./songStore";
import { serverClock } from "./serverClock";

export interface StatsDeps {
  db: Firestore;
  history: PlayHistory;
  songStore: SongStore;
  library: () => { id: string; name: string; yt?: string }[];
  editSong: (yt: string) => void;
  /** Screenshot stage: a fixed set of plays docs instead of Firestore. */
  sampleDocs?: { e?: Record<string, Segment>; x?: Record<string, boolean> }[];
  sampleSongs?: Record<string, SongInfo>;
  now?: () => number;
  zone?: string;
}

const esc = (s: string) => s.replace(/[&<>"']/g, c => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" }[c]!));

export class StatsPage {
  readonly view: StatsView;
  private cacheUid = "";
  private cache = new Map<string, { e?: Record<string, Segment>; x?: Record<string, boolean> }[]>();

  constructor(root: HTMLElement, private d: StatsDeps) {
    const src: StatsSource = {
      zone: () => this.zone(),
      listens: p => this.listens(p),
      song: k => this.song(k),
      songs: () => this.songs(),
      merges: () => ({}),
      fxLog: () => d.history.settings.fxLog,
      now: () => d.now?.() ?? serverClock.nowMs,
      onHistory: () => void this.historyDialog(),
      onCheckArtists: ks => this.checkArtists(ks),
      onMonthShown: (month, ks) => this.gate(month, ks),
    };
    this.view = new StatsView(root, src);
  }

  zone() { return this.d.zone ?? this.d.history.settings.recapTz ?? Intl.DateTimeFormat().resolvedOptions().timeZone; }

  private async monthDocs(month: string) {
    if (this.d.sampleDocs) return this.d.sampleDocs.filter(x => (x as { id?: string }).id?.startsWith(month));
    const uid = this.d.history.account;
    // Cached docs belong to the home they were read from.
    if (uid !== this.cacheUid) { this.cache.clear(); this.cacheUid = uid; }
    if (!uid) return [];
    // The current month keeps changing (uploads land here): never cache it.
    const live = month === monthKey(this.d.now?.() ?? serverClock.nowMs);
    const hit = live ? undefined : this.cache.get(month);
    if (hit) return hit;
    const out = [];
    for (let part = 0; part < 20; part++) {
      const snap = await getDoc(doc(this.d.db, "users", uid, "plays", playsDocId(month, part)));
      if (!snap.exists()) break;
      out.push(snap.data() as { e?: Record<string, Segment>; x?: Record<string, boolean> });
    }
    // Switched homes while reading: this belongs to the old one.
    if (this.d.history.account !== uid) return [];
    if (!live) this.cache.set(month, out);
    return out;
  }

  async listens(p: Period): Promise<Listen[]> {
    const months = [...new Set([...monthsToLoad(previousPeriod(p)), ...monthsToLoad(p)])];
    const home = this.d.history.account;
    const before = this.d.history.pendingSegments();
    const docs = (await Promise.all(months.map(m => this.monthDocs(m).catch(() => [])))).flat();
    if (this.d.history.account !== home) return [];
    return mergeListens(this.live([...segmentsFromDocs(docs), ...this.pending(before, docs)]));
  }

  /** Pending plays sampled before the reads plus those pending now: one that
   *  uploads mid-read is in neither the docs read nor the final queue.
   *  (mergeListens keeps the first copy of an id, the stored one.) Minus any
   *  the docs tombstone (removed while it uploaded). */
  private pending(before: Segment[], docs: { x?: Record<string, boolean> }[]): Segment[] {
    const dead = new Set(docs.flatMap(d => Object.keys(d.x ?? {})));
    return [...before, ...this.d.history.pendingSegments()].filter(s => !dead.has(segId(s)));
  }

  /** Drops segments from before the last "Delete history" (a device that had
   *  not seen it yet may have uploaded them after the delete). */
  private live(segs: Segment[]): Segment[] {
    const cut = this.d.history.settings.clearedAt;
    return cut > 0 ? segs.filter(s => s.t >= cut) : segs;
  }

  /** Every play on record (history count, export): one collection read. */
  private async allListens(): Promise<Listen[]> { return mergeListens((await this.allSegments()).segs); }

  /** Every segment on record: one collection read. `complete` only when the
   *  server answered (an offline read may be partial: fine to count, not to
   *  export). */
  private async allSegments(): Promise<{ segs: Segment[]; complete: boolean }> {
    let docs = this.d.sampleDocs ?? [];
    let complete = true;
    const uid = this.d.history.account;
    const before = this.d.history.pendingSegments();
    if (!this.d.sampleDocs && uid) {
      const col = collection(this.d.db, "users", uid, "plays");
      type D = { e?: Record<string, Segment>; x?: Record<string, boolean> };
      try { docs = (await getDocsFromServer(col)).docs.map(x => x.data() as D); }
      catch {
        complete = false;
        try { docs = (await getDocs(col)).docs.map(x => x.data() as D); } catch { docs = []; }
      }
      // Switched homes while reading (read or not): nothing from either.
      if (this.d.history.account !== uid) return { segs: [], complete: false };
    }
    // By id, stored copy first (export writes segments, not listens).
    const seen = new Set<string>();
    const segs = [...segmentsFromDocs(docs), ...this.pending(before, docs)]
      .filter(s => { const id = segId(s); if (seen.has(id)) return false; seen.add(id); return true; });
    return { segs: this.live(segs), complete };
  }

  refresh() { this.cache.clear(); void this.view.render(); }

  songs(): Record<string, SongInfo> {
    if (this.d.sampleSongs) return this.d.sampleSongs;
    const out: Record<string, SongInfo> = {};
    for (const t of this.d.library()) {
      const k = t.yt ?? `u:${t.id.toLowerCase()}`;
      const s = t.yt ? this.d.songStore.get(t.yt) : undefined;
      out[k] = s && s.score >= 70 ? { title: s.title, artists: s.artists, version: s.version }
        : { title: t.name, artists: s?.src === "user" ? s.artists : [], version: s?.version ?? null };
    }
    return out;
  }

  song(k: string) {
    const info = this.songs()[k];
    const s = k.startsWith("u:") ? undefined : this.d.songStore.get(k);
    const yt = k.startsWith("u:") ? undefined : k;
    return { title: info?.title ?? "Unknown song", artist: info?.artists.join(", ") ?? "", info,
             score: this.d.sampleSongs ? 90 : s?.score ?? 0, yt,
             // Has a guess to check (one waiting for its lookup has none yet).
             guessed: !!this.d.sampleSongs || !!s };
  }

  // ── Listening history dialog (spec §2.8) ────────────────────────────────

  async historyDialog() {
    const h = this.d.history;
    const uid = h.account;
    const zone = this.zone();
    const now = this.d.now?.() ?? serverClock.nowMs;
    const { segs: segments, complete } = await this.allSegments();
    const listens = mergeListens(segments);
    const yearStats = computeStats({ listens, period: { start: 0, end: now + 1, zone, year: false, label: "all" },
      songs: this.songs() });
    const since = listens.length
      ? new Date(Math.min(...listens.map(l => l.t))).toLocaleDateString("en-US", { month: "long", year: "numeric" }) : "";
    const ov = document.createElement("div");
    ov.className = "modal-overlay";
    ov.innerHTML = `<div class="modal-card st-hist"><h4>Listening history</h4>
      <label class="st-toggle"><input type="checkbox" class="h-on" ${h.settings.history ? "checked" : ""}> Keep listening history</label>
      <label class="st-toggle"><input type="checkbox" class="h-fx" ${h.settings.fxLog ? "checked" : ""}> Log effects (speed, pitch, bass, reverb)</label>
      <label class="modal-label">Recap time zone<input class="modal-input h-tz" type="text" value="${esc(zone)}"></label>
      <p class="modal-note">${yearStats.plays ? `${yearStats.plays.toLocaleString("en-US")} plays since ${since}.` : "No plays yet."}</p>
      <div class="modal-actions"><button class="link h-export" ${complete ? "" : `disabled title="A backup must hold everything: connect to export."`}>${complete ? "Export" : "Export needs a connection"}</button>
        <button class="link h-delete st-danger">Delete history</button>
        <button class="pill modal-ok">Done</button></div></div>`;
    document.body.appendChild(ov);
    const q = <T extends HTMLElement>(c: string) => ov.querySelector("." + c) as T;
    const save = async () => {
      const tz = q<HTMLInputElement>("h-tz").value.trim();
      let validTz: string | null = null;
      try { if (tz) { Intl.DateTimeFormat("en-US", { timeZone: tz }); validTz = tz; } } catch { /* keep old */ }
      h.applyLocal({ history: q<HTMLInputElement>("h-on").checked, fxLog: q<HTMLInputElement>("h-fx").checked,
        ...(validTz ? { recapTz: validTz } : {}) });
      if (!uid) return;
      await setDoc(doc(this.d.db, "users", uid, "meta", "settings"), {
        history: q<HTMLInputElement>("h-on").checked, fxLog: q<HTMLInputElement>("h-fx").checked,
        ...(validTz ? { recapTz: validTz } : {}),
      }, { merge: true });
    };
    q<HTMLButtonElement>("modal-ok").onclick = () => { void save().then(() => this.refresh()); ov.remove(); };
    ov.onmousedown = e => { if (e.target === ov) ov.remove(); };
    q<HTMLButtonElement>("h-export").onclick = () => {
      if (!complete) return;
      const blob = new Blob([JSON.stringify({ segments: [...segments].sort((a, b) => a.t - b.t), songs: this.songs(), settings: h.settings }, null, 1)],
        { type: "application/json" });
      const a = document.createElement("a");
      a.href = URL.createObjectURL(blob); a.download = "pulsor-listening-history.json"; a.click();
    };
    q<HTMLButtonElement>("h-delete").onclick = () => {
      const card = ov.querySelector(".modal-card")!;
      card.innerHTML = `<h4>Delete all listening history?</h4><p class="modal-note">This removes every play on every
        device, and your recaps. It cannot be undone.</p><div class="modal-actions">
        <button class="link h-cancel">Cancel</button><button class="pill st-danger h-confirm">Delete history</button></div>`;
      (card.querySelector(".h-cancel") as HTMLButtonElement).onclick = () => ov.remove();
      (card.querySelector(".h-confirm") as HTMLButtonElement).onclick = async () => {
        if (!uid) { ov.remove(); h.clearLocal(); this.refresh(); return; }
        // Online only: a delete queued offline would land later and erase
        // plays other devices made meanwhile.
        const failed = () => {
          card.innerHTML = `<h4>Delete history didn't finish</h4><p class="modal-note">Check your connection and try
            again.</p><div class="modal-actions"><button class="pill h-cancel">OK</button></div>`;
          (card.querySelector(".h-cancel") as HTMLButtonElement).onclick = () => ov.remove();
        };
        const settingsRef = doc(this.d.db, "users", uid, "meta", "settings");
        // Online only (a write made offline would only wait), and the cut goes
        // to the server before anything is read or pruned: it makes every
        // device drop older plays, and a doc created after it is read below.
        // In a transaction so the cut only moves forward (an overlapping,
        // older delete can't lower it).
        let cut: number;
        try {
          await getDocFromServer(settingsRef);
          const now = serverClock.nowMs;
          cut = await runTransaction(this.d.db, async tx => {
            const c = Math.max(Number((await tx.get(settingsRef)).data()?.historyClearedAt ?? 0), now);
            tx.set(settingsRef, { historyClearedAt: c }, { merge: true });
            return c;
          });
        } catch { failed(); return; }
        if (h.account !== uid) { failed(); return; }   // bound to the home it started in
        h.applyLocal({ clearedAt: cut });
        h.clearLocal(cut);
        let snaps;
        try {
          snaps = await Promise.all(["plays", "recaps"].map(c => getDocsFromServer(collection(this.d.db, "users", uid, c))));
        } catch { failed(); return; }
        const [plays, recaps] = snaps;
        let ok = (await Promise.allSettled(recaps.docs.map(x => deleteDoc(x.ref)))).every(r => r.status === "fulfilled");
        // Per doc, in a transaction: drop only segments from before the cut.
        // A plain delete could land late and erase plays another device made
        // after it; a transaction never runs offline and re-reads on a race.
        for (const p of plays.docs) {
          await runTransaction(this.d.db, async tx => {
            const snap = await tx.get(p.ref);
            if (!snap.exists()) return;
            const data = snap.data() as { e?: Record<string, Segment>; x?: Record<string, boolean> };
            const keep = Object.fromEntries(Object.entries(data.e ?? {}).filter(([, s]) => s.t >= cut));
            const ids = Object.keys(keep);
            // An emptied doc stays ({e: {}, n: 0, b: 0}): readers walk parts
            // 0, 1, 2… and stop at the first missing one.
            tx.set(p.ref, { e: keep, n: ids.length, b: ids.reduce((b, id) => b + byteEstimate(id, keep[id]), 0),
              ...(data.x ? { x: data.x } : {}) });
          }).catch(e => { ok = false; console.log("[history] prune failed", e); });
        }
        if (!ok) { failed(); this.refresh(); return; }
        ov.remove();
        this.refresh();
      };
    };
  }

  // ── Check artists (spec §1.6) ───────────────────────────────────────────

  /** Before the month view, when a top song's title and artist are only a
   *  guess: Check artists, at most once per month per day. Sample data (the
   *  screenshot stage) never gates. */
  private gate(month: string, keys: string[]) {
    if (this.d.sampleDocs || !keys.some(k => !k.startsWith("u:"))) return;
    if (document.querySelector(".st-check-card")) return;
    const KEY = "pulsor.checkArtists.shown";
    const today = new Date().toLocaleDateString("en-CA");
    let shown: Record<string, string> = {};
    try { shown = JSON.parse(localStorage.getItem(KEY) ?? "{}"); } catch { /* reset */ }
    if (shown[month] === today) return;
    shown[month] = today;
    localStorage.setItem(KEY, JSON.stringify(shown));
    this.checkArtists(keys, true);
  }

  checkArtists(keys: string[], gate = false) {
    const ov = document.createElement("div");
    ov.className = "modal-overlay";
    const rows = keys.filter(k => !k.startsWith("u:")).map(k => {
      // The guess itself, even below the display threshold: it is what the
      // user is asked to confirm.
      const g = this.d.sampleSongs ? undefined : this.d.songStore.get(k);
      const s = g ? { title: g.title, artist: g.artists.join(", ") } : this.song(k);
      return `<tr data-k="${esc(k)}"><td><div class="st-t">${esc(s.title)}</div>
        <div class="st-a">${esc(s.artist || "No artist")}</div></td>
        <td class="st-acts"><button class="link c-swap">Swap</button><button class="link c-edit">Edit</button>
        <button class="link c-ok">Looks right</button></td></tr>`;
    }).join("");
    ov.innerHTML = `<div class="modal-card st-check-card"><h4>Check artists</h4>
      <p class="modal-note">${keys.length ? "These songs are in your top list, but the title and artist are a guess." : "No guesses to review."}</p>
      <table class="st-table">${rows}</table>
      <div class="modal-actions">${gate ? `<button class="ghost-btn modal-skip">Skip for now</button>` : ""}<button class="pill modal-ok">${gate ? "Continue" : "Done"}</button></div></div>`;
    document.body.appendChild(ov);
    const done = () => { ov.remove(); this.refresh(); };
    (ov.querySelector(".modal-ok") as HTMLButtonElement).onclick = done;
    const skip = ov.querySelector<HTMLButtonElement>(".modal-skip");
    if (skip) skip.onclick = done;
    ov.querySelectorAll<HTMLTableRowElement>("tr[data-k]").forEach(tr => {
      const k = tr.dataset.k!;
      const s = this.d.songStore.get(k);
      (tr.querySelector(".c-swap") as HTMLButtonElement).onclick = () => {
        if (s) this.d.songStore.setUser(k, { title: s.artists.join(", ") || s.title, artists: s.artists.length ? [s.title] : [] });
        tr.remove();
      };
      (tr.querySelector(".c-ok") as HTMLButtonElement).onclick = () => {
        if (s) this.d.songStore.setUser(k, { title: s.title, artists: s.artists });
        tr.remove();
      };
      (tr.querySelector(".c-edit") as HTMLButtonElement).onclick = () => { ov.remove(); this.d.editSong(k); };
    });
  }
}

export { monthPeriod };
