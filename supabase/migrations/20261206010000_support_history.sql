-- Returning families: the support team's email includes what the family told us about support needs on earlier registrations.
--
-- What changes (everything else is exactly as before):
--   * new lla_support_history: earlier support answers from the same family (same email, or same phone number)
--   * the support email shows them under "Told us before"
--   * if a returning family doesn't tick support needs this time, support@ still gets a "Call needed: support check for ..." email
-- create_order and lla_send_support_received are the live versions (20261205000000 and 20261206000000) with only the lines marked CHANGED.
-- Run this in the Supabase SQL editor. Safe to run more than once.

-- Earlier support answers from the same family (same email, or same phone number), newest first, up to 5.
-- Empty text when there are none. Used in the support team's email.
create or replace function public.lla_support_history(p_order uuid)
returns text language sql stable security definer set search_path = public as $$
  select coalesce(string_agg(s.line, '' order by s.created_at desc), '')
  from (
    select p.created_at,
           '<li>' || to_char(p.created_at at time zone 'America/Vancouver', 'Mon FMDD, YYYY') || ' &middot; '
           || lla_html(lla_join(lla_order_children(p))) || ': '
           || coalesce(nullif(lla_html(p.support_notes), ''),
                       case when coalesce(array_length(p.support_types, 1), 0) > 0 then lla_html(lla_support_types_label(p.support_types)) end,
                       '(no details given)')
           || '</li>' as line
    from public.orders o
    join public.orders p on p.id <> o.id
    where o.id = p_order
      and p.support_needs
      and p.status in ('pending', 'paid', 'released')
      and (lower(trim(p.email)) = lower(trim(o.email))
           or (char_length(right(regexp_replace(coalesce(o.phone, ''), '\D', '', 'g'), 10)) = 10
               and right(regexp_replace(coalesce(p.phone, ''), '\D', '', 'g'), 10) = right(regexp_replace(coalesce(o.phone, ''), '\D', '', 'g'), 10)))
    order by p.created_at desc
    limit 5
  ) s;
$$;
revoke all on function public.lla_support_history(uuid) from public, anon, authenticated;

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
  -- Monthly plan: the family must have ticked the automatic-payment box on the register page.
  if pl = 'monthly' and coalesce((p->>'autopay_ack')::boolean, false) is not true then raise exception 'autopay_ack_required'; end if;
  if meth = 'funding' then
    -- CHANGED: funding no longer needs a support need (OL School, IEP, ASD or other funding is open to every family).
    if v_source is null or v_source not in ('ol-school', 'iep', 'autism-funding', 'other') then raise exception 'bad_funding_source'; end if;
    if char_length(trim(coalesce(s->>'best_contact', ''))) < 3 then raise exception 'best_contact_required'; end if;
  end if;
  if v_support then
    if v_source is null or v_source not in ('self-pay', 'ol-school', 'iep', 'autism-funding', 'other') then raise exception 'bad_funding_source'; end if;
    -- CHANGED: no support-type checklist any more; parents describe their child's needs in their own words (support_notes).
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
          v_support, case when v_support or meth = 'funding' then v_source end,  -- CHANGED: kept for funding orders too
          case when v_support then array(select jsonb_array_elements_text(s->'types')) end,
          case when v_support or meth = 'funding' then nullif(left(trim(coalesce(s->>'ol_school', '')), 120), '') end,  -- CHANGED
          case when v_support then nullif(left(trim(coalesce(s->>'notes', '')), 600), '') end,
          case when v_support or meth = 'funding' then left(trim(s->>'best_contact'), 200) end);  -- CHANGED

  -- Consent record for the automatic monthly charge: when they agreed and the exact wording they agreed to.
  if pl = 'monthly' then
    update public.orders set autopay_ack_at = now(),
        autopay_ack_text = left(coalesce(nullif(trim(p->>'autopay_ack_text'), ''), 'Agreed to automatic monthly card payments.'), 500)
     where id = oid;
  end if;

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
  -- CHANGED (20261206010000): also when this family told us about support needs on an earlier registration
  if v_support or meth = 'funding' or lla_support_history(oid) <> '' then perform lla_send_support_received(oid); end if;

  return jsonb_build_object('order_id', oid, 'method', meth, 'plan', pl, 'total_cents', v_total + fund, 'fund_cents', fund,
    'monthly_cents', per_mo, 'months', mos, 'items', v_items, 'etransfer_message', msg,
    'etransfer_to', 'payments@livinglearningacademy.com', 'email', f->>'email');
end $$;


revoke all on function public.create_order(jsonb) from public, anon, authenticated;
grant execute on function public.create_order(jsonb) to service_role;

