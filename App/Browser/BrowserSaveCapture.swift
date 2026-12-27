import Foundation
import WebKit

/// Notices that someone just signed in, so Frequency can ask "Save this login?". It runs in the same
/// isolated world as `BrowserFormRelay` (the page can't see it), and also in frames inside the page,
/// because many sites keep their sign-in box in one.
///
/// A normal form tells us itself (`submit`). Many sites have no form, or a script sends it: there a
/// press on a button or Return counts as a try, and it is a sign-in once the password box is gone or
/// the page moves on. A wrong password leaves the box where it is, so nothing is asked.
/// Sites that ask for the name first and the password on the next page send the name ahead
/// (`username`); `BrowserModel` remembers it for that tab for a few minutes, in memory only.
///
/// The password leaves the page only as one message to Frequency at that moment. Nothing is stored here.
enum BrowserSaveCapture {
    static let script = WKUserScript(source: source, injectionTime: .atDocumentStart, forMainFrameOnly: false,
                                     in: BrowserFormRelay.world)

    static let source = """
    (function () {
      if (window.__frequencySave) return;
      var filled = [];
      // Frequency or Apple Passwords filled this value, so there is nothing to ask about.
      window.__frequencySave = {
        noteFill: function (v) { if (v) filled.push(String(v)); },
        // A sign-in window closes itself the moment you're in, and the page isn't told. Frequency asks here first.
        leaving: function () { leaving(); return true; }
      };

      var WATCH_MS = 60000, LEAVE_MS = 10000, STEP_MS = 300;
      var known = new WeakSet();          // password boxes, also after "show password" turns them into text
      var passEl = null, typedName = '', typedText = '';
      var tryAt = 0, tried = null, timer = 0, goneFor = 0;
      var sent = '', sentName = '';

      function post(body) {
        try { window.webkit.messageHandlers.frequencyLoginFields.postMessage(body); } catch (e) {}
      }
      // The real box, also inside a web component.
      function target(e) { var p = e.composedPath ? e.composedPath() : null; return (p && p[0]) || e.target; }
      function isInput(el) { return !!el && el.tagName === 'INPUT'; }
      function isPassword(el) {
        if (!isInput(el)) return false;
        if (el.type === 'password') known.add(el);
        return known.has(el);
      }
      function typeOf(el) { return (el.type || 'text').toLowerCase(); }
      function hintOf(el) {
        return ((el.name || '') + ' ' + (el.id || '') + ' ' + (el.getAttribute('autocomplete') || '') + ' ' +
                (el.placeholder || '') + ' ' + (el.getAttribute('aria-label') || '')).toLowerCase();
      }
      function isText(el) {
        if (!isInput(el) || isPassword(el)) return false;
        var t = typeOf(el);
        if (t !== 'text' && t !== 'email' && t !== 'tel') return false;
        if (el.maxLength === 1) return false;
        return !/one-?time|otp|totp|2fa|mfa|captcha|passcode|verification|search/.test(hintOf(el));
      }
      function isName(el) {
        return isText(el) && (typeOf(el) === 'email' || /user|email|e-mail|login|account|phone|identifier/.test(hintOf(el)));
      }
      function shown(el) {
        if (!el || !el.isConnected || !el.getClientRects().length) return false;
        try { return getComputedStyle(el).visibility !== 'hidden'; } catch (e) { return true; }
      }
      function inputsNear(el, form) {
        if (form && form.elements) return Array.prototype.filter.call(form.elements, isInput);
        if (el && el.form) return Array.prototype.filter.call(el.form.elements, isInput);
        var root = el && el.getRootNode ? el.getRootNode() : document;
        return Array.prototype.slice.call((root.querySelectorAll ? root : document).querySelectorAll('input'));
      }
      // One box: that one. "Old, new, again" and "new, again": the new one.
      function choosePassword(boxes) {
        var full = boxes.filter(function (b) { return !!b.value; });
        if (!full.length) return null;
        var fresh = full.filter(function (b) { return (b.getAttribute('autocomplete') || '').toLowerCase().indexOf('new-password') >= 0; });
        if (fresh.length) return fresh[0];
        if (full.length >= 3) return full[1];
        if (full.length === 2 && full[0].value !== full[1].value) return full[1];
        return full[0];
      }
      function read(form) {
        var list = inputsNear(passEl, form);
        var box = choosePassword(list.filter(isPassword));
        if (!box) return null;
        var at = list.indexOf(box), before = list.slice(0, at).reverse(), after = list.slice(at + 1);
        function first(from, test) {
          for (var i = 0; i < from.length; i++) { if (from[i].value && test(from[i])) return from[i].value; }
          return '';
        }
        function marked(el) { return isText(el) && /username/.test((el.getAttribute('autocomplete') || '').toLowerCase()); }
        // A name is trimmed (a space at the end is never part of it); a password never is.
        var name = first(list, marked) || first(before, isName) || first(after, isName) || typedName ||
                   first(before, function (el) { return isText(el) && shown(el); }) || typedText;
        return { username: String(name).trim(), password: box.value };
      }

      function stop() { tryAt = 0; tried = null; goneFor = 0; if (timer) { clearInterval(timer); timer = 0; } }
      function offer(login) {
        stop();
        if (!login || !login.password) return;
        var key = JSON.stringify([login.username, login.password]);
        if (key === sent) return;         // asked once already on this page
        sent = key;
        if (filled.indexOf(login.password) >= 0) { post({ kind: 'saveSkipped', why: 'filled' }); return; }
        post({ kind: 'submit', site: location.hostname, username: login.username, password: login.password });
      }
      function sendName() {
        var name = typedName.trim();
        if (!name || name === sentName) return;
        sentName = name;
        post({ kind: 'username', site: location.hostname, username: name });
      }
      function boxIsGone() {
        if (shown(passEl)) return false;
        // Drawn again by the page (a wrong password often does that): still there.
        var all = document.querySelectorAll('input[type="password"]');
        for (var i = 0; i < all.length; i++) { if (shown(all[i])) return false; }
        return true;
      }
      function look() {
        if (!tryAt || Date.now() - tryAt > WATCH_MS) return stop();
        if (!boxIsGone()) { goneFor = 0; return; }
        goneFor += 1;
        if (goneFor >= 2) offer(tried);   // twice in a row: not just a flicker while it loads
      }
      function attempt() {
        var login = passEl ? read(null) : null;
        if (!login) { sendName(); return; }
        tried = login; tryAt = Date.now(); goneFor = 0;
        if (!timer) timer = setInterval(look, STEP_MS);
      }

      function noted(e) {
        var el = target(e);
        if (!isInput(el)) return;
        if (isPassword(el)) {
          if (el.value) passEl = el;
          if (e.type === 'input') stop();  // typing again: the last try didn't work
        } else if (isName(el)) { typedName = el.value || ''; }
        else if (isText(el)) { typedText = el.value || ''; }
      }
      window.addEventListener('input', noted, true);
      window.addEventListener('change', noted, true);

      window.addEventListener('submit', function (e) {
        var form = target(e);
        if (!form || !form.elements) return;
        var login = read(form);
        if (login) offer(login); else sendName();
      }, true);

      var NOT_A_SIGN_IN = /\\b(forgot|forgotten|reset|show|hide|reveal|cancel|close|back|help|resend)\\b|\\b(with|using) (google|apple|facebook|microsoft|github|passkey)\\b/i;
      function words(el) {
        return ((el.innerText || el.value || '') + ' ' + (el.getAttribute('aria-label') || '')).trim().slice(0, 80);
      }
      window.addEventListener('click', function (e) {
        var path = e.composedPath ? e.composedPath() : [e.target], button = null;
        for (var i = 0; i < path.length && i < 8; i++) {
          var el = path[i];
          if (!el || !el.tagName) continue;
          var tag = el.tagName;
          if (tag === 'LABEL' || tag === 'SELECT' || tag === 'TEXTAREA') return;
          if (tag === 'INPUT') {
            if (['submit', 'button', 'image'].indexOf(typeOf(el)) < 0) return;
            button = el; break;
          }
          if (tag === 'BUTTON' || (el.getAttribute('role') || '') === 'button') { button = el; break; }
          if (tag === 'A') {
            var href = el.getAttribute('href') || '';
            if (href && href.charAt(0) !== '#' && !/^javascript:/i.test(href)) { stop(); return; } // a link to somewhere else
            button = el; break;
          }
        }
        if (!button) {                     // a plain box dressed up as a button
          var t = path[0];
          try { if (t && t.tagName && getComputedStyle(t).cursor === 'pointer') button = t; } catch (x) {}
        }
        if (!button) return;
        if (NOT_A_SIGN_IN.test(words(button))) { stop(); return; }
        attempt();
      }, true);
      window.addEventListener('keydown', function (e) {
        if (e.key !== 'Enter' || e.isComposing) return;
        var el = target(e);
        if (isPassword(el) || isName(el)) attempt();
      }, true);

      // The page moves on right after a try: that was the sign-in. Later, with the box still there, it was
      // a wrong password and the person just went somewhere else.
      function leaving() {
        if (tryAt && Date.now() - tryAt <= LEAVE_MS) offer(tried); else stop();
      }
      window.addEventListener('pagehide', leaving, true);
    })();
    """
}
