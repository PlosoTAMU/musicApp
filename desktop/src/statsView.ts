// Desktop Stats page (spec §4.2): month view over the StatsEngine, Song
// Stats, the listening-history dialog and Check artists. Pure DOM; data comes
// in through StatsSource so the screenshot stage can feed the sample file.
import { PeriodStats, Listen, Period, monthPeriod, computeStats, localParts, SongInfo } from "./statsEngine";

export interface StatsSource {
  zone(): string;
  /** Listens for the period and the one before it. */
  listens(p: Period): Promise<Listen[]>;
  song(k: string): { title: string; artist: string; info: SongInfo | undefined; score: number; yt?: string; guessed?: boolean };
  songs(): Record<string, SongInfo>;
  merges(): Record<string, string>;
  fxLog(): boolean;
  now(): number;
  onHistory(): void;
  onCheckArtists(flagged: string[]): void;
  /** After a month renders: the page may open Check artists as a gate. */
  onMonthShown?(month: string, flagged: string[]): void;
}

const MONTHS = ["January", "February", "March", "April", "May", "June", "July", "August", "September",
  "October", "November", "December"];
const esc = (s: string) => s.replace(/[&<>"']/g, c => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" }[c]!));
const fmtMin = (ms: number) => Math.floor(ms / 60_000).toLocaleString("en-US");
const PERSONA_TEXT: Record<string, string> = {
  "Slowed + Reverb": "Most of your listening was slowed down with reverb.",
  "Slowed": "Most of your listening was slowed down.",
  "Sped Up": "Most of your listening was sped up.",
  "Bass Heavy": "Most of your listening had the bass turned up.",
  "Pitched": "Most of your listening was pitched.",
  "Mostly Untouched": "You mostly listened with effects off.",
  "Mixed": "You mixed it up.",
};

export class StatsView {
  private y: number;
  private m: number;
  private last: { stats: PeriodStats; listens: Listen[]; period: Period } | null = null;

  constructor(private root: HTMLElement, private src: StatsSource) {
    const p = localParts(src.now(), src.zone());
    this.y = p.y; this.m = p.m;
  }

  setMonth(y: number, m: number) { this.y = y; this.m = m; }

  private gen = 0;

  async render() {
    const g = ++this.gen;   // a newer render (month stepped again) supersedes this one
    const zone = this.src.zone();
    const period = monthPeriod(this.y, this.m, zone);
    const listens = await this.src.listens(period);
    if (g !== this.gen) return;
    const stats = computeStats({ listens, period, songs: this.src.songs(), merges: this.src.merges(),
      fxLog: this.src.fxLog() });
    this.last = { stats, listens, period };
    this.root.innerHTML = this.html(stats, period);
    this.wire(stats);
    if (stats.plays > 0) this.src.onMonthShown?.(`${this.y}-${String(this.m).padStart(2, "0")}`, this.flagged(stats));
  }