create or replace function public.lla_send_support_received(p_order uuid)
returns void language plpgsql security definer set search_path = public as $$
declare o public.orders; kids text[]; one boolean; row text; hist text;
begin
  select * into o from public.orders where id = p_order;
  kids := lla_order_children(o);
  hist := lla_support_history(p_order);  -- CHANGED: earlier support answers from this family
  one := jsonb_array_length(o.items) = 1;
  row := '<tr><td style="padding:3px 14px 3px 0;color:#6b7280;vertical-align:top">';

  perform send_email(lla_support_emails(),
    'Call needed: ' || case when o.support_needs then 'support intake for ' when o.method = 'funding' then 'funding intake for ' else 'support check for ' end || lla_join(kids) || ' (' || lla_funding_label(coalesce(o.funding_source, case when o.method <> 'funding' then 'self-pay' end)) || ')',
    lla_email_wrap(
      -- CHANGED: says plainly that a call is needed, and when
      '<p style="font-size:18px"><strong>Please call this family.</strong></p>'
      || case when o.support_needs then '<p>They registered with a disability or additional support needs.</p>'
              when o.method = 'funding' then '<p>They registered using ' || lla_html(lla_funding_label(o.funding_source)) || '.</p>'
              else '<p>They didn''t tick support needs this time, but they told us about support needs when they registered before (see <em>Told us before</em> below). Please call to check what support their child needs now.</p>' end  -- CHANGED
      || '<p>Best way and time to reach them: <strong>' || coalesce(nullif(lla_html(o.best_contact), ''), 'not given this time, so use their phone or email below') || '</strong></p>'  -- CHANGED
      || '<table style="border-collapse:collapse">'
      || row || 'Parent</td><td>' || lla_html(o.parent_name) || '</td></tr>'
      || row || 'Email</td><td>' || lla_html(o.email) || '</td></tr>'
      || row || 'Phone</td><td>' || lla_html(o.phone) || '</td></tr>'
      || row || 'Best way and time</td><td><strong>' || coalesce(nullif(lla_html(o.best_contact), ''), '(not given this time)') || '</strong></td></tr>'  -- CHANGED
      || case when o.support_needs and coalesce(array_length(o.support_types, 1), 0) > 0 then row || 'Type of support need</td><td><strong>' || lla_html(lla_support_types_label(o.support_types)) || '</strong></td></tr>' else '' end
      || row || 'Paying by</td><td>' || lla_html(lla_funding_label(coalesce(o.funding_source, case when o.method <> 'funding' then 'self-pay' end)))  -- CHANGED
      || case when o.ol_school is not null then ' · ' || lla_html(o.ol_school) else '' end || '</td></tr>'
      || case when o.support_needs then row || 'About their child</td><td>' || coalesce(nullif(lla_html(o.support_notes), ''), '(not given)') || '</td></tr>' else '' end
      || '</table>'
      -- CHANGED: what this family told us on earlier registrations
      || case when hist <> '' then '<p><strong>Told us before:</strong></p><ul style="padding-left:20px">' || hist || '</ul>' else '' end
      || lla_order_items_staff_html(o)
      || case when o.method = 'funding' then
           '<p><strong>Spot held, no payment taken.</strong> After your first call, text or email, set <em>contact_attempted_at</em> on this order in Supabase: '
           || 'the hold then ends 48 hours later unless they reply. When they reply, set <em>family_replied_at</em> (holds 30 more days). '
           || 'When funding is approved or the family pays, set <em>status</em> to <em>paid</em>.</p>'
         else '<p>This family is paying themselves (' || case o.method when 'etransfer' then 'e-Transfer' else 'card' end || '), so their payment hold works as usual.</p>' end
      || '<p style="color:#6b7280;font-size:13px">Order ' || o.id || '</p>'),
    o.email);

  if o.method = 'funding' then
    perform send_email(array[o.email],
      'We''ve received ' || case when one then (o.items->0->>'child') || '''s registration for ' || (o.items->0->>'name') else 'your registration for ' || lla_join(kids) end,
      lla_email_wrap(
        '<p>Hi ' || lla_html(split_part(trim(o.parent_name), ' ', 1)) || ',</p>'
        || '<p>Thank you for registering ' || lla_html(lla_join(kids)) || ' with Living Learning Academy! We''re glad you''re here.</p>'
        || lla_order_items_html(o, false)
        || lla_where_note(o)
        || lla_funding_course_text(o)
        || case when o.support_needs then '<p>Because you told us your child has a disability or additional support needs, someone from our support team will contact you '
                else '<p>Because you''re using ' || lla_html(lla_funding_label(o.funding_source)) || ', someone from our support team will contact you ' end
        || '(you asked: <strong>' || lla_html(o.best_contact) || '</strong>) to:</p>'
        || '<ul style="padding-left:20px">'
        || case when o.support_needs then '<li>talk about what helps your child do well, including whether a support worker would help in class'
             || case when 'autism' = any(coalesce(o.support_types, '{}')) or o.funding_source = 'autism-funding'
                     then ' and how we can best support children with autism (ASD)' else '' end || '</li>' else '' end
        || '<li>connect the course to your child''s IEP goals, if they have an IEP</li>'
        || '<li>help you with the next steps for ' || lla_html(lla_funding_label(o.funding_source)) || '</li></ul>'
        || case o.funding_source
             when 'ol-school' then '<p><strong>Helpful next step:</strong> let your OL teacher know you''d like to use your child''s learning funds for this course, as schools approve providers before services begin. If your teacher asks for anything from us, just let us know.</p>'
             when 'autism-funding' then '<p><strong>Helpful next step:</strong> Autism Funding asks families to authorize a provider before services begin. We''ll walk you through it when we talk.</p>'
             else '' end
        || '<p><strong>' || case when one then 'Your spot is' else 'Your spots are' end || ' held while we connect.</strong> '
        || 'If we attempt to reach you and don''t hear back within 48 hours of our call, we will release your ' || case when one then 'spot' else 'spots' end || '. You can always email '  -- CHANGED: new wording
        || '<a href="mailto:support@livinglearningacademy.com">support@livinglearningacademy.com</a> to set up a call and rejoin if spots are still available.</p>'
        || '<p>Warmly,<br>The LLA Support Team</p>'),
      'support@livinglearningacademy.com');
  end if;
exception when others then
  raise warning 'support emails failed: %', sqlerrm;  -- never block a registration because of email
end $$;


revoke all on function public.lla_send_support_received(uuid) from public, anon, authenticated;
