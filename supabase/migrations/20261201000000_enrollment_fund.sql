-- Enrollment Fund: families paying in full (card or e-Transfer) can add a $10, $20 or other gift
-- to help a low-income child enroll. The gift is its own line on the order and in Square,
-- is not tax-deductible, notifies donate@, and is tracked in the views below.
-- General website donations (Donate page) are separate: those are for general LLA expenses.
-- Safe to run more than once.

alter table public.orders add column if not exists fund_cents int not null default 0;
do $$ begin
  if not exists (select 1 from pg_constraint where conname = 'orders_fund_cents_range') then
    alter table public.orders add constraint orders_fund_cents_range check (fund_cents between 0 and 500000);
  end if;
end $$;

-- Thank-you paragraph for families who gave.
create or replace function public.lla_fund_note(o public.orders)
returns text language sql stable set search_path = public as $$
  select case when o.fund_cents > 0 then
    '<p><strong>Thank you for your ' || lla_money(o.fund_cents) || ' gift to the Enrollment Fund.</strong> '
    || 'It helps a low-income child join an LLA course. At the start of each term, LLA will post a tally of how many low-income children''s enrollments have been covered through this generosity. '
    || '<span style="color:#6b7280">Gifts are not tax-deductible.</span></p>'
  else '' end;
$$;
revoke all on function public.lla_fund_note(public.orders) from public, anon, authenticated;

-- Tracking. Gifts come from paid orders; payouts are entered by hand when a child's enrollment is covered.
create table if not exists public.enrollment_fund_payouts (
  id uuid primary key default gen_random_uuid(),
  created_at timestamptz not null default now(),
  enrollments_covered int not null default 1 check (enrollments_covered > 0),
  amount_cents int not null check (amount_cents > 0),
  note text
);
alter table public.enrollment_fund_payouts enable row level security;
revoke all on public.enrollment_fund_payouts from anon, authenticated;

create or replace view public.enrollment_fund_gifts as
  select coalesce(o.paid_at, o.created_at) as given_at, o.parent_name, o.email, o.method,
         o.fund_cents, o.fund_cents / 100.0 as dollars, o.id as order_id
  from public.orders o
  where o.status = 'paid' and o.fund_cents > 0
  order by 1 desc;
revoke all on public.enrollment_fund_gifts from anon, authenticated;

create or replace view public.enrollment_fund_summary as
  select (select count(*) from public.orders where status = 'paid' and fund_cents > 0) as gifts,
         (select coalesce(sum(fund_cents), 0) / 100.0 from public.orders where status = 'paid' and fund_cents > 0) as given_dollars,
         (select coalesce(sum(amount_cents), 0) / 100.0 from public.enrollment_fund_payouts) as paid_out_dollars,
         (select coalesce(sum(enrollments_covered), 0) from public.enrollment_fund_payouts) as enrollments_covered,
         (select coalesce(sum(fund_cents), 0) from public.orders where status = 'paid' and fund_cents > 0) / 100.0
           - (select coalesce(sum(amount_cents), 0) from public.enrollment_fund_payouts) / 100.0 as balance_dollars;
revoke all on public.enrollment_fund_summary from anon, authenticated;

create or replace function public.create_order(p jsonb)
returns jsonb language plpgsql security definer set search_path = public as $$
declare
  f        jsonb := p->'family';
  s        jsonb := p->'support';
  meth     text := p->>'method';
  pl       text := coalesce(p->>'plan', 'full');
  oid      uuid := gen_random_uuid();
  it       jsonb;
  c        public.course_capacity;
  reg      public.registrations;
  v_items  jsonb := '[]';
  v_total  int := 0;
  per_mo   int := 0;
  mos      int := 2;
  msgs     text[] := '{}';
  msg      text;
  amt      int;
  mamt     int;
  is_staff boolean;
  hkey     text;
  fund     int := coalesce(nullif(p->>'fund_cents', '')::int, 0);
  v_support boolean := coalesce((p->'support'->>'needs')::boolean, false);
  v_source text := nullif(trim(coalesce(p->'support'->>'funding_source', '')), '');