  private html(st: PeriodStats, period: Period): string {
    const name = MONTHS[this.m - 1];
    const prevName = MONTHS[(this.m + 10) % 12];
    const ended = this.src.now() >= period.end + 86_400_000;
    const head = `<div class="st-head">
      <button class="st-nav" data-nav="-1" title="Previous month">‹</button>
      <h2>${name} <span class="st-year">${this.y}</span></h2>
      <button class="st-nav" data-nav="1" title="Next month" ${this.src.now() < period.end ? "disabled" : ""}>›</button>
      <span class="st-spacer"></span>
      <button class="link st-check">Check artists</button>
      <button class="link st-history">Listening history…</button>
    </div>`;
    if (!st.plays && !st.skips) {
      return head + `<div class="st-empty">No listening in ${name}${this.src.now() < period.end ? " yet" : ""}.</div>`;
    }
    const e = st.eligibility;
    const banner = e.rewind && ended
      ? `<div class="st-banner"><b>Your ${name} Rewind</b> is ready on your phone.</div>`
      : !e.rewind ? this.notEnough(st) : "";
    const delta = st.minutesDelta === null ? ""
      : `<div class="st-delta ${st.minutesDelta >= 0 ? "up" : "down"}">${st.minutesDelta >= 0 ? "+" : ""}${st.minutesDelta}% from ${prevName}</div>`;
    const minutes = `<div class="st-card st-minutes">
      <div class="eyebrow">Minutes</div>
      <div class="st-big">${st.minutes.toLocaleString("en-US")}</div>
      <div class="st-cap">minutes listened</div>${delta}
      <div class="st-cap">${st.plays} plays on ${st.daysListened} ${st.daysListened === 1 ? "day" : "days"}. Longest streak ${st.longestStreak} ${st.longestStreak === 1 ? "day" : "days"}.</div>
    </div>`;
    const songs = `<div class="st-card"><div class="eyebrow">Top songs</div><table class="st-table">${
      st.topSongs.slice(0, 10).map(s => {
        const d = this.src.song(s.k);
        return `<tr class="st-song" data-k="${esc(s.k)}"><td class="st-rank">${s.rank}</td>
          <td class="st-art">${d.yt ? `<img src="https://i.ytimg.com/vi/${esc(d.yt)}/default.jpg" alt="">` : ""}</td>
          <td><div class="st-t">${esc(d.title)}</div><div class="st-a">${esc(d.artist)}</div></td>
          <td class="st-n">${s.plays} ${s.plays === 1 ? "play" : "plays"}</td></tr>`;
      }).join("")}</table></div>`;
    const artists = `<div class="st-card"><div class="eyebrow">Top artists</div><table class="st-table">${
      st.topArtists.length ? st.topArtists.slice(0, 10).map(a => `<tr><td class="st-rank">${a.rank}</td>
        <td><div class="st-t">${esc(a.name)}</div></td><td class="st-n">${fmtMin(a.ms)} min</td></tr>`).join("")
        : `<tr><td class="st-cap">Artists show up once songs have artist names.</td></tr>`}</table></div>`;
    const peak = st.hours.indexOf(Math.max(...st.hours));
    const hourName = (h: number) => h === 0 ? "midnight" : h === 12 ? "noon" : h < 12 ? `${h} AM` : `${h - 12} PM`;
    const clock = `<div class="st-card"><div class="eyebrow">Listening clock</div>${this.clock(st.hours)}
      <div class="st-cap">You listened most around ${hourName(peak)}.</div></div>`;
    const sound = st.sound ? `<div class="st-card"><div class="eyebrow">Your sound</div>
      <div class="st-persona">${esc(st.sound.persona)}</div>
      <div class="st-cap">${PERSONA_TEXT[st.sound.persona] ?? ""}</div>
      ${this.meter("Speed", `${(st.sound.speedX1000 / 1000).toFixed(2)}×`, (st.sound.speedX1000 - 500) / 1500)}
      ${this.meter("Reverb", `${st.sound.reverbPct}%`, st.sound.reverbPct / 100)}
      ${this.meter("Bass", `${st.sound.bassX10 > 0 ? "+" : ""}${(st.sound.bassX10 / 10).toFixed(1)} dB`, (st.sound.bassX10 + 100) / 300)}
      <div class="st-cap">Effects on for ${st.sound.effectsPct}% of your minutes.</div></div>`
      : `<div class="st-card"><div class="eyebrow">Your sound</div><div class="st-cap">${
        this.src.fxLog() ? "Shows after 60 minutes of listening." : "Effects logging is off."}</div></div>`;
    const claims: string[] = [];
    for (const k of st.fx.neverNormal.slice(0, 2)) claims.push(`You never played <b>${esc(this.src.song(k).title)}</b> at normal speed.`);
    for (const k of st.fx.neverChanged.slice(0, 1)) claims.push(`<b>${esc(this.src.song(k).title)}</b> always played as recorded.`);
    const f = st.fx.favourite;
    if (f) claims.push(`Favourite setting: ${(f.s / 1000).toFixed(2)}×${f.p ? `, ${f.p > 0 ? "+" : ""}${(f.p / 100).toFixed(1)} st` : ""}${f.r ? `, ${f.r}% reverb` : ""}${f.b ? `, ${f.b > 0 ? "+" : ""}${(f.b / 10).toFixed(1)} dB bass` : ""}, for ${fmtMin(f.ms)} minutes.`);
    if (st.slowedDownloads) claims.push(`${st.slowedDownloads} slowed ${st.slowedDownloads === 1 ? "download" : "downloads"} played.`);
    const effects = `<div class="st-card"><div class="eyebrow">Effects</div>${
      claims.length ? `<ul class="st-claims">${claims.slice(0, 4).map(c => `<li>${c}</li>`).join("")}</ul>`
      : `<div class="st-cap">Nothing to say yet.</div>`}</div>`;
    return head + banner + `<div class="st-grid">${minutes}${songs}${artists}${clock}${sound}${effects}</div>
      <div class="st-foot">Counted on this computer and your phone. A play is 30 seconds or more.</div>`;
  }

  private notEnough(st: PeriodStats) {
    const p = st.eligibility.progress;
    const bar = (label: string, v: number, max: number) => `<div class="st-prog"><span>${label}</span>
      <div class="st-track"><div class="st-fill" style="width:${Math.min(100, Math.round(v * 100 / max))}%"></div></div>
      <span class="st-pv">${Math.min(v, max)} of ${max}</span></div>`;
    return `<div class="st-banner st-notyet"><b>Not enough yet</b> for a Rewind this month.
      ${bar("Minutes", p.minutes, 60)}${bar("Plays", p.plays, 20)}${bar("Days", p.days, 5)}</div>`;
  }

