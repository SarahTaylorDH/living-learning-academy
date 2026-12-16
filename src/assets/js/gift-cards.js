// Gift cards: the order page (/gift-cards/), the thank-you page (/gift-cards/thanks/)
// and the printable card (/gift-cards/card/). Prices shown here are a preview only:
// the database decides the real price and promotion (see supabase/functions/gift-card).
(function () {
  var cfg = window.LLA_CONFIG || {};
  var FN = (cfg.supabaseUrl || '').replace(/\/$/, '') + '/functions/v1/gift-card';
  var promo = null;

  function money(c) { return c % 100 === 0 ? '$' + (c / 100) : '$' + (c / 100).toFixed(2); }
  function esc(s) { return String(s == null ? '' : s).replace(/[&<>"]/g, function (ch) { return { '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;' }[ch]; }); }
  function call(body) {
    var h = { 'Content-Type': 'application/json' };
    if (cfg.supabaseAnonKey) { h.apikey = cfg.supabaseAnonKey; if (cfg.supabaseAnonKey.indexOf('eyJ') === 0) h.Authorization = 'Bearer ' + cfg.supabaseAnonKey; }
    return fetch(FN, { method: 'POST', headers: h, body: JSON.stringify(body) }).then(function (r) {
      return r.json().catch(function () { return {}; }).then(function (j) { if (!r.ok) { var e = new Error(j.error || 'error'); e.code = j.error; throw e; } return j; });
    });
  }
  function priceFor(valueCents) {
    if (!promo) return valueCents;
    return valueCents - Math.round(valueCents * Number(promo.percent_off) / 100);
  }
  function bcToday() { return new Date(Date.now() - 7 * 3600 * 1000).toISOString().slice(0, 10); }  // BC is UTC-7 all year

  // ---------- The gift card (shared by the thank-you and printable pages) ----------
  var HOLLY = '<symbol id="gc-holly" viewBox="0 0 92 68"><path d="M46 40 C30 30 12 34 4 22 C14 22 14 12 22 10 C24 20 34 16 36 26 C40 22 44 30 46 40Z" fill="#1E7A45" stroke="#0d3f22" stroke-width="1.5"/><path d="M46 40 C62 30 80 34 88 22 C78 22 78 12 70 10 C68 20 58 16 56 26 C52 22 48 30 46 40Z" fill="#145A32" stroke="#0d3f22" stroke-width="1.5"/><circle cx="40" cy="46" r="7" fill="#D7262F" stroke="#7d0c13" stroke-width="1.2"/><circle cx="52" cy="46" r="7" fill="#B3121C" stroke="#7d0c13" stroke-width="1.2"/><circle cx="46" cy="56" r="7" fill="#D7262F" stroke="#7d0c13" stroke-width="1.2"/></symbol>'
    + '<symbol id="gc-orn" viewBox="0 0 30 40"><rect x="11" y="2" width="8" height="6" rx="1" fill="#C9962E"/><circle cx="15" cy="23" r="13"/><circle cx="10" cy="18" r="3" fill="#fff" opacity=".5"/></symbol>';
  function garland() {
    var path = 'M0 8 Q60 44 120 8 Q180 44 240 8 Q300 44 360 8 Q420 44 480 8 Q540 44 600 8 Q660 44 720 8';
    var cols = ['#D7262F', '#C9962E', '#D7262F', '#1E7A45', '#D7262F', '#C9962E'], orn = '';
    for (var i = 0; i < 6; i++) orn += '<use href="#gc-orn" x="' + (47 + i * 120) + '" y="24" width="26" height="36" fill="' + cols[i] + '"/>';
    return '<svg class="gc-card__garland" viewBox="0 0 720 62" preserveAspectRatio="none" aria-hidden="true">'
      + '<path d="' + path + '" stroke="#0d3f22" stroke-width="16" fill="none" stroke-linecap="round"/>'
      + '<path d="' + path + '" stroke="#2f8f55" stroke-width="7" fill="none" stroke-dasharray="3 5"/>'
      + '<path d="' + path.replace(/44/g, '40') + '" stroke="#F2C75C" stroke-width="2" fill="none"/>' + orn + '</svg>';
  }
  function cardHtml(c) {
    var holly = '<svg aria-hidden="true"><use href="#gc-holly"/></svg>';
    return '<svg width="0" height="0" style="position:absolute" aria-hidden="true"><defs>' + HOLLY + '</defs></svg>'
      + '<div class="gc-card">'
      + '<div class="gc-card__top gc-snow"><div class="gc-card__logo" role="img" aria-label="LLA"></div><div class="gc-card__t">LIVING LEARNING ACADEMY<span>Gift Card</span></div></div>'
      + (c.christmas ? garland() + '<div class="gc-card__merry">' + holly + ' Merry Christmas ' + holly + '</div>' : '<div style="height:18px"></div>')
      + '<div class="gc-card__mid"><div class="gc-card__tag">Not another toy.<br>Skills for life.<small>Courses, camps, events and curriculum.</small></div>'
      + '<div class="gc-card__amt"><small>GIFT VALUE</small>' + money(c.value_cents) + '</div></div>'
      + '<div class="gc-card__tf"><div><b>To</b>' + esc(c.to_name) + '</div><div><b>From</b>' + esc(c.from_name) + '</div></div>'
      + (c.message ? '<div class="gc-card__note">“' + esc(c.message) + '”</div>' : '')
      + '<div class="gc-card__code"><div>Gift code<b>' + esc(c.code) + '</b></div><div style="text-align:right">Certificate No.<b style="font-size:18px">' + esc(c.cert_no) + '</b></div></div>'
      + '<div class="gc-card__how"><b>How to use it:</b> choose a course at livinglearningacademy.com and enter the gift code at registration, or email info@livinglearningacademy.com. Any balance left stays on the card for next time.</div>'
      + '<div class="gc-card__fine">No expiry. Good toward LLA courses, events and curriculum, as available. Not redeemable for cash.</div>'
      + '</div>';
  }
  function idFromUrl() { var m = location.search.match(/[?&]id=([0-9a-f-]{36})/); return m ? m[1] : ''; }
  document.addEventListener('click', function (e) { if (e.target.closest('[data-gc="print"]')) window.print(); });

  // Links from the gift card emails: &print=1 prints the card; &share=text opens the phone's text app
  // with a ready-made message (email apps don't reliably allow sms: links inside emails).
  function shareOrPrint(id) {
    if (/[?&]print=1/.test(location.search)) { setTimeout(function () { window.print(); }, 400); return; }
    if (!/[?&]share=text/.test(location.search)) return;
    var link = location.origin + '/gift-cards/card/?id=' + id;
    var msg = '🎁 I got you a gift card to Living Learning Academy! Open it here: ' + link;
    var sms = 'sms:?&body=' + encodeURIComponent(msg);
    var bar = document.createElement('div');
    bar.className = 'gc-share';
    bar.innerHTML = '<p><b>Text this gift card</b></p>'
      + '<a class="gc-pay gc-pay--inline" href="' + esc(sms) + '">Open my text messages</a> '
      + '<button type="button" class="gc-pay gc-pay--inline gc-share__copy">Copy the message</button>'
      + '<p class="gc-share__note" aria-live="polite"></p>';
    slot.parentNode.insertBefore(bar, slot);
    bar.querySelector('.gc-share__copy').addEventListener('click', function () {
      var note = bar.querySelector('.gc-share__note');
      (navigator.clipboard ? navigator.clipboard.writeText(msg) : Promise.reject()).then(function () {
        note.textContent = 'Copied. Paste it into any text or chat.';
      }).catch(function () { note.textContent = msg; });
    });
    if (/Android|iPhone|iPad|iPod/i.test(navigator.userAgent)) location.href = sms;
  }

  // ---------- Printable card page ----------
  var slot = document.getElementById('gc-card-slot');
  if (slot && !document.getElementById('gc-thanks')) {
    var pid = idFromUrl();
    if (!pid) { slot.innerHTML = '<p>This link is missing the gift card number. Please use the link in your email.</p>'; return; }
    call({ action: 'card', id: pid }).then(function (j) {
      if (!j.card || j.card.status !== 'paid') { slot.innerHTML = '<p>We couldn’t find a paid gift card for this link. Questions? Email info@livinglearningacademy.com.</p>'; return; }
      slot.innerHTML = cardHtml(j.card);
      shareOrPrint(pid);
    }).catch(function () { slot.innerHTML = '<p>Sorry, we couldn’t load the gift card. Please try again in a minute.</p>'; });
    return;
  }

  // ---------- Thank-you page ----------
  var thanks = document.getElementById('gc-thanks');
  if (thanks) {
    var tid = idFromUrl(), tries = 0;
    var title = document.querySelector('[data-gc="thanks-title"]'), text = document.querySelector('[data-gc="thanks-text"]');
    var note = document.getElementById('gc-thanks-note');
    if (!tid) { text.textContent = 'Thank you! Your gift card is on its way by email.'; return; }
    var poll = function () {
      call({ action: 'status', id: tid }).then(function (j) {
        var c = j.card || {};
        if (c.status === 'paid') {
          title.textContent = 'Thank you for your gift!';
          text.textContent = c.deliver_to === 'recipient'
            ? 'We’ll email the gift card to ' + c.to_name + ' on the date you chose. A copy is on its way to your inbox.'
            : 'Your gift card is ready, and a copy is on its way to your inbox.';
          document.getElementById('gc-card-slot').innerHTML = cardHtml(c);
          document.getElementById('gc-thanks-actions').hidden = false;
          note.textContent = 'Don’t see the email in a few minutes? Check your spam folder.';
        } else if (++tries < 10) {
          setTimeout(poll, 3000);
        } else {
          text.textContent = 'We haven’t received the payment confirmation yet. If you paid, your gift card will arrive by email shortly. Questions? Email info@livinglearningacademy.com.';
        }
      }).catch(function () { if (++tries < 10) setTimeout(poll, 3000); });
    };
    poll();
    return;
  }

  // ---------- Order page ----------
  var form = document.getElementById('gc-form');
  if (!form) return;
  var err = document.getElementById('gc-error'), pay = document.getElementById('gc-pay');
  var otherBox = document.getElementById('gc-other'), otherAmt = document.getElementById('gc-other-amt');
  var fundBox = document.getElementById('gc-fund-other'), fundAmt = document.getElementById('gc-fund-amt');
  var recip = document.getElementById('gc-recipient'), dateIn = document.getElementById('gc-date');
  dateIn.min = bcToday();

  function valueCents() {
    var v = (form.querySelector('input[name="value"]:checked') || {}).value;
    if (v === 'other') { var n = Number(otherAmt.value); return n >= 100 && n <= 600 && Math.floor(n) === n ? n * 100 : 0; }
    return Number(v || 0) * 100;
  }
  function fundCents() {
    var v = (form.querySelector('input[name="fund"]:checked') || {}).value;
    if (!v || v === '0') return 0;
    if (v === 'other') { var n = Number(fundAmt.value); return n >= 1 && n <= 1000 && Math.floor(n) === n ? n * 100 : 0; }
    return Number(v) * 100;
  }
  function render() {
    [100, 150, 200, 280].forEach(function (v) {
      var el = form.querySelector('[data-pay="' + v + '"]');
      el.innerHTML = promo ? 'You pay <b>' + money(priceFor(v * 100)) + '</b>' : '';
    });
    otherBox.hidden = (form.querySelector('input[name="value"]:checked') || {}).value !== 'other';
    fundBox.hidden = (form.querySelector('input[name="fund"]:checked') || {}).value !== 'other';
    var toRecipient = (form.querySelector('input[name="deliver_to"]:checked') || {}).value === 'recipient';
    recip.hidden = !toRecipient;
    form.recipient_email2.required = toRecipient;
    if (toRecipient && !dateIn.value) dateIn.value = bcToday() <= '2026-12-25' ? '2026-12-25' : bcToday();
    var v = valueCents(), f = fundCents(), price = priceFor(v);
    var q = function (k) { return form.querySelector('[data-sum="' + k + '"]'); };
    q('value').textContent = v ? money(v) : '–';
    q('save-row').hidden = !(promo && v);
    if (promo) { q('save-label').textContent = '🎄 ' + promo.name + ' (' + Number(promo.percent_off) + '% off)'; q('save').textContent = v ? '−' + money(v - price) : ''; }
    q('fund-row').hidden = !f; q('fund').textContent = money(f);
    q('total').textContent = v ? money(price + f) : '–';
    pay.textContent = v ? 'Pay ' + money(price + f) + ' and send my gift card' : 'Pay and send my gift card';
  }
  form.addEventListener('input', render);
  form.addEventListener('change', render);

  call({ action: 'promo' }).then(function (j) {
    promo = j.promo || null;
    if (promo) {
      var pill = document.querySelector('[data-gc="promo-pill"]');
      var end = new Date(promo.ends_at);
      var bc = new Date(end.getTime() - 7 * 3600 * 1000);  // BC is UTC-7 all year
      var endText = ['Jan.', 'Feb.', 'March', 'April', 'May', 'June', 'July', 'Aug.', 'Sept.', 'Oct.', 'Nov.', 'Dec.'][bc.getUTCMonth()] + ' ' + bc.getUTCDate();
      pill.textContent = '🎄 ' + promo.name + ': ' + Number(promo.percent_off) + '% off until ' + endText;
      pill.hidden = false;
      document.querySelector('[data-gc="sub"]').textContent = 'Give the gift of skills for life this Christmas';
      document.querySelector('[data-gc="promo-terms"]').textContent = 'The ' + promo.name + ' applies to gift cards bought by ' + endText + ', ' + bc.getUTCFullYear() + ', and can’t be combined with other offers on that purchase. ';
    }
    render();
  }).catch(render);
  render();

  function showError(msg, field) {
    err.textContent = msg; err.hidden = false;
    (field || err).scrollIntoView({ behavior: 'smooth', block: 'center' });
    if (field) field.focus();
  }
  form.addEventListener('submit', function (e) {
    e.preventDefault();
    err.hidden = true;
    var fd = new FormData(form), v = valueCents(), f = fundCents();
    var get = function (k) { return String(fd.get(k) || '').trim(); };
    if (!v) return showError('Please choose an amount between $100 and $600.', otherAmt);
    if (!get('to_name')) return showError('Please add who the gift card is for.', form.to_name);
    if (!get('from_name')) return showError('Please add who it’s from.', form.from_name);
    var toRecipient = get('deliver_to') === 'recipient';
    var emailOk = function (s) { return /^[^@\s]+@[^@\s]+\.[^@\s]+$/.test(s); };
    // Confirm-email checks, same as registration (capitals don't matter).
    var sameEmail = function (a, b) { return get(a).toLowerCase() === get(b).toLowerCase(); };
    var NO_MATCH = 'The two email addresses don\'t match.';
    if (toRecipient && !emailOk(get('recipient_email'))) return showError('Please add the recipient’s email address.', form.recipient_email);
    if (toRecipient && !sameEmail('recipient_email', 'recipient_email2')) return showError(NO_MATCH, form.recipient_email2);
    if (!get('buyer_name')) return showError('Please add your name.', form.buyer_name);
    if (!emailOk(get('buyer_email'))) return showError('Please add your email address, so we can send you the gift card.', form.buyer_email);
    if (!sameEmail('buyer_email', 'buyer_email2')) return showError(NO_MATCH, form.buyer_email2);
    if ((form.querySelector('input[name="fund"]:checked') || {}).value === 'other' && !f) return showError('Please enter a whole-dollar gift amount, or choose “Not this time”.', fundAmt);
    pay.disabled = true; pay.textContent = 'Taking you to secure payment…';
    call({
      value: v / 100, fund: f / 100, website: get('website'),
      to_name: get('to_name'), from_name: get('from_name'), message: get('message'),
      deliver_to: toRecipient ? 'recipient' : 'buyer', recipient_email: toRecipient ? get('recipient_email') : '',
      send_on: toRecipient ? get('send_on') : '', buyer_name: get('buyer_name'), buyer_email: get('buyer_email'),
    }).then(function (j) {
      if (j.checkout_url) { location.href = j.checkout_url; return; }
      throw new Error('no_checkout');
    }).catch(function (e2) {
      pay.disabled = false; render();
      var map = { send_on: 'Please choose a send date from today to one year from now.', recipient_email: 'Please add the recipient’s email address.', invalid_value: 'Please choose an amount between $100 and $600.' };
      showError(map[e2.code] || 'Sorry, we couldn’t start the payment. Please try again, or email info@livinglearningacademy.com.');
    });
  });
})();