begin
  if meth is null or meth not in ('card', 'etransfer', 'funding') then raise exception 'bad_method'; end if;
  if pl not in ('full', 'monthly') then raise exception 'bad_plan'; end if;
  if pl = 'monthly' and meth <> 'card' then raise exception 'monthly_is_card_only'; end if;
  if meth = 'funding' then
    if not v_support then raise exception 'funding_needs_support_details'; end if;
    if v_source is null or v_source not in ('ol-school', 'autism-funding', 'other') then raise exception 'bad_funding_source'; end if;
  end if;
  if v_support then
    if v_source is null or v_source not in ('self-pay', 'ol-school', 'autism-funding', 'other') then raise exception 'bad_funding_source'; end if;
    if jsonb_typeof(s->'types') is distinct from 'array' or jsonb_array_length(s->'types') = 0 then raise exception 'support_types_required'; end if;
    if char_length(trim(coalesce(s->>'best_contact', ''))) < 3 then raise exception 'best_contact_required'; end if;
  end if;
  if jsonb_typeof(p->'items') is distinct from 'array' or jsonb_array_length(p->'items') not between 1 and 8 then raise exception 'bad_items'; end if;
  if fund <> 0 and (fund < 500 or fund > 500000 or meth not in ('card', 'etransfer') or pl <> 'full') then raise exception 'bad_fund'; end if;
  if coalesce((p->>'policy_ack')::boolean, false) is not true then raise exception 'policy_ack_required'; end if;
  if f is null or coalesce(f->>'email', '') !~ '^[^\s@]+@[^\s@]+\.[^\s@]+$' then raise exception 'bad_email'; end if;
  is_staff := lower(f->>'email') = any (select lower(x) from unnest(lla_staff_emails()) x);
  hkey := household_key(f->>'email', f->>'phone');

  -- Starting over? An earlier unpaid card checkout from this household is replaced (its spots free up).
  update public.registrations set cancelled = true
   where order_id in (select id from public.orders where status = 'pending' and method = 'card' and household_key(email, phone) = hkey);
  update public.orders set status = 'replaced'
   where status = 'pending' and method = 'card' and household_key(email, phone) = hkey;

  insert into public.orders (id, parent_name, email, phone, method, plan, etransfer_from, referred_by, source,
                             support_needs, funding_source, support_types, ol_school, support_notes, best_contact)
  values (oid, left(f->>'parent_name', 120), left(f->>'email', 200), left(f->>'phone', 40), meth, pl,
          case when meth = 'etransfer' then left(coalesce(nullif(trim(p->>'etransfer_from'), ''), f->>'email'), 200) end,
          nullif(left(trim(coalesce(p->>'referred_by', '')), 120), ''), left(p->>'source', 40),
          v_support, case when v_support then v_source end,
          case when v_support then array(select jsonb_array_elements_text(s->'types')) end,
          case when v_support then nullif(left(trim(coalesce(s->>'ol_school', '')), 120), '') end,
          case when v_support then nullif(left(trim(coalesce(s->>'notes', '')), 600), '') end,
          case when v_support then left(trim(s->>'best_contact'), 200) end);

  for it in select value from jsonb_array_elements(p->'items') loop
    select * into c from public.course_capacity where course_id = it->>'course_id';
    if not found or (c.staff_only and not is_staff) then raise exception 'unknown_course'; end if;
    begin
      insert into public.registrations (course_id, course_name, parent_name, email, phone, street_address, city, province, postal_code,
        child_first_name, child_last_name, child_age, child_gender, payment_choice, payment_plan, policy_ack,
        etransfer_from, referred_by, source, order_id, location, schedule)
      values (c.course_id, c.course_name, left(f->>'parent_name', 120), left(f->>'email', 200), left(f->>'phone', 40),
        left(f->>'street_address', 200), left(f->>'city', 100), left(f->>'province', 60),
        upper(regexp_replace(regexp_replace(coalesce(f->>'postal_code', ''), '[ -]', '', 'g'), '^(...)(...)$', '\1 \2')),
        left(trim(it->>'child_first_name'), 80), left(trim(it->>'child_last_name'), 80), (it->>'child_age')::int, it->>'child_gender',
        case meth when 'etransfer' then 'etransfer' when 'funding' then 'funding' else 'square' end, pl, true,
        case when meth = 'etransfer' then left(coalesce(nullif(trim(p->>'etransfer_from'), ''), f->>'email'), 200) end,
        nullif(left(trim(coalesce(p->>'referred_by', '')), 120), ''), left(p->>'source', 40), oid, c.place, c.schedule)
      returning * into reg;
    exception when raise_exception then
      if sqlerrm = 'course_full' then raise exception 'course_full:%', c.course_id; end if;
      raise;
    end;
    amt  := case when reg.family_discount then round(c.price_cents * 0.9)::int else c.price_cents end;
    mamt := case when reg.family_discount then round(c.monthly_cents * 0.9)::int else c.monthly_cents end;
    v_total := v_total + amt; per_mo := per_mo + mamt; mos := c.months;
    msgs := msgs || (coalesce(c.ref_name, c.course_name) || ' ' || reg.child_first_name);
    v_items := v_items || jsonb_build_object('registration_id', reg.id, 'course_id', c.course_id, 'name', c.course_name,
      'ref', c.ref_name, 'child', reg.child_first_name, 'child_last', reg.child_last_name,
      'amount_cents', amt, 'monthly_cents', mamt, 'family_discount', reg.family_discount,
      'place', c.place, 'schedule', c.schedule, 'kind', 'course');
  end loop;

  msg := left(array_to_string(msgs, ', '), 120);
  update public.orders set items = v_items, total_cents = v_total + fund, fund_cents = fund,
      monthly_cents = case when pl = 'monthly' then per_mo end, months = mos, etransfer_message = msg
    where id = oid;
  update public.registrations set payment_reference = msg where order_id = oid;

  if meth = 'etransfer' then perform lla_send_order_instructions(oid); end if;
  if v_support then perform lla_send_support_received(oid); end if;

  return jsonb_build_object('order_id', oid, 'method', meth, 'plan', pl, 'total_cents', v_total + fund, 'fund_cents', fund,
    'monthly_cents', per_mo, 'months', mos, 'items', v_items, 'etransfer_message', msg,
    'etransfer_to', 'payments@livinglearningacademy.com', 'email', f->>'email');
