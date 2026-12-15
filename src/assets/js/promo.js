// Gift card promotion: a festive banner on every page, and a one-time pop-up on the home page (computers only).
// Shows only while a promotion is running in the database (public.promotions), so it switches itself off
// when the promo ends. Wording comes from the promotion's name, percent and end date.
(function () {
  var cfg = window.LLA_CONFIG || {};
  if (!cfg.supabaseUrl || /^\/gift-cards\//.test(location.pathname)) return;
  var KEY = 'lla-promo', now = Date.now();

  function getPromo() {
    try {
      var c = JSON.parse(sessionStorage.getItem(KEY) || 'null');
      if (c && now - c.at < 30 * 60 * 1000) return Promise.resolve(c.promo);
    } catch (e) { /* ignore */ }
    return fetch(cfg.supabaseUrl.replace(/\/$/, '') + '/functions/v1/gift-card', {
      method: 'POST', headers: { 'Content-Type': 'application/json' }, body: '{"action":"promo"}',
    }).then(function (r) { return r.json(); }).then(function (j) {
      try { sessionStorage.setItem(KEY, JSON.stringify({ at: now, promo: j.promo || null })); } catch (e) { /* ignore */ }
      return j.promo || null;
    });
  }
  function endText(p) {
    var bc = new Date(new Date(p.ends_at).getTime() - 7 * 3600 * 1000);  // BC is UTC-7 all year
    return ['Jan.', 'Feb.', 'March', 'April', 'May', 'June', 'July', 'Aug.', 'Sept.', 'Oct.', 'Nov.', 'Dec.'][bc.getUTCMonth()] + ' ' + bc.getUTCDate();
  }
  function esc(s) { return String(s).replace(/[&<>"]/g, function (ch) { return { '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;' }[ch]; }); }

  var CSS = ''
    + '.lla-promo{background-color:#B3121C;background-image:radial-gradient(rgba(255,255,255,.4) 1.3px,transparent 1.7px),radial-gradient(rgba(255,255,255,.22) 1px,transparent 1.4px);background-size:38px 38px,23px 23px;background-position:0 0,11px 14px;color:#fff;font:700 14px/1.35 Arial,Helvetica,sans-serif;padding:9px 14px;display:flex;justify-content:center;align-items:center;gap:10px 12px;flex-wrap:wrap;border-bottom:4px solid #145A32;text-align:center}'
    + '.lla-promo__tag{background:#F2C75C;color:#B3121C;font-size:11px;letter-spacing:.08em;padding:3px 8px;border-radius:4px;white-space:nowrap}'
    + '.lla-promo b{color:#F2C75C}'
    + '.lla-promo__btn{background:#F2C75C;color:#B3121C!important;padding:6px 14px;border-radius:18px;text-decoration:none;white-space:nowrap;box-shadow:0 2px 0 #9b7414}'
    + '.lla-promo__short{display:none}'
    + '@media (max-width:700px){.lla-promo{font-size:13px;padding:7px 10px;gap:6px 10px}.lla-promo__long,.lla-promo__tag,.lla-promo__tree{display:none}.lla-promo__short{display:inline}.lla-promo__btn{padding:4px 11px}}'
    + '.lla-pop{position:fixed;inset:0;z-index:1000;background:rgba(10,20,40,.55);display:flex;align-items:center;justify-content:center;padding:20px}'
    + '.lla-pop__box{position:relative;width:min(460px,100%);background:#FFFDF7;border:3px solid #C9962E;border-radius:12px;overflow:hidden;box-shadow:0 10px 40px rgba(0,0,0,.3);text-align:center;font-family:Arial,Helvetica,sans-serif}'
    + '.lla-pop__hd{background-color:#145A32;background-image:radial-gradient(rgba(255,255,255,.4) 1.3px,transparent 1.7px);background-size:38px 38px;color:#fff;padding:24px 28px 18px}'
    + '.lla-pop__hd h2{margin:0;font:700 32px/1.15 Georgia,serif;color:#fff}'
    + '.lla-pop__hd p{margin:6px 0 0;font:italic 17px/1.4 Georgia,serif;color:#F2C75C}'
    + '.lla-pop__bd{padding:18px 28px 22px}.lla-pop__bd p{margin:0 0 10px;font-size:16px;line-height:1.5;color:#333}'
    + '.lla-pop__deal{font-weight:700;color:#B3121C!important;font-size:17px!important}'
    + '.lla-pop__go{display:inline-block;background:#B3121C;color:#fff!important;font-weight:700;font-size:16px;padding:12px 26px;border-radius:26px;text-decoration:none;box-shadow:0 3px 0 #7d0c13;margin-top:4px}'
    + '.lla-pop__later{display:block;margin:12px auto 0;background:none;border:0;color:#666;font-size:14px;cursor:pointer;text-decoration:underline}'
    + '.lla-pop__x{position:absolute;top:6px;right:12px;background:none;border:0;color:#fff;font-size:26px;line-height:1;cursor:pointer}';

  getPromo().then(function (p) {
    if (!p) return;
    var style = document.createElement('style'); style.textContent = CSS; document.head.appendChild(style);
    var name = esc(p.name), pct = Number(p.percent_off), end = endText(p);
    var text = String(p.banner_text || ''), m = text.match(/^([^.!?]+[.!?])\s*(.*)$/);
    var long = m ? '<b>' + esc(m[1]) + '</b> ' + esc(m[2]) : esc(text);

    var bar = document.createElement('div');
    bar.className = 'lla-promo';
    bar.setAttribute('role', 'region'); bar.setAttribute('aria-label', p.name);
    bar.innerHTML = '<span class="lla-promo__tree" aria-hidden="true">🎄</span><span class="lla-promo__tag">' + name.toUpperCase() + '</span>'
      + '<span class="lla-promo__long">' + long + '</span>'
      + '<span class="lla-promo__short"><b>' + name + ':</b> gift cards ' + pct + '% off until ' + end + '</span>'
      + '<a class="lla-promo__btn" href="/gift-cards/">🎁 Give a gift card</a>';
    var header = document.querySelector('.site-header');
    if (header) header.parentNode.insertBefore(bar, header); else document.body.insertBefore(bar, document.body.firstChild);

    // Home page pop-up: computers only, once per promotion.
    var seenKey = 'lla-promo-popup-' + p.id;
    var seen = false; try { seen = !!localStorage.getItem(seenKey); } catch (e) { /* ignore */ }
    if (location.pathname !== '/' || seen || !window.matchMedia('(min-width: 900px)').matches) return;
    setTimeout(function () {
      var pop = document.createElement('div');
      pop.className = 'lla-pop';
      pop.innerHTML = '<div class="lla-pop__box" role="dialog" aria-modal="true" aria-labelledby="lla-pop-title">'
        + '<button type="button" class="lla-pop__x" aria-label="Close">×</button>'
        + '<div class="lla-pop__hd"><h2 id="lla-pop-title">🎁 Not another toy</h2><p>Give the gift of skills for life this Christmas</p></div>'
        + '<div class="lla-pop__bd"><p>Use it toward any LLA course, camp, event or curriculum. No expiry.</p>'
        + '<p class="lla-pop__deal">' + name + ': save ' + pct + '% until ' + end + '</p>'
        + '<a class="lla-pop__go" href="/gift-cards/">Give a gift card</a>'
        + '<button type="button" class="lla-pop__later">Maybe later</button></div></div>';
      function close() { pop.remove(); document.removeEventListener('keydown', onKey); }
      function onKey(e) { if (e.key === 'Escape') close(); }
      pop.addEventListener('click', function (e) { if (e.target === pop || e.target.closest('.lla-pop__x, .lla-pop__later')) close(); });
      document.addEventListener('keydown', onKey);
      document.body.appendChild(pop);
      try { localStorage.setItem(seenKey, '1'); } catch (e) { /* ignore */ }
      pop.querySelector('.lla-pop__go').focus();
    }, 4000);
  }).catch(function () { /* no banner if the promo can't be loaded */ });
})();
