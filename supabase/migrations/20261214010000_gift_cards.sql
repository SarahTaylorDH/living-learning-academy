-- LLA gift cards, Phase 1: sell gift cards online (card payment through Square).
--
--   * promotions: limited-time offers for gift cards (name, % off, start, end, banner text).
--     A new promo (e.g. Boxing Day) is one new row: no code changes.
--   * gift_cards: one row per card. Random redemption code (LLA-XXXX-XXXX, never sequential)
--     plus a sequential certificate number for staff. Price and promo are decided here, never by the browser.
--   * When Square reports the payment (trigger on square_events, plus the gift-card function's checks),
--     the card is marked paid, its balance is set, and the emails go out:
--       buyer:     the gift card with a printable link (or a receipt if it goes to the recipient later)
--       recipient: the gift card, on the date the buyer chose (daily job at 8 am BC time)
--       staff:     a sale alert to the usual staff addresses
--   * gift_cards_overview: the staff list (Supabase Table Editor). Redemption at registration is Phase 2;
--     until then staff apply gift cards by hand and lower balance_cents.
-- Ran in Supabase on Dec 14, 2026. Safe to run more than once.

create extension if not exists pgcrypto with schema extensions;

create table if not exists public.promotions (
  id          text primary key,
  name        text not null,
  percent_off numeric(5,2) not null check (percent_off > 0 and percent_off < 100),
  applies_to  text not null default 'gift_cards' check (applies_to in ('gift_cards')),
  starts_at   timestamptz not null,
  ends_at     timestamptz not null,
  banner_text text,
  active      boolean not null default true,
  created_at  timestamptz not null default now()
);
alter table public.promotions enable row level security;

-- BC time is UTC-7 all year.
insert into public.promotions (id, name, percent_off, starts_at, ends_at, banner_text)
values ('christmas-2026', 'Christmas Special', 10, '2026-12-14 00:00:00-07', '2026-12-24 23:59:59-07',
        'Not another toy. Give the gift of skills for life. 10% off LLA gift cards until Dec. 24.')
on conflict (id) do nothing;

create sequence if not exists public.gift_card_cert_seq start 1043;

create table if not exists public.gift_cards (
  id                   uuid primary key default gen_random_uuid(),
  cert_no              bigint not null unique default nextval('public.gift_card_cert_seq'),
  code                 text not null unique,
  status               text not null default 'pending' check (status in ('pending', 'paid', 'cancelled')),
  value_cents          int  not null check (value_cents between 10000 and 60000),
  promo_id             text references public.promotions (id),
  promo_pct            numeric(5,2) not null default 0,
  price_cents          int  not null check (price_cents > 0),
  fund_cents           int  not null default 0 check (fund_cents between 0 and 100000),
  total_cents          int  not null,
  balance_cents        int  not null default 0 check (balance_cents >= 0),
  buyer_name           text not null check (char_length(buyer_name) between 1 and 120),
  buyer_email          text not null check (char_length(buyer_email) <= 200 and buyer_email ~* '^[^@\s]+@[^@\s]+\.[^@\s]+$'),
  to_name              text not null check (char_length(to_name) between 1 and 80),
  from_name            text not null check (char_length(from_name) between 1 and 80),
  message              text check (char_length(message) <= 300),
  deliver_to           text not null default 'buyer' check (deliver_to in ('buyer', 'recipient')),
  recipient_email      text check (recipient_email is null or (char_length(recipient_email) <= 200 and recipient_email ~* '^[^@\s]+@[^@\s]+\.[^@\s]+$')),
  send_on              date,
  square_link_id       text,
  square_order_id      text,
  checkout_url         text,
  square_payment_ids   text[] not null default '{}',
  paid_at              timestamptz,
  buyer_emailed_at     timestamptz,
  recipient_emailed_at timestamptz,
  staff_note           text,
  created_at           timestamptz not null default now()
);
alter table public.gift_cards enable row level security;
revoke all on public.gift_cards, public.promotions from anon, authenticated;
revoke all on sequence public.gift_card_cert_seq from anon, authenticated;

-- Today's date in BC (UTC-7 all year).
create or replace function public.lla_bc_today()
returns date language sql stable as $$ select ((now() at time zone 'UTC') - interval '7 hours')::date; $$;

-- Random code like LLA-7KQ9-M2XD (no 0/O/1/I/L, so it's easy to read and type).
create or replace function public.gift_card_new_code()
returns text language plpgsql volatile set search_path = public, extensions as $$
declare a text := 'ABCDEFGHJKMNPQRSTUVWXYZ23456789'; b bytea; c text; i int;
begin
  loop
    b := gen_random_bytes(8); c := '';
    for i in 0..7 loop c := c || substr(a, (get_byte(b, i) % 31) + 1, 1); end loop;
    c := 'LLA-' || substr(c, 1, 4) || '-' || substr(c, 5, 4);
    exit when not exists (select 1 from public.gift_cards where code = c);
  end loop;
  return c;
end $$;

-- The gift card promo running right now (or null).
create or replace function public.gift_card_promo()
returns jsonb language sql stable security definer set search_path = public as $$
  select coalesce((
    select jsonb_build_object('id', id, 'name', name, 'percent_off', percent_off, 'ends_at', ends_at, 'banner_text', banner_text)
      from public.promotions
     where active and applies_to = 'gift_cards' and now() between starts_at and ends_at
     order by percent_off desc limit 1), 'null'::jsonb);
$$;

-- Save a new (unpaid) gift card. Called by the gift-card Edge Function only.
create or replace function public.gift_card_create(p jsonb)
returns jsonb language plpgsql security definer set search_path = public as $$
declare v int; f int; pr public.promotions; price int; g public.gift_cards; d text; s date;
begin
  v := round((p->>'value')::numeric * 100);
  if v is null or v < 10000 or v > 60000 or v % 100 <> 0 then raise exception 'invalid_value'; end if;
  f := coalesce(round(nullif(p->>'fund', '')::numeric * 100), 0);
  if f < 0 or f > 100000 then raise exception 'invalid_fund'; end if;
  select * into pr from public.promotions
   where active and applies_to = 'gift_cards' and now() between starts_at and ends_at
   order by percent_off desc limit 1;
  price := v - case when pr.id is null then 0 else round(v * pr.percent_off / 100)::int end;
  d := coalesce(nullif(p->>'deliver_to', ''), 'buyer');
  if d = 'recipient' then
    if nullif(trim(p->>'recipient_email'), '') is null then raise exception 'recipient_email'; end if;
    s := coalesce(nullif(p->>'send_on', '')::date, lla_bc_today());
    if s < lla_bc_today() or s > lla_bc_today() + 365 then raise exception 'send_on'; end if;
  end if;
  insert into public.gift_cards (code, value_cents, promo_id, promo_pct, price_cents, fund_cents, total_cents,
                                 buyer_name, buyer_email, to_name, from_name, message, deliver_to, recipient_email, send_on)
  values (gift_card_new_code(), v, pr.id, coalesce(pr.percent_off, 0), price, f, price + f,
          trim(p->>'buyer_name'), lower(trim(p->>'buyer_email')), trim(p->>'to_name'), trim(p->>'from_name'),
          nullif(trim(p->>'message'), ''), d,
          case when d = 'recipient' then lower(trim(p->>'recipient_email')) end,
          case when d = 'recipient' then s end)
  returning * into g;
  return jsonb_build_object('id', g.id, 'cert_no', g.cert_no, 'value_cents', g.value_cents, 'price_cents', g.price_cents,
    'fund_cents', g.fund_cents, 'total_cents', g.total_cents, 'promo_name', pr.name, 'promo_pct', g.promo_pct,
    'buyer_email', g.buyer_email, 'to_name', g.to_name);
end $$;

create or replace function public.gift_card_set_checkout(p_id uuid, p_link_id text, p_square_order text, p_url text)
returns void language sql security definer set search_path = public as $$
  update public.gift_cards set square_link_id = p_link_id, square_order_id = p_square_order, checkout_url = p_url where id = p_id;
$$;

-- What the website may show about a card: only once it's paid (the id is a long random value only the buyer gets).
create or replace function public.gift_card_public(p_id uuid)
returns jsonb language sql stable security definer set search_path = public as $$
  select jsonb_build_object('status', g.status, 'cert_no', g.cert_no, 'code', case when g.status = 'paid' then g.code end,
    'value_cents', g.value_cents, 'to_name', g.to_name, 'from_name', g.from_name, 'message', g.message,
    'deliver_to', g.deliver_to, 'send_on', g.send_on, 'christmas', coalesce(g.promo_id like 'christmas%', false)
      or to_char(g.created_at at time zone 'UTC' - interval '7 hours', 'MM') = '12')
  from public.gift_cards g where g.id = p_id;
$$;

-- The gift card, as email-safe HTML (tables and inline styles only).
create or replace function public.gift_card_html(g public.gift_cards)
returns text language sql stable as $$
  select '<table role="presentation" cellpadding="0" cellspacing="0" border="0" width="100%" style="max-width:560px;border:4px solid #B3121C;border-radius:12px;background:#FFFDF7;border-collapse:separate">'
    || '<tr><td style="background:#145A32;padding:16px 22px;border-radius:7px 7px 0 0;font-family:Georgia,serif;color:#ffffff">'
    ||   '<div style="font:bold 11px Arial,sans-serif;letter-spacing:2px;color:#F2C75C">LIVING LEARNING ACADEMY</div>'
    ||   '<div style="font:bold 26px Georgia,serif;color:#ffffff">Gift Card</div></td></tr>'
    || case when coalesce(g.promo_id like 'christmas%', false) or to_char(g.created_at at time zone 'UTC' - interval '7 hours', 'MM') = '12' then
         '<tr><td style="background:#B3121C;color:#ffffff;text-align:center;font:italic bold 18px Georgia,serif;padding:8px;border-top:3px solid #F2C75C;border-bottom:3px solid #F2C75C">&#10052; Merry Christmas &#10052;</td></tr>'
       else '' end
    || '<tr><td style="padding:18px 22px 6px 22px"><table role="presentation" width="100%" cellpadding="0" cellspacing="0" border="0"><tr>'
    ||   '<td style="font:bold 20px Georgia,serif;color:#145A32;line-height:1.25;vertical-align:middle">Not another toy.<br>Skills for life.'
    ||     '<div style="font:13px Arial,sans-serif;color:#555;font-weight:normal;margin-top:6px">Courses, camps, events and curriculum.</div></td>'
    ||   '<td align="right" style="vertical-align:middle"><div style="display:inline-block;background:#B3121C;border:2px solid #F2C75C;border-radius:10px;padding:8px 14px;text-align:center">'
    ||     '<div style="font:bold 10px Arial,sans-serif;letter-spacing:1px;color:#F2C75C">GIFT VALUE</div>'
    ||     '<div style="font:bold 34px Georgia,serif;color:#ffffff">' || lla_money(g.value_cents) || '</div></div></td>'
    || '</tr></table></td></tr>'
    || '<tr><td style="padding:8px 22px;font:15px Arial,sans-serif;color:#1d2a44">'
    ||   '<span style="font:bold 11px Arial,sans-serif;color:#B3121C;letter-spacing:1px">TO</span>&nbsp; ' || lla_html(g.to_name)
    ||   '&nbsp;&nbsp;&nbsp;&nbsp;<span style="font:bold 11px Arial,sans-serif;color:#B3121C;letter-spacing:1px">FROM</span>&nbsp; ' || lla_html(g.from_name) || '</td></tr>'
    || case when g.message is not null then
         '<tr><td style="padding:4px 22px 6px 22px;font:italic 15px Georgia,serif;color:#333">&ldquo;' || lla_html(g.message) || '&rdquo;</td></tr>' else '' end
    || '<tr><td style="padding:10px 22px"><table role="presentation" width="100%" cellpadding="0" cellspacing="0" border="0" style="background:#ffffff;border:2px dashed #1E7A45;border-radius:8px"><tr>'
    ||   '<td style="padding:10px 14px;font:13px Arial,sans-serif;color:#145A32">Gift code<div style="font:bold 22px ''Courier New'',monospace;color:#172D50;letter-spacing:2px">' || g.code || '</div></td>'
    ||   '<td align="right" style="padding:10px 14px;font:13px Arial,sans-serif;color:#145A32">Certificate No.<div style="font:bold 17px ''Courier New'',monospace;color:#172D50">' || g.cert_no || '</div></td>'
    || '</tr></table></td></tr>'
    || '<tr><td style="padding:4px 22px 12px 22px;font:13px/1.5 Arial,sans-serif;color:#444"><b>How to use it:</b> choose a course at livinglearningacademy.com and enter the gift code at registration, or email info@livinglearningacademy.com. Any balance left stays on the card for next time.</td></tr>'
    || '<tr><td style="background:#145A32;padding:10px 22px;border-radius:0 0 7px 7px;font:11px/1.45 Arial,sans-serif;color:#e8f2ea">No expiry. Can be used toward any upcoming LLA course, camp, event or curriculum. In-person activities are currently offered in Greater Vancouver and the Fraser Valley. Not redeemable for cash.</td></tr>'
    || '</table>';
$$;

create or replace function public.gift_card_print_link(g public.gift_cards)
returns text language sql immutable as $$
  select '<p><a href="https://livinglearningacademy.com/gift-cards/card/?id=' || g.id || '" style="display:inline-block;background:#B3121C;color:#ffffff;text-decoration:none;font-weight:bold;padding:11px 20px;border-radius:24px">Open the printable gift card</a></p>';
$$;

-- Send whatever emails are due for one paid card. Safe to call more than once.
create or replace function public.gift_card_send_emails(p_id uuid)
returns void language plpgsql security definer set search_path = public as $$
declare g public.gift_cards;
begin
  select * into g from public.gift_cards where id = p_id and status = 'paid';
  if not found then return; end if;

  if g.buyer_emailed_at is null then
    perform send_email(array[g.buyer_email],
      case when g.deliver_to = 'buyer' then 'Your LLA gift card for ' || g.to_name
           else 'Thank you! Your LLA gift card for ' || g.to_name || ' is ready' end,
      lla_email_wrap(
        '<p>Hi ' || lla_html(split_part(g.buyer_name, ' ', 1)) || ',</p>'
        || '<p>Thank you for giving the gift of skills for life! Your payment of <strong>' || lla_money(g.total_cents) || '</strong> went through'
        || case when g.promo_pct > 0 then ', including ' || lla_money(g.value_cents - g.price_cents) || ' off with the ' || coalesce((select name from public.promotions where id = g.promo_id), 'special offer') else '' end
        || case when g.fund_cents > 0 then ', and your ' || lla_money(g.fund_cents) || ' gift to help another child climb. Thank you!' else '.' end || '</p>'
        || case when g.deliver_to = 'buyer' then
             '<p>Here is the gift card. Print it, or forward this email to ' || lla_html(g.to_name) || '.</p>'
           else
             '<p>We''ll email it to ' || lla_html(g.to_name) || ' at ' || lla_html(g.recipient_email) || ' on <strong>' || to_char(g.send_on, 'FMMonth FMDD, YYYY') || '</strong>. Here''s a copy for your records.</p>'
           end
        || gift_card_html(g) || gift_card_print_link(g)
        || '<p style="font-size:13px;color:#6b7280">Gifts to help another child are not tax-deductible.</p>'
        || '<p>Blessings,<br>Living Learning Academy</p>'));
    update public.gift_cards set buyer_emailed_at = now() where id = g.id;
  end if;

  if g.deliver_to = 'recipient' and g.recipient_emailed_at is null and g.send_on <= lla_bc_today() then
    perform send_email(array[g.recipient_email],
      '🎁 ' || g.from_name || ' sent you an LLA gift card',
      lla_email_wrap(
        '<p>Hi ' || lla_html(g.to_name) || ',</p>'
        || '<p><strong>' || lla_html(g.from_name) || '</strong> has given you a Living Learning Academy gift card: not another toy, but skills for life!</p>'
        || gift_card_html(g) || gift_card_print_link(g)
        || '<p>Browse courses at <a href="https://livinglearningacademy.com/programs/">livinglearningacademy.com</a>. Questions? Just reply to this email.</p>'
        || '<p>Blessings,<br>Living Learning Academy</p>'));
    update public.gift_cards set recipient_emailed_at = now() where id = g.id;
  end if;
end $$;

-- Mark a card paid (from Square). Returns true the first time only.
create or replace function public.gift_card_paid(p_id uuid, p_payment_ids text[])
returns boolean language plpgsql security definer set search_path = public as $$
declare g public.gift_cards;
begin
  update public.gift_cards
     set status = 'paid', paid_at = now(), balance_cents = value_cents,
         square_payment_ids = array(select distinct x from unnest(square_payment_ids || coalesce(p_payment_ids, '{}')) x)
   where id = p_id and status = 'pending'
  returning * into g;
  if not found then return false; end if;
  perform gift_card_send_emails(g.id);
  perform send_email(lla_staff_emails(),
    'Gift card sold: ' || lla_money(g.value_cents) || ' (Certificate No. ' || g.cert_no || ')',
    lla_email_wrap('<p><strong>A gift card was sold online.</strong></p>'
      || '<p>Certificate No. ' || g.cert_no || ' · code ' || g.code || '<br>'
      || 'Value ' || lla_money(g.value_cents) || ' · paid ' || lla_money(g.price_cents)
      || case when g.promo_pct > 0 then ' (' || g.promo_pct::int || '% off, ' || coalesce(g.promo_id, 'promo') || ')' else '' end
      || case when g.fund_cents > 0 then ' + ' || lla_money(g.fund_cents) || ' Enrollment Fund gift' else '' end || '</p>'
      || '<p>Buyer: ' || lla_html(g.buyer_name) || ' · ' || lla_html(g.buyer_email) || '<br>'
      || 'For: ' || lla_html(g.to_name) || ' · from ' || lla_html(g.from_name)
      || case when g.deliver_to = 'recipient' then '<br>Emailed to ' || lla_html(g.recipient_email) || ' on ' || to_char(g.send_on, 'FMMonth FMDD, YYYY') else '' end || '</p>'
      || '<p>All gift cards: Supabase → Table Editor → gift_cards_overview.</p>'));
  return true;
end $$;

-- Square payment events: catch gift card payments as soon as Square reports them
-- (the payment note is "LLA gift card <id>"). Doesn't change how course orders are handled.
create or replace function public.gift_card_from_square_event()
returns trigger language plpgsql security definer set search_path = public as $$
declare pay jsonb; ref text;
begin
  if new.type in ('payment.created', 'payment.updated') then
    pay := new.payload->'data'->'object'->'payment';
    if pay->>'status' = 'COMPLETED' then
      ref := substring(coalesce(pay->>'note', '') from 'LLA gift card ([0-9a-f-]{36})');
      if ref is not null then
        perform gift_card_paid(ref::uuid, array[pay->>'id']);
      else
        perform gift_card_paid(g.id, array[pay->>'id'])
          from public.gift_cards g where g.status = 'pending' and g.square_order_id = pay->>'order_id';
      end if;
    end if;
  end if;
  return null;
exception when others then
  raise warning 'gift card event failed: %', sqlerrm;  -- never block other payment events
  return null;
end $$;
drop trigger if exists gift_card_square_event on public.square_events;
create trigger gift_card_square_event after insert on public.square_events
  for each row execute function public.gift_card_from_square_event();

-- Unpaid card checkouts the gift-card function should double-check with Square.
create or replace function public.gift_cards_to_sync()
returns table (id uuid, square_order_id text) language sql stable security definer set search_path = public as $$
  select id, square_order_id from public.gift_cards
   where status = 'pending' and square_order_id is not null and created_at > now() - interval '3 days';
$$;

-- Daily: send recipient emails that are due today.
create or replace function public.gift_cards_send_due()
returns int language plpgsql security definer set search_path = public as $$
declare r record; n int := 0;
begin
  for r in select id from public.gift_cards
            where status = 'paid' and deliver_to = 'recipient' and recipient_emailed_at is null and send_on <= lla_bc_today() loop
    perform gift_card_send_emails(r.id); n := n + 1;
  end loop;
  return n;
end $$;

do $$ begin
  perform cron.unschedule(jobid) from cron.job where jobname in ('lla-gift-cards-due', 'lla-gift-cards-sync');
end $$;
select cron.schedule('lla-gift-cards-due', '0 15 * * *', 'select public.gift_cards_send_due();');  -- 8 am BC
select cron.schedule('lla-gift-cards-sync', '*/10 * * * *', $c$select net.http_post(url := 'https://xvohkszqihispaabdpya.supabase.co/functions/v1/gift-card', headers := '{"Content-Type": "application/json"}'::jsonb, body := '{"action": "sync"}'::jsonb);$c$);

-- Staff list of every gift card.
create or replace view public.gift_cards_overview as
  select g.cert_no, g.status, g.code, lla_money(g.value_cents) as value, lla_money(g.balance_cents) as balance,
         lla_money(g.total_cents) as paid_total, g.promo_id, lla_money(g.fund_cents) as fund_gift,
         g.buyer_name, g.buyer_email, g.to_name, g.from_name, g.deliver_to, g.recipient_email, g.send_on,
         g.paid_at, g.buyer_emailed_at, g.recipient_emailed_at, g.staff_note, g.created_at, g.id
    from public.gift_cards g
   order by g.cert_no desc;
revoke all on public.gift_cards_overview from anon, authenticated;

revoke all on function public.gift_card_create(jsonb), public.gift_card_set_checkout(uuid, text, text, text),
  public.gift_card_public(uuid), public.gift_card_paid(uuid, text[]), public.gift_card_send_emails(uuid),
  public.gift_cards_to_sync(), public.gift_cards_send_due(), public.gift_card_promo(), public.gift_card_new_code()
  from public, anon, authenticated;