end $$;
revoke all on function public.create_order(jsonb) from public, anon, authenticated;
grant execute on function public.create_order(jsonb) to service_role;

revoke all on function public.create_order(jsonb) from public, anon, authenticated;
grant execute on function public.create_order(jsonb) to service_role;

create or replace function public.lla_send_thank_you(p_order uuid)
returns void language plpgsql security definer set search_path = public as $$
declare o public.orders; kids text[]; one boolean; pay text;
begin
  select * into o from public.orders where id = p_order;
  if o.thank_you_sent_at is not null then return; end if;
  kids := lla_order_children(o);
  one := jsonb_array_length(o.items) = 1;
  pay := case
    when o.method = 'funding' then 'Payment: through ' || lla_html(lla_funding_label(o.funding_source))
      || case when o.ol_school is not null then ' (' || lla_html(o.ol_school) || ')' else '' end || ', as arranged with our support team. '
      || 'Before the first class, we''ll make sure your child''s mentor and support worker know what helps your child do well.'
    when o.plan = 'monthly' then 'Paid today: <strong>' || lla_money(o.monthly_cents) || '</strong> by card. Your second payment of '
      || lla_money(o.monthly_cents) || ' will be charged to the same card on '
      || to_char((coalesce(o.paid_at, now()) + interval '1 month') at time zone 'America/Vancouver', 'FMMonth FMDD')
      || ', and then your plan ends automatically.'
    else 'Paid in full: <strong>' || lla_money(o.total_cents) || '</strong> by ' || case o.method when 'etransfer' then 'e-Transfer' else 'card' end || '.' end;
  perform send_email(array[o.email],
    'You''re all set! ' || case when one then (o.items->0->>'child') || ' is registered for ' || (o.items->0->>'name')
                                when array_length(kids, 1) = 1 then kids[1] || ' is registered'
                                else lla_join(kids) || ' are registered' end,
    lla_email_wrap(
      '<p>Hi ' || lla_html(split_part(trim(o.parent_name), ' ', 1)) || ',</p>'
      || '<p>Thank you! ' || case when o.method = 'funding' then 'Your registration is confirmed' else 'Your payment is in' end
      || ', and ' || lla_html(lla_join(kids)) || ' '
      || case when array_length(kids, 1) > 1 then 'are' else 'is' end || ' all set.</p>'
      || lla_order_items_html(o, true)
      || lla_where_note(o)
      || lla_fund_note(o)
      || case when o.method = 'funding' then lla_funding_course_text(o) else '' end
      || '<p>' || pay || '</p>'
      || '<p>Our mentors look forward to helping ' || lla_html(lla_join(kids)) || ' build confidence, character and real-world skills!</p>'
      || '<p><strong>Know a family who would love LLA?</strong> When they register and add your name, you get $20 off.</p>'
      || '<p>Questions? Just reply to this email.</p>'),
    case when o.method = 'funding' then 'support@livinglearningacademy.com' else 'info@livinglearningacademy.com' end);
  update public.orders set thank_you_sent_at = now() where id = o.id;
end $$;
revoke all on function public.lla_send_thank_you(uuid) from public, anon, authenticated;

