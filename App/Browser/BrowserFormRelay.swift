import Foundation
import WebKit

/// A login field the page reported. Coordinates are CSS points from the top of the page view.
struct BrowserLoginField: Codable, Hashable, Identifiable {
    let id: String
    let kind: String
    let x: Double
    let y: Double
    let width: Double
    let height: Double
    let value: String
    /// The box's `autocomplete` attribute ("new-password", "one-time-code", …). Never a value.
    let autocomplete: String

    var isPassword: Bool { kind == "password" }

    init?(dict: [String: Any]) {
        guard let id = dict["id"] as? String, let kind = dict["kind"] as? String,
              let x = (dict["x"] as? NSNumber)?.doubleValue,
              let y = (dict["y"] as? NSNumber)?.doubleValue,
              let width = (dict["width"] as? NSNumber)?.doubleValue,
              let height = (dict["height"] as? NSNumber)?.doubleValue else { return nil }
        self.id = id
        self.kind = kind
        self.x = x
        self.y = y
        self.width = width
        self.height = height
        self.value = dict["value"] as? String ?? ""
        self.autocomplete = dict["autocomplete"] as? String ?? ""
    }
}

/// A small message relay injected into browser tabs. It reports only login and one-time-code
/// fields (position, kind, a few attributes), the page's chosen favicon, and whether a media
/// element is playing. It never reads the rest of the page.
///
/// Asking "Save this login?" is `BrowserSaveCapture`, which reports through this relay too.
///
/// It also gives `SystemAutoFill` three helpers (`__frequencyBridgeSet`, `__frequencyBridgeSpread`,
/// `__frequencyBridgeFocus`) so a value typed or AutoFilled into the native field lands in the web box.
final class BrowserFormRelay: NSObject, WKScriptMessageHandler {
    static let name = "frequencyLoginFields"
    static let worldName = "frequencyLoginFields"
    static let world = WKContentWorld.world(name: worldName)

    /// What `BrowserSaveCapture` sends, from the page or a frame in it.
    static let saveKinds: Set<String> = ["submit", "username", "saveSkipped"]

    var onMessage: (([String: Any], WKWebView?) -> Void)?

    func userContentController(_ ucc: WKUserContentController, didReceive message: WKScriptMessage) {
        guard var body = message.body as? [String: Any] else { return }
        let kind = body["kind"] as? String ?? ""
        if BrowserFormRelay.saveKinds.contains(kind) {
            // Who is asking comes from WebKit, never from what the page's script says.
            let host = message.frameInfo.securityOrigin.host
            if !host.isEmpty { body["site"] = host }
        } else if !message.frameInfo.isMainFrame {
            return // boxes are only reported for the page itself: their place in a frame would be wrong
        }
        onMessage?(body, message.webView)
    }

