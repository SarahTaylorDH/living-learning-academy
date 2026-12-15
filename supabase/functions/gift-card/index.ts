// Supabase Edge Function: gift-card
// The gift card page (/gift-cards/) calls this. Actions:
//   promo  -> the gift card promotion running now (or null)
//   buy    -> save the card in the database (price and promo are decided there), then build a Square checkout
//   status -> after Square sends the buyer back: check the payment and return the card once it's paid
//   card   -> the printable card (paid cards only)
//   sync   -> safety net (database job every 10 minutes): ask Square whether unpaid card checkouts were paid
// The database sends the gift card emails when a card is marked paid (see the 20261214010000_gift_cards migration).
// Secrets: SQUARE_ACCESS_TOKEN (already set for the checkout function). SUPABASE_URL / keys are provided by Supabase.
// Settings: "Verify JWT" OFF (the public website calls it).

const SQ = 'https://connect.squareup.com/v2';
const SITE = 'https://livinglearningacademy.com';
const SQ_VERSION = '2024-12-18';
const CORS = {
  'Access-Control-Allow-Origin': '*',
  'Access-Control-Allow-Headers': 'authorization, apikey, content-type, x-client-info',
  'Access-Control-Allow-Methods': 'POST, OPTIONS',
};
const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/;

function reply(body: unknown, status = 200) {
  return new Response(JSON.stringify(body), { status, headers: { ...CORS, 'Content-Type': 'application/json' } });
}

function serverKey() {
  const legacy = Deno.env.get('SUPABASE_SERVICE_ROLE_KEY');
  if (legacy) return legacy;
  try { return Object.values(JSON.parse(Deno.env.get('SUPABASE_SECRET_KEYS') || '{}'))[0] as string; } catch { return ''; }
}
function dbHeaders() {
  const key = serverKey();
  const h: Record<string, string> = { apikey: key, 'Content-Type': 'application/json' };
  if (key.startsWith('eyJ')) h.Authorization = `Bearer ${key}`;
  return h;
}
async function db(fn: string, args: Record<string, unknown>) {
  const res = await fetch(`${Deno.env.get('SUPABASE_URL')}/rest/v1/rpc/${fn}`, { method: 'POST', headers: dbHeaders(), body: JSON.stringify(args) });
  const text = await res.text();
  if (!res.ok) throw new Error(`db ${fn}: ${text}`);
  return text ? JSON.parse(text) : null;
}

async function sq(path: string, body?: unknown) {
  const res = await fetch(SQ + path, {
    method: body ? 'POST' : 'GET',
    headers: { Authorization: `Bearer ${(Deno.env.get('SQUARE_ACCESS_TOKEN') || '').trim()}`, 'Square-Version': SQ_VERSION, 'Content-Type': 'application/json' },
    body: body ? JSON.stringify(body) : undefined,
  });
  const json = await res.json();
  if (!res.ok) throw new Error(`square ${path}: ${JSON.stringify(json.errors || json)}`);
  return json;
}

let locationId = '';
async function location() {
  if (locationId) return locationId;
  const r = await sq('/locations');
  const loc = (r.locations || []).find((l: { status: string }) => l.status === 'ACTIVE') || r.locations[0];
  locationId = loc.id;
  return locationId;
}

const money = (c: number) => (c % 100 === 0 ? `$${c / 100}` : `$${(c / 100).toFixed(2)}`);

// Ask Square whether a card's checkout was paid; mark it paid if so.
async function check(id: string, squareOrderId: string) {
  const o = (await sq(`/orders/${squareOrderId}`)).order || {};
  const tenders = (o.tenders || []) as { id: string; payment_id?: string }[];
  const due = o.net_amount_due_money ? o.net_amount_due_money.amount : null;
  if (o.state === 'COMPLETED' || (tenders.length && due === 0)) {
    return await db('gift_card_paid', { p_id: id, p_payment_ids: tenders.map((t) => t.payment_id || t.id) });
  }
  return false;
}