create or replace function public.lla_send_order_instructions(p_order uuid)
returns void language plpgsql security definer set search_path = public as $$
declare o public.orders; kids text[]; hold timestamptz; one boolean;
begin
  select * into o from public.orders where id = p_order;
  kids := lla_order_children(o);
  one := jsonb_array_length(o.items) = 1;
  select min(hold_expires_at) into hold from public.registrations where order_id = o.id;
  perform send_email(array[o.email],
    'You''re registered: ' || case when one then (o.items->0->>'child') || ' in ' || (o.items->0->>'name') else lla_join(kids) end,
    lla_email_wrap(
      '<p>Hi ' || lla_html(split_part(trim(o.parent_name), ' ', 1)) || ',</p>'
      || '<p>Thank you for registering ' || lla_html(lla_join(kids)) || '. We''re so excited!</p>'
      || lla_order_items_html(o, false)
      || lla_where_note(o)
      || lla_fund_note(o)
      || '<p><strong>How to pay:</strong> send an Interac e-Transfer</p>'
      || '<table style="border-collapse:collapse">'
      || '<tr><td style="padding:4px 14px 4px 0;color:#6b7280">Amount</td><td><strong>' || lla_money(o.total_cents) || '</strong>'
      || case when o.items @> '[{"family_discount": true}]' then ' (includes your 10% family discount)' else '' end
      || case when o.fund_cents > 0 then ' (includes your ' || lla_money(o.fund_cents) || ' Enrollment Fund gift)' else '' end || '</td></tr>'
      || '<tr><td style="padding:4px 14px 4px 0;color:#6b7280">To</td><td><strong>payments@livinglearningacademy.com</strong></td></tr>'
      || '<tr><td style="padding:4px 14px 4px 0;color:#6b7280">Message</td><td><strong>' || lla_html(o.etransfer_message) || '</strong></td></tr></table>'
      || '<p>We''ll watch for your e-Transfer from <strong>' || lla_html(coalesce(o.etransfer_from, o.email)) || '</strong>. '
      || case when one then 'Your spot is' else 'Your spots are' end || ' held for 12 hours while we wait for payment.</p>'
      || '<p>Once your e-Transfer arrives, we''ll email a thank-you with everything you need for the first class. '
      || 'Our mentors look forward to helping ' || lla_html(lla_join(kids)) || ' build confidence, character and real-world skills!</p>'
      || '<p>Questions? Just reply to this email.</p>'));
end $$;

create or replace function public.orders_after_paid()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  update public.registrations set paid = true, cancelled = false, released_at = null where order_id = new.id and not paid;
  perform lla_send_thank_you(new.id);
  perform send_email(case when new.method = 'funding' then lla_staff_emails() || lla_support_emails() else lla_staff_emails() end,
    case when new.method = 'funding' then 'Confirmed (funding): ' || lla_join(lla_order_children(new))
         else 'Paid: ' || lla_join(lla_order_children(new)) || ' (' || lla_money(case when new.plan = 'monthly' then new.monthly_cents else new.total_cents end)
           || case when new.plan = 'monthly' then ' first monthly payment' else '' end || ')' end,
    lla_email_wrap('<p><strong>' || case when new.method = 'funding' then 'Registration confirmed' else 'Payment received' end || '</strong> from '
      || lla_html(new.parent_name) || ' · ' || lla_html(new.email) || ' · ' || lla_html(new.phone) || '</p>'
      || lla_order_items_staff_html(new)
      || case when new.fund_cents > 0 then '<p><strong>Enrollment Fund gift:</strong> ' || lla_money(new.fund_cents) || ' (included in the total below)</p>' else '' end
      || '<p>' || case
           when new.method = 'funding' then 'Funding: ' || lla_html(lla_funding_label(new.funding_source)) || case when new.ol_school is not null then ' (' || lla_html(new.ol_school) || ')' else '' end
             || ', ' || lla_money(new.total_cents) || ' for the full term. Invoice the funder (or the family, for OL schools that need it) per the support plan.'
           else case new.method when 'etransfer' then 'e-Transfer' else 'Card' end || ', '
             || case when new.plan = 'monthly' then lla_money(new.monthly_cents) || ' a month for ' || new.months || ' months (ends by itself)'
                     else 'paid in full: ' || lla_money(new.total_cents) end end
      || '. The "you''re all set" email has gone to the family.</p>'),
    new.email);
  if new.fund_cents > 0 then
    perform send_email(array['donate@livinglearningacademy.com'],
      'Enrollment Fund gift: ' || lla_money(new.fund_cents) || ' from ' || lla_html(new.parent_name),
      lla_email_wrap('<p><strong>Enrollment Fund gift received</strong> (not tax-deductible)</p>'
        || '<p>' || lla_html(new.parent_name) || ' · ' || lla_html(new.email) || '<br>'
        || 'Amount: <strong>' || lla_money(new.fund_cents) || '</strong><br>'
        || 'Paid with: ' || case new.method when 'etransfer' then 'e-Transfer' else 'card (Square)' end || '<br>'
        || '<span style="color:#6b7280">Order ' || new.id || '</span></p>'),
      new.email);
  end if;
  return new;
exception when others then
  raise warning 'order paid handling failed: %', sqlerrm;
  return new;
end $$;
