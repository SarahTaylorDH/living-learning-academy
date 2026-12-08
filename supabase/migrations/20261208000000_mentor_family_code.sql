-- LLAFAMILY100: free courses for LLA mentor families, and $0 orders.
--
-- What this adds:
--   * discount_codes.per_household_term: how many courses a household can get with a code each term (empty = no limit).
--     discount_check refuses the code once the household has used it that many times this term (reason 'limit'),
--     and tells the register page how many uses are left ("uses_left").
--   * The code LLAFAMILY100: 100% off one course per use, up to 2 courses per household per term,
--     with the notice "Material costs may still be applicable and will be discussed before class begins."
-- What changes in existing code:
--   * create_order: a code with uses left can cover that many courses in one order.
--     An order with nothing to pay is confirmed right away (no e-Transfer instructions; card can't take $0).
--   * lla_send_thank_you: a $0 order says "No payment needed" instead of "Paid in full: $0".
--   * orders_after_paid: staff get a short "LLAFAMILY100 used" email, so they can talk about material costs.
--   * discount_codes: a percent code can now be up to 100% off (was 90%).
-- Run this in the Supabase SQL editor. Safe to run more than once.

alter table public.discount_codes add column if not exists per_household_term integer;

-- Codes were capped at 90% off. LLAFAMILY100 is 100% off, so allow up to 100.
alter table public.discount_codes drop constraint if exists discount_codes_percent_check;
alter table public.discount_codes add constraint discount_codes_percent_check check (percent >= 1 and percent <= 100);

insert into public.discount_codes (code, percent, first_time_only, active, notice, notes, single_use, all_courses, per_household_term)
select 'LLAFAMILY100', 100, false, true,
       'This code is for families of LLA mentors. Material costs may still be applicable and will be discussed before class begins.',
       'LLA mentor families: 100% off one course per use, up to 2 courses per household per term. Material costs discussed before class begins.',
       false, false, 2
where not exists (select 1 from public.discount_codes where code = 'LLAFAMILY100');

do $migration$
declare
  used_sql text := $s$(select count(*)::int from public.registrations r
      where r.discount_code = d.code and r.term = 'winter-2027' and not r.cancelled and (r.paid or r.released_at is null)
        and household_key(r.email, r.phone) = household_key(p_email, p_phone))$s$;
  edits text[][];
  fn text; def text; i int; n int;
begin
  edits := array[
    -- function, old text, new text
    ['discount_check(text,text,text)',
     $e$  if d.first_time_only and exists ($e$,
     $e$  -- Limited per household per term (LLAFAMILY100: 2). The term is the one registration is open for.
  if d.per_household_term is not null and $e$ || used_sql || $e$ >= d.per_household_term then
    return jsonb_build_object('ok', false, 'reason', 'limit');
  end if;
  if d.first_time_only and exists ($e$],
    ['discount_check(text,text,text)',
     $e$'all_courses', d.all_courses, 'notice', d.notice);$e$,
     $e$'all_courses', d.all_courses, 'notice', d.notice,
    'uses_left', case when d.per_household_term is not null then d.per_household_term - $e$ || used_sql || $e$ end);$e$],
    ['create_order(jsonb)',
     $e$  last_cents int := 0;$e$,
     $e$  last_cents int := 0;
  code_n   int := 0;   -- courses this order's code has covered
  uses_left int;       -- for codes limited per household per term$e$],
    ['create_order(jsonb)',
     $e$    select * into d from public.discount_codes where code = dc->>'code';$e$,
     $e$    select * into d from public.discount_codes where code = dc->>'code';
    uses_left := (dc->>'uses_left')::int;$e$],
    ['create_order(jsonb)',
     $e$elsif coalesce(d.percent, 0) > fam and (d.all_courses or not code_used) then$e$,
     $e$elsif coalesce(d.percent, 0) > fam and (d.all_courses or code_n < coalesce(uses_left, 1)) then$e$],
    ['create_order(jsonb)',
     $e$code_used := true; last_pct :=$e$,
     $e$code_used := true; code_n := code_n + 1; last_pct :=$e$],
    ['create_order(jsonb)',
     $e$  if meth = 'etransfer' then perform lla_send_order_instructions(oid); end if;$e$,
     $e$  -- Nothing to pay (for example LLAFAMILY100 covers every course): confirm it now. Card can't take $0.
  if v_total + fund = 0 and meth <> 'funding' then
    if meth = 'card' then raise exception 'free_order_not_card'; end if;
    update public.orders set status = 'paid' where id = oid;
  elsif meth = 'etransfer' then perform lla_send_order_instructions(oid); end if;$e$],
    ['lla_send_thank_you(uuid)',
     $e$  pay := case$e$,
     $e$  pay := case
    when o.method <> 'funding' and o.total_cents = 0 then 'No payment needed: your discount code covers '
      || case when one then 'this course' else 'these courses' end || '. Material costs may still be applicable and will be discussed before class begins.'$e$],
    ['lla_send_thank_you(uuid)',
     $e$case when o.method = 'funding' then 'Your registration is confirmed' else 'Your payment is in' end$e$,
     $e$case when o.method = 'funding' or o.total_cents = 0 then 'Your registration is confirmed' else 'Your payment is in' end$e$],
    ['orders_after_paid()',
     $e$  if upper(coalesce(new.discount_code, '')) = 'ISAAC10' then$e$,
     $e$  if upper(coalesce(new.discount_code, '')) = 'LLAFAMILY100' then
    perform send_email(lla_staff_emails(),
      'LLAFAMILY100 used by ' || lla_html(new.parent_name),
      lla_email_wrap('<p><strong>The mentor family code LLAFAMILY100 was used.</strong> Please talk with the family about any material costs before class begins.</p>'
        || '<p>' || lla_html(new.parent_name) || ' · ' || lla_html(new.email) || ' · ' || lla_html(new.phone) || '<br>'
        || lla_html(lla_join(lla_order_children(new))) || '<br>'
        || 'Order total: <strong>' || lla_money(new.total_cents) || '</strong></p>'),
      new.email);
  end if;
  if upper(coalesce(new.discount_code, '')) = 'ISAAC10' then$e$]
  ];
  for i in 1 .. array_length(edits, 1) loop
    fn := 'public.' || edits[i][1];
    def := pg_get_functiondef(fn::regprocedure);
    if position(edits[i][3] in def) > 0 then continue; end if;   -- already done
    n := (length(def) - length(replace(def, edits[i][2], ''))) / length(edits[i][2]);
    if n <> 1 then raise exception 'Expected to find this once in %, found % times: %', fn, n, edits[i][2]; end if;
    execute replace(def, edits[i][2], edits[i][3]);
  end loop;
end $migration$;
