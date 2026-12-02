-- One discount per course, never two together (the biggest wins), and an email to Drea whenever ISAAC10 is used.
-- A $ coupon (such as the $20 referral coupon) now counts only where it beats the family discount.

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
    -- One discount per course, never two together: the automatic 10% family discount, or a code when the code is bigger.
    fam := case when reg.family_discount then 10 else 0 end;
    pct := fam; cents := 0; applied := false;
    if d.code is not null then
      if coalesce(d.amount_cents, 0) > 0 then
        -- a dollar coupon only counts where it beats the family discount; they never stack
        if not code_used and d.amount_cents > round(c.price_cents * fam / 100.0)::int then
          applied := true; cents := d.amount_cents; pct := 0;
        end if;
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
      'family_discount', (reg.family_discount and not applied),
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
  if upper(coalesce(new.discount_code, '')) = 'ISAAC10' then
    perform send_email(array['drea@livinglearningacademy.com'],
      'ISAAC10 code used by ' || lla_html(new.parent_name),
      lla_email_wrap('<p><strong>The ISAAC10 code was used</strong> on a paid registration (10% off a first-time family).</p>'
        || '<p>' || lla_html(new.parent_name) || ' · ' || lla_html(new.email) || ' · ' || lla_html(new.phone) || '<br>'
        || lla_html(lla_join(lla_order_children(new))) || '<br>'
        || 'Order total: <strong>' || lla_money(new.total_cents) || '</strong></p>'),
      new.email);
  end if;
  return new;
exception when others then
  raise warning 'order paid handling failed: %', sqlerrm;
  return new;
end $$;