  /** 24 thin bars, single series, labels at 12 AM / 6 AM / 12 PM / 6 PM. */
  private clock(hours: number[]) {
    const max = Math.max(1, ...hours);
    const label = (h: number) => h === 0 ? "12 AM" : h === 12 ? "12 PM" : h < 12 ? `${h} AM` : `${h - 12} PM`;
    return `<div class="st-clock" role="img" aria-label="Plays by hour of day">${hours.map((n, h) =>
      `<div class="st-hr" title="${label(h)}: ${n} ${n === 1 ? "play" : "plays"}"><div class="st-bar" style="height:${
        Math.max(n ? 4 : 0, Math.round(n * 100 / max))}%"></div></div>`).join("")}</div>
      <div class="st-axis"><span>12 AM</span><span>6 AM</span><span>12 PM</span><span>6 PM</span><span></span></div>`;
  }

  private meter(label: string, value: string, frac: number) {
    return `<div class="st-meter"><span>${label}</span><div class="st-track"><div class="st-fill" style="width:${
      Math.round(Math.max(0, Math.min(1, frac)) * 100)}%"></div></div><span class="st-pv">${value}</span></div>`;
  }

  private wire(st: PeriodStats) {
    this.root.querySelectorAll<HTMLButtonElement>(".st-nav").forEach(b => b.onclick = () => {
      const d = Number(b.dataset.nav);
      let m = this.m + d, y = this.y;
      if (m < 1) { m = 12; y--; } if (m > 12) { m = 1; y++; }
      this.y = y; this.m = m;
      void this.render();
    });
    const h = this.root.querySelector<HTMLButtonElement>(".st-history");
    if (h) h.onclick = () => this.src.onHistory();
    const c = this.root.querySelector<HTMLButtonElement>(".st-check");
    if (c) c.onclick = () => this.src.onCheckArtists(this.flagged(st));
    this.root.querySelectorAll<HTMLElement>(".st-song").forEach(r => r.onclick = () => this.songStats(r.dataset.k!));
  }

  /** Check artists (spec §1.6): a top-20 song, or a song by a top-5 artist,
   *  whose guess is below 70. */
  flagged(st: PeriodStats): string[] {
    const topArtists = new Set(st.topArtists.slice(0, 5).map(a => a.name));
    const out = new Set<string>();
    for (const s of st.topSongs.slice(0, 20)) {
      const d = this.src.song(s.k);
      if (d.score < 70 && d.guessed !== false) out.add(s.k);
    }
    for (const s of st.topSongs) {
      const d = this.src.song(s.k);
      if (d.score < 70 && (d.info?.artists ?? []).some(a => topArtists.has(a))) out.add(s.k);
    }
    return [...out];
  }

  /** Song Stats dialog (spec §4.1 Song Stats sheet). */
  songStats(k: string) {
    if (!this.last) return;
    const { stats, listens, period } = this.last;
    const d = this.src.song(k);
    const mine = listens.filter(l => l.k === k && l.t >= period.start && l.t < period.end);
    const plays = mine.filter(l => l.wall >= 30_000 || (l.dur > 0 && l.dur < 60_000 && l.media >= l.dur / 2));
    const skips = mine.filter(l => l.end === "next" && l.wall < 30_000).length;
    const rank = stats.topSongs.find(s => s.k === k)?.rank;
    const days = new Map<number, number>();
    for (const l of plays) { const p = localParts(l.t, period.zone); days.set(p.d, (days.get(p.d) ?? 0) + 1); }
    const nDays = localParts(period.end - 1, period.zone).d;
    const max = Math.max(1, ...days.values());
    const first = plays[0] ? new Date(plays[0].t).toLocaleDateString("en-US", { month: "long", day: "numeric", timeZone: period.zone }) : "";
    const ov = document.createElement("div");
    ov.className = "modal-overlay";
    ov.innerHTML = `<div class="modal-card st-songcard"><h4>${esc(d.title)}</h4><div class="st-a">${esc(d.artist)}</div>
      <div class="st-kv"><div><b>${plays.length}</b><span>plays</span></div>
        <div><b>${fmtMin(plays.reduce((a, l) => a + l.wall, 0))}</b><span>minutes</span></div>
        <div><b>${rank ?? "-"}</b><span>rank</span></div><div><b>${skips}</b><span>skips</span></div></div>
      ${first ? `<div class="st-cap">First played ${first}.</div>` : ""}
      <div class="st-days" role="img" aria-label="Plays per day">${Array.from({ length: nDays }, (_, i) => {
        const n = days.get(i + 1) ?? 0;
        return `<div class="st-hr" title="${MONTHS[this.m - 1]} ${i + 1}: ${n}"><div class="st-bar" style="height:${Math.round(n * 100 / max)}%"></div></div>`;
      }).join("")}</div>
      <div class="modal-actions"><button class="pill modal-ok">Done</button></div></div>`;
    document.body.appendChild(ov);
    const close = () => ov.remove();
    (ov.querySelector(".modal-ok") as HTMLButtonElement).onclick = close;
    ov.onmousedown = e => { if (e.target === ov) close(); };
  }
}
