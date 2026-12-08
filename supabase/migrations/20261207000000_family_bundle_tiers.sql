-- Bundle & Save: tiered family discount.
--
-- What changes:
--   * create_order: a household's 1st course this term is full price, the 2nd is 10% off, the 3rd and more are 15% off.
--     Courses count across all children in the household, including courses registered earlier this term.
--     Each order line still records the rate it got ("family_percent").
--   * lla_send_order_instructions, lla_payment_text, lla_order_staff_html: call it "Bundle & Save".
--   * household_course_count(): new. The register page uses it to show the right rate before checkout.
-- Nothing else changes: one discount per course (a bigger code still wins), same household rule,
-- and existing orders keep their prices.
-- Run this in the Supabase SQL editor. Safe to run more than once.

create or replace function public.household_course_count(p_email text, p_phone text, p_term text default 'winter-2027')
returns integer language sql stable security definer set search_path to 'public' as $function$
  select count(*)::int from public.registrations r
  where r.term = p_term and not r.cancelled and r.released_at is null
    and public.household_key(r.email, r.phone) = public.household_key(p_email, p_phone);
$function$;
revoke all on function public.household_course_count(text, text, text) from public;
grant execute on function public.household_course_count(text, text, text) to anon, service_role;

do $migration$
declare
  edits text[][] := array[
    -- function, old text, new text
    ['create_order(jsonb)',
     $e$-- One discount per course, never two together: the automatic 15% family discount$e$,
     $e$-- One discount per course, never two together: the automatic Bundle & Save discount (10% on the household's 2nd course this term, 15% on the 3rd and more)$e$],
    ['create_order(jsonb)',
     $e$fam := case when reg.family_discount then 15 else 0 end;$e$,
     $e$fam := case when not reg.family_discount then 0
                   when (select count(*) from public.registrations r2
                          where r2.term = reg.term and not r2.cancelled and r2.released_at is null and r2.id <> reg.id
                            and public.household_key(r2.email, r2.phone) = public.household_key(reg.email, reg.phone)) >= 2 then 15
                   else 10 end;$e$],
    ['lla_send_order_instructions(uuid)',
     $e$' (includes your ' || coalesce((select max((x->>'family_percent')::int) from jsonb_array_elements(o.items) x), 10) || '% family discount)'$e$,
     $e$' (includes your Bundle & Save discount)'$e$],
    ['lla_payment_text(registrations)',
     $e$'% family discount on this course'$e$,
     $e$'% Bundle & Save discount on this course'$e$],
    ['lla_order_staff_html(uuid)',
     $e$|| '% family discount' else '' end$e$,
     $e$|| '% Bundle & Save' else '' end$e$]
  ];
  fn text; def text; i int; n int;
begin
  for i in 1 .. array_length(edits, 1) loop
    fn := 'public.' || edits[i][1];
    def := pg_get_functiondef(fn::regprocedure);
    if position(edits[i][3] in def) > 0 then continue; end if;   -- already done
    n := (length(def) - length(replace(def, edits[i][2], ''))) / length(edits[i][2]);
    if n <> 1 then raise exception 'Expected to find this once in %, found % times: %', fn, n, edits[i][2]; end if;
    execute replace(def, edits[i][2], edits[i][3]);
  end loop;
end $migration$;
