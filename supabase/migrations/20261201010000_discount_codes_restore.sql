-- Discount codes, restored and extended.
-- The discount-code tables and the code check were set up directly in Supabase and were not in these files; an
-- earlier update of create_order left out the code handling and the referrer's email. This puts both back
-- (the browser sends discount_code and referrer_email), and adds LLAFAMILY20: 20% off every course in the order.
-- Rules: a course never gets two discounts; one code per order; the code is checked again here.

alter table public.discount_codes add column if not exists all_courses boolean not null default false;

create or replace function public.discount_check(p_code text, p_email text, p_phone text)
returns jsonb language plpgsql stable security definer set search_path = public as $$
declare d public.discount_codes;
begin
  select * into d from public.discount_codes where code = upper(trim(coalesce(p_code, ''))) and active;
  if not found then return jsonb_build_object('ok', false, 'reason', 'unknown'); end if;
  if d.expires_at is not null and d.expires_at < now() then return jsonb_build_object('ok', false, 'reason', 'expired'); end if;
  if d.single_use and exists (select 1 from public.orders o where o.discount_code = d.code and (o.status = 'paid' or (o.status = 'pending' and o.method = 'etransfer'))) then
    return jsonb_build_object('ok', false, 'reason', 'spent');
  end if;
  if d.first_time_only and exists (
    select 1 from public.registrations r where not r.cancelled and (r.paid or r.released_at is null)
      and household_key(r.email, r.phone) = household_key(p_email, p_phone)) then
    return jsonb_build_object('ok', false, 'reason', 'used');
  end if;
  return jsonb_build_object('ok', true, 'code', d.code, 'percent', coalesce(d.percent, 0), 'amount_cents', coalesce(d.amount_cents, 0),
    'all_courses', d.all_courses, 'notice', d.notice);
end $$;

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
  v_code   text := upper(trim(coalesce(p->>'discount_code', '')));
  dc       jsonb;
  d        public.discount_codes;
  code_used boolean := false;
  applied  boolean;
  fam      int;
  pct      int;
  cents    int;
  last_pct int := 0;
  last_cents int := 0;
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

  -- Discount code: checked again here (the browser only previews it). One code per order.
  if v_code <> '' then
    dc := public.discount_check(v_code, f->>'email', f->>'phone');
    if coalesce((dc->>'ok')::boolean, false) is not true then raise exception 'bad_code'; end if;
    select * into d from public.discount_codes where code = dc->>'code';
  end if;

  insert into public.orders (id, parent_name, email, phone, method, plan, etransfer_from, referred_by, referrer_email, source,
                             support_needs, funding_source, support_types, ol_school, support_notes, best_contact)
  values (oid, left(f->>'parent_name', 120), left(f->>'email', 200), left(f->>'phone', 40), meth, pl,
          case when meth = 'etransfer' then left(coalesce(nullif(trim(p->>'etransfer_from'), ''), f->>'email'), 200) end,
          nullif(left(trim(coalesce(p->>'referred_by', '')), 120), ''),
          nullif(left(lower(trim(coalesce(p->>'referrer_email', ''))), 200), ''), left(p->>'source', 40),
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
    -- One discount per course: the automatic 10% family discount, or a code (a percent code replaces the
    -- family discount when it is bigger; a dollar coupon is taken off one course on top of it).
    fam := case when reg.family_discount then 10 else 0 end;
    pct := fam; cents := 0; applied := false;
    if d.code is not null then
      if coalesce(d.amount_cents, 0) > 0 then
        if not code_used then applied := true; cents := d.amount_cents; end if;
      elsif coalesce(d.percent, 0) > fam and (d.all_courses or not code_used) then
        applied := true; pct := d.percent;
      end if;
    end if;
    if applied then
      code_used := true; last_pct := coalesce(d.percent, 0); last_cents := coalesce(d.amount_cents, 0);
      update public.registrations set discount_code = d.code where id = reg.id;
    end if;
    amt  := round(c.price_cents * (100 - pct) / 100.0)::int;
    mamt := round(c.monthly_cents * (100 - pct) / 100.0)::int;
    if cents > 0 then
      amt := greatest(amt - cents, 100);
      mamt := greatest(mamt - round(cents::numeric / greatest(c.months, 1))::int, 100);
    end if;
    v_total := v_total + amt; per_mo := per_mo + mamt; mos := c.months;
    msgs := msgs || (coalesce(c.ref_name, c.course_name) || ' ' || reg.child_first_name);
    v_items := v_items || jsonb_build_object('registration_id', reg.id, 'course_id', c.course_id, 'name', c.course_name,
      'ref', c.ref_name, 'child', reg.child_first_name, 'child_last', reg.child_last_name,
      'amount_cents', amt, 'monthly_cents', mamt,
      'family_discount', (reg.family_discount and not (applied and cents = 0)),
      'discount_code', case when applied then d.code end,
      'place', c.place, 'schedule', c.schedule, 'kind', 'course');
  end loop;

  msg := left(array_to_string(msgs, ', '), 120);
  update public.orders set items = v_items, total_cents = v_total + fund, fund_cents = fund,
      discount_code = case when code_used then d.code end,
      discount_percent = case when code_used and last_cents = 0 then last_pct end,
      discount_cents = case when code_used and last_cents > 0 then last_cents end,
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

insert into public.discount_codes (code, percent, active, single_use, first_time_only, all_courses, notes)
select 'LLAFAMILY20', 20, true, false, false, true, '20% off every course in the order; replaces the 10% family discount'
where not exists (select 1 from public.discount_codes where code = 'LLAFAMILY20');
update public.discount_codes set percent = 20, active = true, single_use = false, first_time_only = false, all_courses = true
  where code = 'LLAFAMILY20';
