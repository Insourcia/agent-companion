import AgtCore
import CryptoKit
import Foundation

/// The toolbelt page: one self-contained document (no external resource), sized for iTerm2's narrow column.
/// Texts come from the app's localization, injected as JSON.
enum ToolbeltPage {
    static func strings() -> [String: String] {
        [
            "quotas": L("Quotas"),
            "live": L("Open sessions"),
            "asleep": L("Asleep"),
            "none": L("No open session"),
            "wake": L("Wake"),
            "sleep": L("Sleep"),
            "dismiss": L("Dismiss this countdown"),
            "working": L("Working"),
            "unread": L("To read"),
            "idle": L("Idle"),
            "stalled": L("No output for a while"),
            "cache": L("Cache %@"),
            "compacts": L("Compacted in %@"),
            "cold": L("Cache expired"),
            "resets": L("resets in %@"),
            "daemon": L("Agent Companion is not responding"),
            "goto": L("Go to the tab"),
            "five_hour": L("5 h"),
            "seven_day": L("Week"),
            "days": L("%@ d"),
            "search": L("Search"),
            "ahead": L("+%@ pts ahead"),
            "behind": L("−%@ pts behind"),
            "onpace": L("On pace"),
            "left": L("%@ left"),
            "freereset": L("Free reset, expires in %@"),
            "nomatch": L("No matching session"),
            "searching": L("Searching…"),
            "stopped": L("Stopped"),
            "messages": L("Found in messages"),
            "resume": L("Resume"),
            "more": L("%@ more: add a word to narrow the search"),
            "invalid": L("Invalid query"),
            "minago": L("%lld min ago"),
            "hago": L("%lld h ago"),
            "dago": L("%lld d ago"),
        ]
    }