Deno.serve(async (req) => {
  if (req.method === 'OPTIONS') return new Response(null, { status: 204, headers: CORS });
  if (req.method !== 'POST') return reply({ error: 'method' }, 405);
  let p: Record<string, any>;
  try { p = await req.json(); } catch { return reply({ error: 'invalid' }, 400); }
  if (p.website) return reply({ ok: true });  // spam bot filled the hidden field

  try {
    if (p.action === 'promo') return reply({ promo: await db('gift_card_promo', {}) });

    if (p.action === 'sync') {
      const rows = (await db('gift_cards_to_sync', {})) as { id: string; square_order_id: string }[];
      let paid = 0;
      for (const r of rows || []) {
        try { if (await check(r.id, r.square_order_id)) paid++; } catch (e) { console.error('sync', r.id, String(e)); }
      }
      return reply({ checked: (rows || []).length, paid });
    }

    if (p.action === 'status' || p.action === 'card') {
      const id = String(p.id || '');
      if (!UUID.test(id)) return reply({ error: 'invalid' }, 400);
      let card = await db('gift_card_public', { p_id: id });
      if (!card) return reply({ error: 'not_found' }, 404);
      if (p.action === 'status' && card.status === 'pending') {
        const rows = (await db('gift_cards_to_sync', {})) as { id: string; square_order_id: string }[];
        const row = (rows || []).find((r) => r.id === id);
        if (row) { try { await check(row.id, row.square_order_id); } catch (e) { console.error('status', id, String(e)); } }
        card = await db('gift_card_public', { p_id: id });
      }
      return reply({ card });
    }

    // Buy: save the card, then build the Square checkout.
    let g: Record<string, any>;
    try { g = await db('gift_card_create', { p }); } catch (e) {
      console.error(String(e));
      const m = String(e).match(/invalid_value|invalid_fund|recipient_email|send_on/);
      return reply({ error: m ? m[0] : 'invalid' }, 400);
    }
    const loc = await location();
    const lines: Record<string, unknown>[] = [{
      uid: 'card',
      name: `LLA Gift Card ${money(g.value_cents)} for ${g.to_name} (Certificate No. ${g.cert_no})`.slice(0, 500),
      quantity: '1',
      base_price_money: { amount: g.value_cents, currency: 'CAD' },
      applied_discounts: g.price_cents < g.value_cents ? [{ discount_uid: 'promo' }] : undefined,
    }];
    if (g.fund_cents > 0) lines.push({
      name: "Enrollment Fund gift (helps a family who couldn't otherwise afford it; not tax-deductible)",
      quantity: '1',
      base_price_money: { amount: g.fund_cents, currency: 'CAD' },
    });
    const r = await sq('/online-checkout/payment-links', {
      idempotency_key: g.id,
      payment_note: `LLA gift card ${g.id}`,
      pre_populated_data: { buyer_email: g.buyer_email },
      checkout_options: {
        redirect_url: `${SITE}/gift-cards/thanks/?id=${g.id}`,
        merchant_support_email: 'info@livinglearningacademy.com',
        ask_for_shipping_address: false,
        allow_tipping: false,
      },
      order: {
        location_id: loc,
        reference_id: `gift-${g.cert_no}`,
        line_items: lines,
        discounts: g.price_cents < g.value_cents ? [{
          uid: 'promo',
          name: `${g.promo_name || 'Gift card special'} (${Number(g.promo_pct)}% off)`,
          type: 'FIXED_AMOUNT',
          amount_money: { amount: g.value_cents - g.price_cents, currency: 'CAD' },
          scope: 'LINE_ITEM',
        }] : undefined,
      },
    });
    const link = r.payment_link;
    await db('gift_card_set_checkout', { p_id: g.id, p_link_id: link.id, p_square_order: link.order_id || null, p_url: link.url });
    return reply({ id: g.id, checkout_url: link.url, total_cents: g.total_cents });
  } catch (e) {
    console.error(String(e));
    return reply({ error: 'unavailable' }, 502);
  }
});