    static let script = WKUserScript(source: """
    (function () {
      if (window.__frequencyLoginFields) return;
      window.__frequencyLoginFields = true;
      var n = 0, lastFocus = 0, lastEl = null, lastHadValue = false, offerActive = false;
      // The box Frequency just handed focus back to from its native AutoFill field. Its next focus
      // events are ours, not the person's, so they must not open the native field again.
      var suppressEl = null, suppressAt = 0;
      // When the mouse last went down in the page. A focus that follows within half a second is
      // the person clicking a box (a click on a <label> focuses its box, so only the time is used).
      var lastPointer = 0, pointerTarget = null, pointerX = 0, pointerY = 0;
      // Was the last press on this box: the box itself, its <label>, or a point inside its outline
      // (sites lay a decorative layer over the box and focus it from a script)?
      function pointerWasOn(el) {
        var t = pointerTarget;
        if (t === el) return true;
        try {
          var label = t && t.closest ? t.closest('label') : null;
          if (label && (label.control === el || label.contains(el))) return true;
          var r = el.getBoundingClientRect();
          return pointerX >= r.left - 2 && pointerX <= r.right + 2 && pointerY >= r.top - 2 && pointerY <= r.bottom + 2;
        } catch (e) { return false; }
      }
      var CODE_HINT = /one-?time|otp|totp|2fa|mfa|two.?factor|verif|passcode|security.?code|auth.?code|sms.?code|\\bpin\\b|code|token/;

      function isPassword(el) {
        return el && el.tagName === 'INPUT' && el.type === 'password';
      }
      function isUser(el) {
        if (!el || el.tagName !== 'INPUT' || isPassword(el)) return false;
        var t = (el.type || 'text').toLowerCase();
        if (t !== 'text' && t !== 'email' && t !== 'tel') return false;
        var hint = ((el.name || '') + ' ' + (el.id || '') + ' ' + (el.getAttribute('autocomplete') || '') + ' ' + (el.placeholder || '')).toLowerCase();
        return /user|email|login|account|phone|username/.test(hint) || t === 'email';
      }
      function textLike(el) {
        if (!el || el.tagName !== 'INPUT') return false;
        var t = (el.getAttribute('type') || 'text').toLowerCase();
        return t === 'text' || t === 'tel' || t === 'number' || t === 'search';
      }
      function hintOf(el) {
        return ((el.name || '') + ' ' + (el.id || '') + ' ' + (el.getAttribute('autocomplete') || '') + ' ' +
                (el.placeholder || '') + ' ' + (el.getAttribute('aria-label') || '')).toLowerCase();
      }
      // A row of 4–8 single-character boxes (a "6 boxes" code input), in page order.
      function splitBoxes(el) {
        if (!textLike(el) || el.maxLength !== 1) return null;
        var p = el.parentElement;
        for (var depth = 0; p && depth < 4; depth++, p = p.parentElement) {
          var inputs = p.getElementsByTagName('input'), boxes = [], ok = true;
          for (var i = 0; i < inputs.length; i++) {
            var b = inputs[i];
            if (b.type === 'hidden') continue;
            if (!textLike(b) || b.maxLength !== 1) { ok = false; break; }
            boxes.push(b);
          }
          if (!ok) return null;
          if (boxes.length >= 4 && boxes.length <= 8) return boxes;
          if (boxes.length > 8) return null;
        }
        return null;
      }
      function codeLike(el) {
        if (!textLike(el)) return false;
        if ((el.getAttribute('autocomplete') || '').toLowerCase().indexOf('one-time-code') >= 0) return true;
        return CODE_HINT.test(hintOf(el)) || !!splitBoxes(el);
      }
      function attrs(el, split) {
        return { type: (el.getAttribute('type') || 'text').toLowerCase(),
                 autocomplete: el.getAttribute('autocomplete') || '', name: el.name || '', id: el.id || '',
                 placeholder: el.placeholder || '', ariaLabel: el.getAttribute('aria-label') || '',
                 inputMode: el.getAttribute('inputmode') || '', maxLength: el.maxLength > 0 ? el.maxLength : 0,
                 splitCount: split || 0 };
      }
      function mark(el) {
        if (!el.dataset.frequencyFieldId) el.dataset.frequencyFieldId = 'f' + (++n);
        return el.dataset.frequencyFieldId;
      }
      function visibleRect(el, kind) {
        var r = el.getBoundingClientRect();
        if (r.width <= 0 || r.height <= 0 || r.bottom <= 0 || r.right <= 0) return null;
        return { id: mark(el), kind: kind || (isPassword(el) ? 'password' : 'user'),
                 x: r.left, y: r.top, width: r.width, height: r.height, value: el.value || '',
                 autocomplete: el.getAttribute('autocomplete') || '' };
      }
      function fieldsIn(el) {
        var form = el && el.form ? el.form : document;
        var list = [];
        var inputs = form.getElementsByTagName('input');
        for (var i = 0; i < inputs.length; i++) {
          var input = inputs[i];
          if (isPassword(input) || (isUser(input) && input.maxLength !== 1)) {
            var r = visibleRect(input);
            if (r) list.push(r);
          }
        }
        if (!list.length) {
          var selfRect = visibleRect(el);
          if (selfRect) list.push(selfRect);
        }
        return list;
      }
      function post(body) {
        if (window.webkit && window.webkit.messageHandlers.frequencyLoginFields) {
          window.webkit.messageHandlers.frequencyLoginFields.postMessage(body);
        }
      }
      function focus(el, type) {
        if (!el || el.tagName !== 'INPUT') return;
        if (el === suppressEl) {
          if (type !== 'click') return;
          suppressEl = null;
        }
        var login = isPassword(el) || isUser(el);
        var code = !isPassword(el) && codeLike(el);
        if (!login && !code) return;
        var now = Date.now();
        var hadValue = !!(el.value && el.value.length);
        if (type === 'input' && el === lastEl && hadValue === lastHadValue && now - lastFocus < 450) return;
        if (now - lastFocus < 250 && el === lastEl && type !== 'input') return;
        lastFocus = now;
        lastEl = el;
        lastHadValue = hadValue;
        offerActive = true;
        var byPointer = type === 'click' || (now - lastPointer < 500 && pointerWasOn(el));
        if (login) {
          post({ kind: 'focus', site: location.hostname, trigger: type, byPointer: byPointer, active: mark(el),
                 fields: fieldsIn(el), attrs: attrs(el, 0) });
          return;
        }
        var boxes = splitBoxes(el), rects = [];
        (boxes || [el]).forEach(function (b) { var r = visibleRect(b, 'code'); if (r) rects.push(r); });
        if (!rects.length) return;
        post({ kind: 'code', site: location.hostname, trigger: type, byPointer: byPointer, active: mark(el),
               fields: rects, attrs: attrs(el, boxes ? boxes.length : 0) });
      }
      // A press anywhere that is not a login or code box: Frequency's own saved-login list closes
      // (it used to stay until the page scrolled).
      document.addEventListener('pointerdown', function (e) {
        lastPointer = Date.now(); pointerTarget = e.target; pointerX = e.clientX; pointerY = e.clientY;
        if (!offerActive) return;
        var t = e.target;
        if (t && t.tagName === 'INPUT' && (isPassword(t) || isUser(t) || codeLike(t))) return;
        post({ kind: 'away' });
      }, true);
      document.addEventListener('focusout', function (e) {
        if (e.target === suppressEl && Date.now() - suppressAt > 400) suppressEl = null;
      }, true);
      ['focusin', 'click', 'input'].forEach(function (event) {
        document.addEventListener(event, function (e) { focus(e.target, event); }, true);
      });
      window.addEventListener('scroll', function () {
        if (!offerActive) return;
        offerActive = false;
        post({ kind: 'dismiss' });
      }, { passive: true, capture: true });
      window.addEventListener('resize', function () {
        if (!offerActive) return;
        offerActive = false;
        post({ kind: 'dismiss' });
      }, { passive: true });

      var lastFavicon = '';
      function favicon() {
        var link = document.querySelector('link[rel~="icon"]');
        var href = link && link.href ? link.href : new URL('/favicon.ico', location.href).href;
        if (href === lastFavicon) return;
        lastFavicon = href;
        post({ kind: 'favicon', site: location.hostname, href: href });
      }
      favicon();
      document.addEventListener('DOMContentLoaded', favicon, true);

      var sound = false, soundTimer = 0;
      function hasActiveMedia(list) {
        for (var i = 0; i < list.length; i++) {
          var m = list[i];
          try { if (!m.paused && !m.ended && !m.muted && m.volume > 0) return true; } catch (e) {}
        }
        return false;
      }
      function checkSound() {
        var on = hasActiveMedia(document.getElementsByTagName('video'))
              || hasActiveMedia(document.getElementsByTagName('audio'));
        if (on !== sound) { sound = on; post({ kind: 'audio', playing: on }); }
        if (sound && !soundTimer) {
          soundTimer = setInterval(checkSound, 1500);
        } else if (!sound && soundTimer) {
          clearInterval(soundTimer);
          soundTimer = 0;
        }
      }
      ['play', 'playing', 'pause', 'volumechange', 'ended', 'emptied', 'abort'].forEach(function (event) {
        document.addEventListener(event, checkSound, true);
      });
      checkSound();

      function set(id, value) {
        var el = document.querySelector('[data-frequency-field-id="' + id + '"]');
        if (!el) return false;
        var proto = el.tagName === 'TEXTAREA' ? HTMLTextAreaElement.prototype : HTMLInputElement.prototype;
        var setter = Object.getOwnPropertyDescriptor(proto, 'value');
        if (setter && setter.set) setter.set.call(el, value); else el.value = value;
        el.dispatchEvent(new Event('input', { bubbles: true }));
        el.dispatchEvent(new Event('change', { bubbles: true }));
        return true;
      }
      // Tells BrowserSaveCapture that this value was filled, not typed: no "Save this login?" for it.
      function noteFill(value) { if (window.__frequencySave) window.__frequencySave.noteFill(value); }
      window.__frequencyFillLogin = function (items) {
        var ok = false;
        for (var i = 0; i < items.length; i++) {
          if (set(items[i][0], items[i][1])) { ok = true; noteFill(items[i][1]); }
        }
        return ok;
      };

      // ---- Native AutoFill bridge (SystemAutoFill.swift) ----
      function byID(id) { return document.querySelector('[data-frequency-field-id="' + id + '"]'); }
      // markFilled: the value came from macOS AutoFill, so don't offer to save it in Frequency too.
      window.__frequencyBridgeSet = function (id, value, markFilled) {
        var ok = set(id, value);
        if (ok && markFilled) noteFill(value);
        return ok;
      };
      window.__frequencyBridgeSpread = function (ids, chars) {
        var ok = false;
        for (var i = 0; i < ids.length; i++) { if (set(ids[i], chars[i] || '')) ok = true; }
        return ok;
      };
      function nextFocusable(el) {
        var all = document.querySelectorAll('input,select,textarea,button,a[href],[tabindex]');
        var seen = false;
        for (var i = 0; i < all.length; i++) {
          var c = all[i];
          if (c === el) { seen = true; continue; }
          if (!seen || c.disabled || c.tabIndex < 0 || c.type === 'hidden') continue;
          var r = c.getBoundingClientRect();
          if (r.width > 0 && r.height > 0) return c;
        }
        return null;
      }
      // Quiet the box before the web view takes the keyboard back, so its focus event is ignored.
      window.__frequencyBridgeQuiet = function (id) {
        var el = byID(id);
        suppressEl = el; suppressAt = Date.now(); offerActive = false;
        return !!el;
      };
      // mode: 'stay' (keep typing in the box), 'next' (Tab), 'submit' (the person pressed Return).
      window.__frequencyBridgeFocus = function (id, mode) {
        var el = byID(id);
        if (!el) return false;
        suppressEl = el; suppressAt = Date.now(); offerActive = false;
        try { el.focus({ preventScroll: true }); } catch (e) { el.focus(); }
        try { var len = (el.value || '').length; el.setSelectionRange(len, len); } catch (e) {}
        if (mode === 'next') {
          var nx = nextFocusable(el);
          if (nx) nx.focus();
        } else if (mode === 'submit') {
          // Return was pressed by the person, so do what Return does in a web box: the page's own
          // key handler first, then the form's normal submit if the page didn't stop it.
          var init = { key: 'Enter', code: 'Enter', keyCode: 13, which: 13, bubbles: true, cancelable: true };
          var go = el.dispatchEvent(new KeyboardEvent('keydown', init));
          el.dispatchEvent(new KeyboardEvent('keyup', init));
          if (go && el.form) {
            if (el.form.requestSubmit) el.form.requestSubmit(); else el.form.submit();
          }
        }
        return true;
      };
    })();
    """, injectionTime: .atDocumentEnd, forMainFrameOnly: true, in: world)
}