    /// The page and its fingerprint. An open panel compares the fingerprint it was served with to the one in `/state`,
    /// and reloads itself when they differ: iTerm2 keeps the page of the previous version after an update.
    static func current() -> (html: String, version: String) {
        let json = (try? JSONSerialization.data(withJSONObject: strings(), options: .sortedKeys)).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
        // `</` cannot appear in the JSON once escaped: the script block stays closed where it should.
        let html = template.replacingOccurrences(of: "__STRINGS__", with: json.replacingOccurrences(of: "</", with: "<\\/"))
        let version = SHA256.hash(data: Data(html.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
        return (html.replacingOccurrences(of: "__PAGE_VERSION__", with: version), version)
    }

    static let template = #"""
    <!DOCTYPE html>
    <html><head><meta charset="utf-8"><meta name="viewport" content="width=device-width">
    <title>Agent Companion</title>
    <style>
    :root { color-scheme: light dark; --fg:#1d1d1f; --dim:#86868b; --line:rgba(0,0,0,.08); --hover:rgba(0,0,0,.05);
      --blue:#0a84ff; --orange:#ff9f0a; --green:#30d158; --red:#ff453a; --purple:#bf5af2; }
    :root.dark { color-scheme: dark; --fg:#f5f5f7; --dim:#98989d; --line:rgba(255,255,255,.1); --hover:rgba(255,255,255,.06); }
    :root.light { color-scheme: light; }
    * { box-sizing: border-box; }
    html, body { height:100%; }
    body { margin:0; display:flex; flex-direction:column; overflow:hidden; font:12px/1.35 -apple-system, BlinkMacSystemFont, sans-serif; color:var(--fg); background:transparent; }
    h2 { font-size:10px; font-weight:600; text-transform:uppercase; letter-spacing:.04em; color:var(--dim); margin:10px 4px 4px; }
    h2.fold { cursor:pointer; user-select:none; display:flex; align-items:center; gap:5px; margin:8px 0 2px; padding:4px; border-radius:6px; }
    h2.fold[hidden] { display:none; }
    h2.fold:hover { background:var(--hover); color:var(--fg); }
    /* A macOS-like chevron, drawn: the ▾ glyph came out a few pixels wide at this size. It takes the title's colour. */
    h2.fold::before { content:''; flex:none; width:11px; height:11px; margin-left:-1px; background:currentColor; transform:rotate(90deg); transition:transform .12s;
      -webkit-mask:url("data:image/svg+xml,%3Csvg xmlns='http://www.w3.org/2000/svg' viewBox='0 0 12 12' fill='none' stroke='black' stroke-width='1.6' stroke-linecap='round' stroke-linejoin='round'%3E%3Cpath d='M4.25 2.25 8 6l-3.75 3.75'/%3E%3C/svg%3E") center/contain no-repeat; }
    h2.fold.closed::before { transform:none; }
    .row { display:flex; gap:6px; align-items:flex-start; padding:5px 4px; border-radius:6px; cursor:default; }
    .row:hover { background:var(--hover); }
    /* The session of the current iTerm2 tab: tinted, so it does not read as a hovered row. */
    .row.current { background:rgba(10,132,255,.18); }
    .row.current:hover { background:rgba(10,132,255,.26); }
    .dot { flex:none; width:8px; height:8px; border-radius:50%; margin-top:4px; background:var(--dim); }
    .dot.busy { background:var(--blue); animation:pulse 1.4s ease-in-out infinite; }
    .dot.waiting { background:var(--orange); }
    .dot.unread { background:var(--green); }
    .dot.stalled { background:var(--red); }
    .dot.asleep { background:transparent; border:1.5px solid var(--dim); }
    .dot.stopped { background:transparent; border:1.5px solid var(--dim); border-radius:2px; }
    @keyframes pulse { 50% { opacity:.35; } }
    @media (prefers-reduced-motion: reduce) { .dot.busy { animation:none; } }
    .main { flex:1; min-width:0; }
    .title { white-space:nowrap; overflow:hidden; text-overflow:ellipsis; font-weight:500; }
    .sub { color:var(--dim); font-size:11px; white-space:nowrap; overflow:hidden; text-overflow:ellipsis; }
    .sub .hot { color:var(--red); font-weight:600; font-variant-numeric:tabular-nums; }
    .sub .warm { font-variant-numeric:tabular-nums; }
    .sub .wait { color:var(--orange); }
    /* Message found by a search: two lines at most, the found words in the text colour. */
    .excerpt { color:var(--dim); font-size:11px; overflow:hidden; overflow-wrap:anywhere; display:-webkit-box; -webkit-box-orient:vertical; -webkit-line-clamp:2; }
    .excerpt b { color:var(--fg); font-weight:600; }
    button { flex:none; font:inherit; font-size:11px; padding:1px 7px; border-radius:5px; border:1px solid var(--line);
      background:transparent; color:var(--dim); cursor:pointer; }
    .row:hover button { color:var(--fg); }
    button:disabled { opacity:.5; }
    .sub .pill { display:inline-flex; align-items:center; gap:3px; padding:0 2px 0 7px; border-radius:9px;
      background:var(--hover); border:1px solid var(--line); }
    .sub .pill.hot { background:rgba(255,69,58,.12); border-color:rgba(255,69,58,.35); }
    .sub .pill button.dismiss { border:none; border-radius:50%; width:15px; height:15px; padding:0; font-size:12px;
      line-height:15px; text-align:center; color:var(--dim); background:transparent; }
    .sub .pill button.dismiss:hover { color:var(--fg); background:var(--line); }
    .quota { padding:3px 4px; }
    .qline { display:flex; justify-content:space-between; gap:6px; font-size:11px; }
    .qline .lab { white-space:nowrap; overflow:hidden; text-overflow:ellipsis; }
    .gift { color:var(--orange); font-size:11px; padding:2px 4px; }
    .qline .val { color:var(--dim); font-variant-numeric:tabular-nums; white-space:nowrap; }
    .qline .val .ahead { color:var(--green); } .qline .val .behind { color:var(--orange); }
    .bar { height:3px; border-radius:2px; background:var(--line); margin:2px 0 4px; overflow:hidden; }
    /* The remainder sits on the right: the bar is used up from left to right as time goes. */
    .bar { display:flex; justify-content:flex-end; }
    .bar > i { display:block; height:100%; background:var(--blue); }
    .bar > i.ok { background:var(--green); } .bar > i.tight { background:var(--orange); } .bar > i.risk { background:var(--red); }
    /* Sessions scroll; quotas stay pinned at the bottom of the column. */
    #search { flex:none; padding:6px 6px 0; }
    #q { width:100%; font:inherit; padding:3px 7px; border-radius:6px; border:1px solid var(--line);
      background:var(--hover); color:var(--fg); outline:none; }
    #q:focus { border-color:var(--blue); }
    #list { flex:1; min-height:0; overflow-y:auto; padding:6px 6px 8px; }
    #quotas { flex:none; padding:0 6px 8px; border-top:1px solid var(--line); }
    #quotas:empty { display:none; }
    .empty, .err { color:var(--dim); padding:4px; }
    .err { color:var(--red); }
    </style></head>
    <body>
    <div id="search"><input id="q" type="search" autocomplete="off" spellcheck="false"></div>
    <div id="list">
    <div id="err" class="err" hidden></div>
    <h2 id="liveh"></h2><div id="live"></div>
    <h2 id="asleeph" class="fold" role="button" tabindex="0" hidden></h2><div id="asleep"></div>
    <h2 id="stoppedh" hidden></h2><div id="stopped"></div>
    <h2 id="messagesh" hidden></h2><div id="messages"></div>
    <div id="foot" class="empty" hidden></div>
    </div>
    <div id="quotas"></div>
    <script>
    const S = __STRINGS__;
    const pageVersion = '__PAGE_VERSION__';
    const base = location.pathname.endsWith('/') ? location.pathname : location.pathname + '/';
    let data = null, lastKey = '', failure = '';
    const el = (tag, cls, text) => { const e = document.createElement(tag); if (cls) e.className = cls; if (text != null) e.textContent = text; return e; };
    const fmt = (s, v) => s.replace(/%@|%lld/, () => v);
    function dur(ms) {
      const s = Math.max(0, Math.round(ms / 1000));
      if (s < 60) return s + ' s';
      const m = Math.floor(s / 60);
      if (m < 60) return m + ' min' + (m < 10 ? ' ' + String(s % 60).padStart(2, '0') : '');
      const h = Math.floor(m / 60);
      if (h < 48) return h + ' h ' + String(m % 60).padStart(2, '0');
      return fmt(S.days, Math.round(h / 24));
    }
    function ago(ms) {
      const m = Math.max(1, Math.floor(ms / 60000));
      return m < 60 ? fmt(S.minago, m) : m < 1440 ? fmt(S.hago, Math.floor(m / 60)) : fmt(S.dago, Math.floor(m / 1440));
    }
    async function act(action, id, btn) {
      if (btn) btn.disabled = true;
      failure = '';
      try {
        const r = await fetch(base + 'action', { method: 'POST', headers: { 'Content-Type': 'application/json' }, body: JSON.stringify({ action, id }) });
        // An older session often cannot resume (its folder is gone): the reason shows at the top of the list.
        if (!r.ok) failure = (await r.json()).error || '';
      } finally { if (btn) btn.disabled = false; lastKey = ''; load(); }
    }
    function kind(s) {
      if (s.state === 'endormie') return 'asleep';
      if (s.state === 'arretee') return 'stopped';
      if (s.waiting) return 'waiting';
      if (s.stalled) return 'stalled';
      if (s.status === 'busy') return 'busy';
      if (s.unread && s.id !== seen) return 'unread';
      return 'idle';
    }
    function subline(s, now) {
      const sub = el('div', 'sub');
      const k = kind(s);
      const parts = [];
      if (k === 'waiting') parts.push(el('span', 'wait', s.waiting));
      else if (k === 'busy') parts.push(el('span', '', S.working));
      else if (k === 'unread') parts.push(el('span', '', S.unread));
      else if (k === 'stalled') parts.push(el('span', '', S.stalled));
      if (s.cache_deadline) {
        const left = s.cache_deadline - now;
        const hot = left <= s.cache_window;
        const c = el('span', hot ? 'hot' : 'warm', fmt(s.compaction ? S.compacts : S.cache, dur(left)));
        c.dataset.deadline = s.cache_deadline; c.dataset.window = s.cache_window; c.dataset.compaction = s.compaction ? 1 : '';
        // A pill: the countdown and its × read as one thing that can be put away.
        const pill = el('span', 'pill' + (hot ? ' hot' : ''));
        const x = el('button', 'dismiss', '×'); x.title = S.dismiss;
        x.onclick = e => { e.stopPropagation(); act('dismiss_cache', s.id, x); };
        pill.append(c, x);
        parts.push(pill);
      }
      if (!parts.length || k === 'asleep') parts.unshift(el('span', '', s.project));
      // Older sessions share titles: their age tells them apart.
      if (query() && (k === 'asleep' || k === 'stopped') && s.last_at) parts.push(el('span', '', ago(now - s.last_at)));
      parts.forEach((p, i) => { if (i) sub.append(' · '); sub.append(p); });
      return sub;
    }
    // Found terms come between brackets.
    function excerpt(text) {
      const e = el('div', 'excerpt');
      // Word joiner: a long word stays on the line of the ellipsis before it, and breaks there.
      text.replace(/^…/, '…\u2060').split(/\[([^\]]*)\]/).forEach((t, i) => e.append(i % 2 ? el('b', '', t) : t));
      return e;
    }
    function row(s, now) {
      const k = kind(s);
      const r = el('div', 'row' + (s.id === focused ? ' current' : ''));
      r.dataset.id = s.id;
      r.session = s;
      if (s.id === focused) r.setAttribute('aria-current', 'true');
      r.title = s.title;
      r.append(el('span', 'dot ' + k));
      const m = el('div', 'main');
      m.append(el('div', 'title', s.title), subline(s, now));
      // Found by its first prompt or a former name, a session shows neither: the excerpt says why it is there.
      if (s.excerpt && !matches(s, fold(query()).split(/\s+/))) m.append(excerpt(s.excerpt));
      r.append(m);
      if (k === 'asleep') {
        const b = el('button', '', S.wake); b.onclick = e => { e.stopPropagation(); act('wake', s.id, b); }; r.append(b);
      } else if (k === 'stopped') {
        const b = el('button', '', S.resume); b.onclick = e => { e.stopPropagation(); act('open', s.id, b); }; r.append(b);
      } else {
        r.onclick = () => act('open', s.id);
        r.title = S.goto + ' · ' + s.title;
        if (k === 'idle' || k === 'unread') {
          const b = el('button', '', S.sleep); b.onclick = e => { e.stopPropagation(); act('sleep', s.id, b); }; r.append(b);
        }
      }
      return r;
    }
    const decimal = v => v.toLocaleString(undefined, { minimumFractionDigits: 1, maximumFractionDigits: 1 });
    function quotas(now) {
      const box = document.getElementById('quotas');
      box.replaceChildren();
      if (!data.quotas.length) return;
      box.append(el('h2', '', S.quotas));
      for (const p of data.quotas) {
        if (p.limit_reset > now) box.append(el('div', 'gift', p.label + ' · ' + fmt(S.freereset, dur(p.limit_reset - now))));
        for (const w of p.windows) {
          if (w.window !== 'five_hour' && w.window !== 'seven_day') continue;
          const q = el('div', 'quota');
          // What is left, as in the menu bar: the bar shows the remainder, coloured by the same verdict.
          const left = w.remaining != null ? w.remaining : Math.max(0, 100 - (w.utilization || 0));
          const line = el('div', 'qline');
          const val = el('span', 'val', fmt(S.left, left.toLocaleString(undefined, { maximumFractionDigits: 1 }) + ' %'));
          // Points ahead of or behind the steady pace, to a tenth; the reset moves to the tooltip.
          if (w.pace != null) {
            const pts = Math.abs(w.pace);
            val.append(' · ', pts < 0.05 ? el('span', '', S.onpace)
              : el('span', w.pace > 0 ? 'ahead' : 'behind', fmt(w.pace > 0 ? S.ahead : S.behind, decimal(pts))));
          } else if (w.resets_at) val.append(' · ' + fmt(S.resets, dur(w.resets_at - now)));
          if (w.resets_at) q.title = fmt(S.resets, dur(w.resets_at - now));
          line.append(el('span', 'lab', p.label + ' · ' + (S[w.window] || w.window)), val);
          const bar = el('div', 'bar'), fill = el('i', w.level || (left <= 0 ? 'risk' : ''));
          fill.style.width = Math.max(0, Math.min(100, left)) + '%';
          bar.append(fill); q.append(line, bar); box.append(q);
        }
      }
    }
    // Case- and accent-insensitive match on title and project; every word of the query must appear.
    const fold = t => (t || '').normalize('NFD').replace(/[\u0300-\u036f]/g, '').toLowerCase();
    const q = document.getElementById('q');
    q.placeholder = S.search;
    const query = () => q.value.trim();
    function matches(s, words) { const hay = fold(s.title + ' ' + s.project); return words.every(w => hay.includes(w)); }
    // The rows already here answer on every keystroke. The daemon then adds what it alone knows, 150 ms after the last
    // one: the other sleeping sessions, the stopped ones, and those whose messages match.
    let found = null, searchTimer = null, searchCall = null, searchFailed = false;
    function search(delay) {
      clearTimeout(searchTimer);
      if (searchCall) searchCall.abort();
      searchCall = null;
      searchFailed = false;
      const text = query();
      if (!text) { found = null; return; }
      searchTimer = setTimeout(async () => {
        const call = searchCall = new AbortController();
        try {
          const r = await fetch(base + 'search?q=' + encodeURIComponent(text), { cache: 'no-store', signal: call.signal });
          if (!r.ok) throw new Error(r.status);
          const next = await r.json();
          if (call.signal.aborted) return;
          found = { text, ...next };
          render();
        } catch (e) { if (!call.signal.aborted) { searchFailed = true; showError(); render(); } }
      }, delay);
    }
    // Until the answer to the current text arrives, the previous one stays under it, so that the list does not blink.
    function results(words) {
      const known = new Map([...data.live, ...data.asleep].map(s => [s.id, s]));
      const fresh = s => known.has(s.id) ? { ...known.get(s.id), excerpt: s.excerpt } : s;
      const current = found && found.text === query();
      let names = found ? found.names.map(fresh) : [];
      if (!current) {
        const here = [...known.values()].filter(s => matches(s, words)), ids = new Set(here.map(s => s.id));
        names = [...here, ...names.filter(s => !ids.has(s.id) && matches(s, words))];
      }
      const ids = new Set(names.map(s => s.id));
      const messages = found ? found.messages.map(fresh).filter(s => !ids.has(s.id)) : [];
      const of = test => names.filter(s => test(kind(s)));
      const groups = { live: of(k => k !== 'asleep' && k !== 'stopped'), asleep: of(k => k === 'asleep'), stopped: of(k => k === 'stopped'), messages };
      return { groups, current, counts: current ? found.counts : null, more: current ? found.total - names.length - messages.length : 0 };
    }
    // Folding the asleep list is remembered across reloads of the panel.
    let asleepFolded = localStorage.getItem('asleepFolded') === '1';
    function toggleAsleep() {
      if (query()) return;
      asleepFolded = !asleepFolded;
      localStorage.setItem('asleepFolded', asleepFolded ? '1' : '0');
      render();
    }
    document.getElementById('asleeph').addEventListener('click', toggleAsleep);
    document.getElementById('asleeph').addEventListener('keydown', e => {
      if (e.key === 'Enter' || e.key === ' ') { e.preventDefault(); toggleAsleep(); }
    });
    function render() {
      if (!data) return;
      const now = Date.now();
      quotas(now);
      const words = fold(q.value).split(/\s+/).filter(Boolean);
      const r = words.length ? results(words) : { groups: { live: data.live, asleep: data.asleep, stopped: [], messages: [] } };
      const titles = { live: S.live, asleep: S.asleep, stopped: S.stopped, messages: S.messages };
      for (const g of Object.keys(titles)) {
        const rows = r.groups[g], h = document.getElementById(g + 'h');
        h.hidden = !rows.length && (g !== 'live' || words.length > 0);
        h.textContent = titles[g] + ' (' + (r.counts ? r.counts[g] : rows.length) + ')';
        // A search always shows its matches, even in a folded section.
        const folded = g === 'asleep' && asleepFolded && !words.length;
        if (g === 'asleep') {
          h.classList.toggle('fold', !words.length);
          h.classList.toggle('closed', folded);
          h.setAttribute('aria-expanded', String(!folded));
        }
        document.getElementById(g).replaceChildren(...(folded ? [] : rows.map(s => row(s, now))));
      }
      if (!words.length && !data.live.length) document.getElementById('live').append(el('div', 'empty', S.none));
      const empty = !Object.values(r.groups).some(g => g.length);
      const foot = document.getElementById('foot');
      foot.textContent = !words.length ? '' : !r.current ? (searchFailed ? '' : S.searching) : found.invalid ? S.invalid
        : empty ? S.nomatch : r.more > 0 ? fmt(S.more, r.more) : '';
      foot.hidden = !foot.textContent;
    }
    q.addEventListener('input', () => { failure = ''; search(150); showError(); render(); });
    q.addEventListener('keydown', e => { if (e.key === 'Escape') { q.value = ''; failure = ''; search(0); showError(); render(); } });
    function showError() {
      const err = document.getElementById('err');
      err.textContent = failure || (searchFailed ? S.daemon : '');
      err.hidden = !err.textContent;
    }
    // Every second only the countdowns change: rebuilding the rows would drop the hover and swallow clicks.
    function tick() {
      const now = Date.now();
      for (const c of document.querySelectorAll('[data-deadline]')) {
        const left = +c.dataset.deadline - now;
        c.textContent = left > 0 ? fmt(c.dataset.compaction ? S.compacts : S.cache, dur(left)) : S.cold;
        c.className = left <= +c.dataset.window ? 'hot' : 'warm';
        c.parentElement.classList.toggle('hot', left <= +c.dataset.window);
      }
    }
    // The panel takes the background of the current tab, and light or dark text to match it. Without it (iTerm's API
    // turned off), the panel stays transparent and follows the appearance.
    let theme = null;
    const darkMode = matchMedia('(prefers-color-scheme: dark)');
    function paint() {
      const c = theme && (darkMode.matches ? theme.dark : theme.light);
      const dark = c ? c.dark : darkMode.matches;
      const root = document.documentElement;
      root.classList.toggle('dark', dark);
      root.classList.toggle('light', !dark);
      root.style.background = c ? c.css : '';
    }
    darkMode.addEventListener('change', paint);
    paint();
    // Moves the highlight without rebuilding the rows.
    let focused = '';
    function setFocused(id) {
      if (id === focused) return;
      focused = id;
      for (const r of document.querySelectorAll('.row')) {
        const on = r.dataset.id === id;
        r.classList.toggle('current', on);
        if (on) r.setAttribute('aria-current', 'true'); else r.removeAttribute('aria-current');
        // Left alone while the pointer is in the panel: the list must not move under a click.
        if (on && !document.body.matches(':hover')) r.scrollIntoView({ block: 'nearest' });
      }
    }
    // The session on screen is not "to read", from the moment its tab shows. The daemon records it a second later: the
    // mark comes back on a tab that was only crossed.
    let seen = '';
    function setSeen(id) {
      if (id === seen) return;
      const before = seen;
      seen = id;
      for (const r of document.querySelectorAll('.row')) {
        if ((r.dataset.id === id || r.dataset.id === before) && r.session.unread) r.replaceWith(row(r.session, Date.now()));
      }
    }
    // After an update the daemon serves another page: this one gives way to it, but not under a search being typed.
    // Once per version, so that a page served stale could never reload in a loop.
    function outdated(served) {
      if (!served || served === pageVersion || q.value || sessionStorage.getItem('reloadedFor') === served) return false;
      sessionStorage.setItem('reloadedFor', served);
      location.reload();
      return true;
    }
    // A session that opens, closes or goes to sleep moves in the results of a search left in the field.
    let states = '';
    function statesChanged() {
      const now = [...data.live, ...data.asleep].map(s => s.id + s.state).sort().join();
      if (now === states) return false;
      states = now;
      return true;
    }
    async function load() {
      try {
        const r = await fetch(base + 'state', { cache: 'no-store' });
        if (!r.ok) throw new Error(r.status);
        const next = await r.json();
        if (outdated(next.page)) return;
        // No clock offset from `next.now`: the daemon runs on this Mac, and its `now` is taken before the
        // state is built, which put the countdowns seconds behind the menu bar's.
        showError();
        const key = JSON.stringify([next.live, next.asleep, next.quotas]);
        if (key !== lastKey) { lastKey = key; data = next; render(); if (statesChanged() && query()) search(0); }
        if (searchFailed) search(0);
        setFocused(next.focused || ''); setSeen(next.seen || '');
        theme = next.theme || null; paint();
      } catch (e) { const err = document.getElementById('err'); err.textContent = S.daemon; err.hidden = false; }
    }
    // Live sessions are sorted by the daemon: the same order as the app's list.
    // The daemon pushes a line on every change (a tab closed, a session going idle…): the list follows at once.
    // A slow poll stays as a safety net, for a stream cut without an error.
    let pending = null;
    function soon() { if (!pending) pending = setTimeout(() => { pending = null; load(); }, 100); }
    const events = new EventSource(base + 'events');
    events.onmessage = soon;
    events.onopen = soon;
    events.addEventListener('tab', e => setFocused(e.data));
    events.addEventListener('seen', e => setSeen(e.data));
    events.addEventListener('theme', e => { theme = JSON.parse(e.data); paint(); });
    load();
    setInterval(load, 30000);
    setInterval(tick, 1000);
    </script></body></html>
    """#
}
