/* Human Percentile: ten istý web na doméne humanpercentile.com – angličtina predvolene a vlastná značka.
   Na porovnajsa.sk sa nič nedeje. */
(function () {
  if (!/(^|\.)humanpercentile\.com$/i.test(location.hostname)) return;
  window.HP = true;
  try { if (!localStorage.getItem('hb-lang')) localStorage.setItem('hb-lang', '"en"'); } catch (e) {}

  var RULES = [
    [/porovnajsa\.sk/gi, 'humanpercentile.com'],
    [/Porovnaj sa/g, 'Human Percentile'],
    [/Porovnaj%20sa/g, 'Human%20Percentile'],
    [/Porovnej se/g, 'Human Percentile']
  ];
  var SOCIAL = /^https?:\/\/(www\.)?(facebook|instagram|tiktok|youtube)\.com\//i;
  function fix(s) {
    if (typeof s !== 'string' || !s) return s;
    for (var i = 0; i < RULES.length; i++) s = s.replace(RULES[i][0], RULES[i][1]);
    return s;
  }
  window.HP_FIX = fix;

  /* obrázky na zdieľanie kreslené do canvasu */
  try {
    var P = CanvasRenderingContext2D.prototype;
    ['fillText', 'strokeText', 'measureText'].forEach(function (m) {
      var o = P[m];
      P[m] = function (t) { var a = Array.prototype.slice.call(arguments); a[0] = fix(String(t)); return o.apply(this, a); };
    });
  } catch (e) {}

  /* zdieľanie a kopírovanie textu */
  try {
    if (navigator.share) {
      var sh = navigator.share.bind(navigator);
      navigator.share = function (d) { d = Object.assign({}, d); if (d.title) d.title = fix(d.title); if (d.text) d.text = fix(d.text); return sh(d); };
    }
  } catch (e) {}
  try {
    if (navigator.clipboard && navigator.clipboard.writeText) {
      var wt = navigator.clipboard.writeText.bind(navigator.clipboard);
      navigator.clipboard.writeText = function (t) { return wt(fix(t)); };
    }
  } catch (e) {}
  try {
    var wo = window.open;
    window.open = function (u) { var a = Array.prototype.slice.call(arguments); if (typeof u === 'string' && !SOCIAL.test(u)) a[0] = fix(u); return wo.apply(window, a); };
  } catch (e) {}

  /* texty na stránke – s malým oneskorením, aby najprv prebehol preklad */
  var ATTR = ['title', 'placeholder', 'aria-label', 'alt', 'content'];
  function fixEl(el) {
    if (el.nodeType !== 1) return;
    for (var i = 0; i < ATTR.length; i++) {
      var v = el.getAttribute && el.getAttribute(ATTR[i]);
      if (v && /orovna|Porovnej/.test(v)) { var n = fix(v); if (n !== v) el.setAttribute(ATTR[i], n); }
    }
    if (el.tagName === 'A') {
      var h = el.getAttribute('href') || '';
      if (/^(mailto:|sms:|https:\/\/(wa\.me|api\.whatsapp|twitter\.com|x\.com|t\.me|www\.facebook\.com\/sharer|m\.me))/i.test(h)) {
        var nh = fix(h); if (nh !== h) el.setAttribute('href', nh);
      }
    }
  }
  function walk(root) {
    if (!root) return;
    if (root.nodeType === 3) { var t = root.nodeValue; if (/orovna|Porovnej/.test(t)) { var n = fix(t); if (n !== t) root.nodeValue = n; } return; }
    if (root.nodeType !== 1 && root.nodeType !== 9) return;
    if (root.nodeType === 1) { if (/^(SCRIPT|STYLE)$/.test(root.tagName)) return; fixEl(root); }
    var tw = document.createTreeWalker(root, 5, null), node;
    while ((node = tw.nextNode())) {
      if (node.nodeType === 3) {
        var p = node.parentNode; if (p && /^(SCRIPT|STYLE)$/.test(p.tagName)) continue;
        var tv = node.nodeValue; if (/orovna|Porovnej/.test(tv)) { var nv = fix(tv); if (nv !== tv) node.nodeValue = nv; }
      } else fixEl(node);
    }
  }
  var timer = 0, pending = [];
  function schedule(n) { pending.push(n); if (!timer) timer = setTimeout(flush, 60); }
  function flush() {
    timer = 0; var list = pending; pending = [];
    if (list.length > 200) walk(document.body); else list.forEach(function (n) { walk(n.nodeType === 3 ? n : n); });
    var t = document.title, nt = fix(t); if (nt !== t) document.title = nt;
  }
  function start() {
    walk(document.documentElement); flush();
    new MutationObserver(function (ms) {
      ms.forEach(function (m) {
        if (m.type === 'characterData') schedule(m.target);
        else if (m.type === 'attributes') schedule(m.target);
        else m.addedNodes.forEach(function (n) { schedule(n); });
      });
    }).observe(document.documentElement, { childList: true, subtree: true, characterData: true, attributes: true, attributeFilter: ATTR.concat(['href']) });
  }
  if (document.readyState === 'loading') document.addEventListener('DOMContentLoaded', start); else start();
})();
