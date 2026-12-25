import Foundation

/// Script for Fansly pages (Mac and iPhone).
enum FanslyPage {
    /// Runs in the page (that's where Fansly's own data lives). Also turns new messages on Fansly's live
    /// connection into Mac notifications. It remembers the media details from
    /// Fansly's replies as the page loads them (videos only, capped), and on the Bookmarks page and inside
    /// your own vault's albums adds a select circle and ↓ button to each video tile, plus a bar for downloading the selected ones.
    /// It only hands a list of links to Frequency (as a DOM event); Frequency checks every link.
    static let js = #"""
    (() => {
      if (window.__fqDL) return; window.__fqDL = 1;
      const media = new Map(), owner = new Map(), names = new Map(), amOf = new Map(), previews = new Set();
      let auth = '', me = '';
      const API = /^https:\/\/apiv3\.fansly\.com\/api\//;
      const locs = (a) => (Array.isArray(a) ? a : []).filter((l) => l && typeof l.location === 'string' && l.location).map((l) => ({ u: l.location, md: l.metadata || null }));
      const score = (c) => c.locs.length + c.vars.reduce((n, v) => n + v.l.length, 0);
      const keep = (m) => {
        const c = { id: String(m.id), acct: String(m.accountId || ''), mt: m.mimetype || '', h: m.height || 0, at: m.createdAt || 0, locs: locs(m.locations),
          vars: (Array.isArray(m.variants) ? m.variants : []).map((v) => ({ t: v.type, mt: v.mimetype || '', h: v.height || 0, l: locs(v.locations) })) };
        const prev = media.get(c.id);
        if (prev && score(prev) > score(c)) return;
        media.delete(c.id); media.set(c.id, c);
        if (media.size > 3000) media.delete(media.keys().next().value);
      };
      const walk = (o, d) => {
        if (!o || typeof o !== 'object' || d > 14) return;
        if (Array.isArray(o)) { for (const x of o) walk(x, d + 1); return; }
        const isMedia = o.id != null && typeof o.mimetype === 'string' && ('locations' in o || 'variants' in o);
        if (isMedia) keep(o);
        if (o.id != null && typeof o.username === 'string') { owner.set(String(o.id), o.username); names.set(String(o.id), o.displayName || o.username); }
        if (o.id != null && o.media && typeof o.media === 'object' && o.media.id != null) {
          amOf.set(String(o.media.id), String(o.id));
          if (o.preview && o.preview.id != null) { amOf.set(String(o.preview.id), String(o.id)); if (!o.access) previews.add(String(o.preview.id)); }
        }
        for (const k in o) { if (isMedia && (k === 'variants' || k === 'locations')) continue; const v = o[k]; if (v && typeof v === 'object') walk(v, d + 1); }
      };
      const got = (data, url) => {
        try {
          if (url && /\/account\/me\b/.test(url) && data && data.response && data.response.account) me = String(data.response.account.id || me);
          walk(data, 0); later();
        } catch (e) {}
      };
      const XO = XMLHttpRequest.prototype.open, XH = XMLHttpRequest.prototype.setRequestHeader, XS = XMLHttpRequest.prototype.send;
      XMLHttpRequest.prototype.open = function (m, u) { this.__fqu = String(u || ''); return XO.apply(this, arguments); };
      XMLHttpRequest.prototype.setRequestHeader = function (k, v) { if (v && /^authorization$/i.test(k) && API.test(this.__fqu || '')) auth = v; return XH.apply(this, arguments); };
      XMLHttpRequest.prototype.send = function () {
        if (API.test(this.__fqu || '')) this.addEventListener('load', function () {
          try {
            const t = this.responseType;
            if (t === '' || t === 'text') got(JSON.parse(this.responseText), this.__fqu); else if (t === 'json' && this.response) got(this.response, this.__fqu);
          } catch (e) {}
        });
        return XS.apply(this, arguments);
      };
      const F = window.fetch;
      if (F) window.fetch = function (input) {
        const u = typeof input === 'string' ? input : (input && input.url) || '';
        const p = F.apply(this, arguments);
        if (API.test(u)) p.then((r) => r.clone().json().then((d) => got(d, u))).catch(() => {});
        return p;
      };

      // ---- New-message notifications. Fansly's own "push notifications" need Safari's Web Push,
      // which app web views don't have; instead read new messages off the page's live connection
      // (the same events the site uses to show them) and hand them to Frequency as notifications.
      const lookup = (id) => new Promise((res) => {
        if (names.has(id) || !auth) return res();
        const x = new XMLHttpRequest();
        XO.call(x, 'GET', 'https://apiv3.fansly.com/api/v1/account?ids=' + encodeURIComponent(id) + '&ngsw-bypass=true');
        XH.call(x, 'Authorization', auth);
        x.timeout = 3000;
        x.onloadend = () => { try { walk(JSON.parse(x.responseText), 0); } catch (e) {} res(); };
        XS.call(x);
      });
      const seen = new Set();
      const onFrame = (raw, depth) => {
        if (depth > 3 || typeof raw !== 'string') return;
        let f; try { f = JSON.parse(raw); } catch (e) { return; }
        if (!f) return;
        if (f.t === 10001 && Array.isArray(f.d)) { f.d.forEach((x) => onFrame(x, depth + 1)); return; }
        if (f.t !== 10000) return;
        let se, ev; try { se = typeof f.d === 'string' ? JSON.parse(f.d) : f.d; ev = typeof se.event === 'string' ? JSON.parse(se.event) : se.event; } catch (e) { return; }
        if (!se || se.serviceId !== 5 || !ev || ev.type !== 1 || !ev.message) return;
        const m = ev.message, from = String(m.senderId || '');
        if (!from || from === me || m.type === 3 || seen.has(m.id)) return;
        if (m.createdAt && Date.now() - m.createdAt * 1000 > 180000) return; // old/replayed
        seen.add(m.id); if (seen.size > 500) seen.delete(seen.values().next().value);
        lookup(from).then(() => {
          const text = (m.content || '').trim();
          const att = Array.isArray(m.attachments) && m.attachments.length;
          document.dispatchEvent(new CustomEvent('__fq_n', { detail: JSON.stringify({
            title: names.get(from) || 'Fansly', body: text || (att ? '\ud83d\udcce Sent an attachment' : 'New message') }) }));
        });
      };
      const WS = window.WebSocket;
      if (WS) {
        const Wrapped = function (url, protocols) {
          const ws = protocols === undefined ? new WS(url) : new WS(url, protocols);
          if (/^wss:\/\/wsv3\.fansly\.com/.test(String(url))) ws.addEventListener('message', (e) => onFrame(e.data, 0));
          return ws;
        };
        Wrapped.prototype = WS.prototype;
        Object.setPrototypeOf(Wrapped, WS);
        window.WebSocket = Wrapped;
      }

      const isVideo = (c) => !!c && (c.mt.startsWith('video/') || c.vars.some((v) => v.l.length && /mpegurl|video\//.test(v.mt)));
      const q = (url) => { try { return new URL(url).searchParams; } catch (e) { return new URLSearchParams(); } };
      const signed = (l) => {
        if (/[?&]Signature=/.test(l.u) || !l.md || !l.md.Signature) return l.u;
        return l.u + (l.u.includes('?') ? '&' : '?') + 'ngsw-bypass=true&Policy=' + l.md.Policy + '&Key-Pair-Id=' + l.md['Key-Pair-Id'] + '&Signature=' + l.md.Signature;
      };
      const plan = (id) => {
        const c = media.get(id);
        if (!isVideo(c)) return null;
        const files = [];
        if (c.mt.startsWith('video/') && c.locs.length) files.push({ h: c.h, url: signed(c.locs[0]) });
        for (const v of c.vars) if (v.mt.startsWith('video/') && v.l.length) files.push({ h: v.h, url: signed(v.l[0]) });
        const who = (owner.get(c.acct) || c.acct || 'Unknown');
        const day = c.at ? new Date(c.at * (c.at < 1e12 ? 1000 : 1)).toISOString().slice(0, 10) : 'undated';
        const base = { id: c.id, creator: who, name: who + '_' + day + '_' + c.id + (previews.has(c.id) ? '_preview' : '') };
        const hv = c.vars.filter((v) => v.l.length && /mpegurl/.test(v.mt)).sort((a, b) => b.h - a.h)[0];
        if (files.length) {
          files.sort((a, b) => b.h - a.h); base.url = files[0].url;
          // In the vault the plain file is often 720p while the stream is the full 1080p: hand over both.
          if (!onVault() || !hv || hv.h <= files[0].h) return base;
          base.streamIsBetter = true;
        }
        if (!hv) return null;
        const l = hv.l[0], md = l.md || {}, sp = q(l.u);
        const cookies = { 'CloudFront-Key-Pair-Id': md['Key-Pair-Id'] || sp.get('Key-Pair-Id') || '', 'CloudFront-Policy': md.Policy || sp.get('Policy') || '', 'CloudFront-Signature': md.Signature || sp.get('Signature') || '' };
        return Object.assign(base, { hls: l.u, cookies });
      };
      // Fansly sometimes lists media without its links; ask for them the way the site does.
      const fetchLinks = (ids) => new Promise((res) => {
        const am = [...new Set(ids.map((i) => amOf.get(i)).filter(Boolean))];
        if (!am.length || !auth) return res();
        let left = 0;
        for (let i = 0; i < am.length; i += 50) {
          left++;
          const x = new XMLHttpRequest();
          XO.call(x, 'GET', 'https://apiv3.fansly.com/api/v1/account/media?ids=' + am.slice(i, i + 50).join(',') + '&ngsw-bypass=true');
          XH.call(x, 'Authorization', auth);
          x.onloadend = () => { try { walk(JSON.parse(x.responseText), 0); } catch (e) {} if (--left === 0) res(); };
          XS.call(x);
        }
      });
      const send = async (ids) => {
        const need = ids.filter((i) => !plan(i) && !(media.get(i) || { mt: '' }).mt.startsWith('image/'));
        if (need.length) await fetchLinks(need);
        const items = [], failed = [];
        for (const i of ids) { const p = plan(i); if (p) items.push(p); else failed.push(i); }
        document.dispatchEvent(new CustomEvent('__fq_dl', { detail: JSON.stringify({ items, failed }) }));
        toast(items.length ? 'Downloading ' + items.length + (items.length === 1 ? ' video' : ' videos') + ' to Downloads › Fansly' : 'Couldn’t get the video link — reload and try again');
      };

      // ---- Bookmarks page and vault album controls
      const selected = new Set();
      const onVault = () => /^\/creator\/vault\/./.test(location.pathname);
      const hasButtons = () => location.pathname.startsWith('/bookmarks') || onVault();
      const TILE = () => (onVault() ? '.fansly-media-tile[data-media-id]' : '[data-media-id]');
      // A vault tile carries the vault's own number; the video's id is on the picture inside it.
      const idOf = (el) => {
        if (!onVault()) return el.getAttribute('data-media-id');
        const x = [...el.querySelectorAll('[data-media-id]')].find((n) => media.has(n.getAttribute('data-media-id')));
        return x ? x.getAttribute('data-media-id') : el.getAttribute('data-media-id');
      };
      let style, bar, toastEl, toastT;
      const ensureStyle = () => {
        if (style || !document.head) return;
        style = document.createElement('style');
        style.textContent = `
          .fq-dl{position:absolute;top:6px;left:6px;z-index:6;display:flex;gap:5px;pointer-events:auto}
          .fq-dl.fq-right{left:auto;right:6px}
          .fq-dl button{all:unset;box-sizing:border-box;width:28px;height:28px;border-radius:14px;background:rgba(0,0,0,.62);color:#fff;
            display:flex;align-items:center;justify-content:center;cursor:pointer;font:600 15px -apple-system,system-ui;box-shadow:0 1px 4px rgba(0,0,0,.35)}
          .fq-dl button:hover{background:rgba(0,0,0,.82)}
          .fq-dl button.fq-on{background:#2b7cff}
          .fq-dl-bar,.fq-dl-toast{position:fixed;left:50%;bottom:20px;transform:translateX(-50%);z-index:2147483646;display:flex;gap:8px;align-items:center;
            background:rgba(22,22,26,.94);color:#fff;border-radius:22px;padding:7px 8px 7px 16px;font:500 13px -apple-system,system-ui;box-shadow:0 6px 22px rgba(0,0,0,.4)}
          .fq-dl-toast{bottom:74px;padding:8px 16px}
          .fq-dl-bar button{all:unset;cursor:pointer;padding:6px 12px;border-radius:14px;font:600 12px -apple-system,system-ui;background:rgba(255,255,255,.14)}
          .fq-dl-bar button.fq-main{background:#2b7cff}`;
        document.head.appendChild(style);
      };
      const swallow = (el) => ['pointerdown', 'pointerup', 'mousedown', 'mouseup', 'touchstart', 'touchend', 'dblclick'].forEach((t) =>
        el.addEventListener(t, (e) => { e.stopPropagation(); }, true));
      const button = (txt, title, fn) => {
        const b = document.createElement('button'); b.type = 'button'; b.textContent = txt; b.title = title; swallow(b);
        b.addEventListener('click', (e) => { e.preventDefault(); e.stopPropagation(); fn(b); }, true);
        return b;
      };
      const toast = (t) => {
        if (!document.body) return;
        if (!toastEl) { toastEl = document.createElement('div'); toastEl.className = 'fq-dl-toast'; document.body.appendChild(toastEl); }
        toastEl.textContent = t; toastEl.style.display = 'flex';
        clearTimeout(toastT); toastT = setTimeout(() => { toastEl.style.display = 'none'; }, 3500);
      };
      const videoTiles = () => [...document.querySelectorAll(TILE())].filter((el) => isVideo(media.get(idOf(el))));
      const drawBar = () => {
        if (!document.body) return;
        if (!bar) {
          bar = document.createElement('div'); bar.className = 'fq-dl-bar'; swallow(bar);
          bar.append(document.createElement('span'),
            button('Select all', 'Select every video loaded on this page', () => { videoTiles().forEach((el) => selected.add(idOf(el))); scan(); }),
            button('Download', 'Download the selected videos', () => { const ids = [...selected]; selected.clear(); scan(); send(ids); }),
            button('✕', 'Clear selection', () => { selected.clear(); scan(); }));
          bar.children[2].classList.add('fq-main');
          document.body.appendChild(bar);
        }
        bar.style.display = selected.size && hasButtons() ? 'flex' : 'none';
        bar.firstChild.textContent = selected.size + (selected.size === 1 ? ' video selected' : ' videos selected');
      };
      const scan = () => {
        if (window.__fqNoDownloads) return; // the iPhone app: notifications only
        const here = hasButtons();
        if (!here) { selected.clear(); document.querySelectorAll('.fq-dl').forEach((n) => n.remove()); if (bar) bar.style.display = 'none'; return; }
        ensureStyle();
        document.querySelectorAll(TILE()).forEach((el) => {
          const id = idOf(el);
          let ctl = el.querySelector(':scope > .fq-dl');
          const inner = el.parentElement && el.parentElement.closest('[data-media-id]'); // one button per tile, on the outer one
          if (!isVideo(media.get(id)) || inner || el.offsetWidth < 70) { if (ctl) ctl.remove(); return; }
          if (!ctl) {
            if (getComputedStyle(el).position === 'static') el.style.position = 'relative';
            ctl = document.createElement('div'); ctl.className = onVault() ? 'fq-dl fq-right' : 'fq-dl'; swallow(ctl); // the vault shows the length top left
            ctl.append(
              button('', 'Select for download', () => { const i = idOf(el); selected.has(i) ? selected.delete(i) : selected.add(i); scan(); }),
              button('↓', 'Download this video', () => send([idOf(el)])));
            el.appendChild(ctl);
          }
          const on = selected.has(id), sel = ctl.firstChild;
          sel.classList.toggle('fq-on', on); sel.textContent = on ? '✓' : '○';
        });
        drawBar();
      };
      let pending = 0;
      const later = () => { if (!pending) pending = setTimeout(() => { pending = 0; scan(); }, 200); };
      const start = () => {
        new MutationObserver((ms) => { if (ms.some((m) => !(m.target.closest && m.target.closest('.fq-dl,.fq-dl-bar,.fq-dl-toast')))) later(); })
          .observe(document.documentElement, { subtree: true, childList: true, attributes: true, attributeFilter: ['data-media-id'] });
        later();
      };
      document.readyState === 'loading' ? document.addEventListener('DOMContentLoaded', start) : start();
    })();
    """#
}
