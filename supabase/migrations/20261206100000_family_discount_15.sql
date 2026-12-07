-- Family discount: 15% off each additional course in a household (was 10%).
--
-- What changes:
--   * create_order: new registrations get 15% off each course after the first one in a household, this term.
--     Each order line now also records the rate it got ("family_percent"), so emails always show the right number.
--   * lla_send_order_instructions, lla_payment_text, lla_order_staff_html: show the rate the order actually got.
--     Orders made before this change got 10%, and their emails keep saying 10%.
-- Nothing else changes: one discount per course (a bigger code such as LLAFAMILY20 still wins), same household rule,
-- and existing orders keep their prices.
-- Run this in the Supabase SQL editor. Safe to run more than once.

do $migration$
declare
  edits text[][] := array[
    -- function, old text, new text
    ['create_order(jsonb)',
     '-- One discount per course, never two together: the automatic 10% family discount',
     '-- One discount per course, never two together: the automatic 15% family discount'],
    ['create_order(jsonb)',
     'fam := case when reg.family_discount then 10 else 0 end;',
     'fam := case when reg.family_discount then 15 else 0 end;'],
    ['create_order(jsonb)',
     '''family_discount'', (reg.family_discount and not applied),',
     '''family_discount'', (reg.family_discount and not applied), ''family_percent'', case when reg.family_discount and not applied then fam end,'],
    ['lla_send_order_instructions(uuid)',
     ''' (includes your 10% family discount)''',
     ''' (includes your '' || coalesce((select max((x->>''family_percent'')::int) from jsonb_array_elements(o.items) x), 10) || ''% family discount)'''],
    ['lla_payment_text(registrations)',
     ''', 10% family discount on this course''',
     ''', '' || coalesce((select x->>''family_percent'' from jsonb_array_elements(o.items) x where x->>''registration_id'' = r.id::text), ''10'') || ''% family discount on this course'''],
    ['lla_order_staff_html(uuid)',
     '''<br>10% family discount''',
     '''<br>'' || coalesce((select x->>''family_percent'' from public.orders o2, jsonb_array_elements(o2.items) x where o2.id = r.order_id and x->>''registration_id'' = r.id::text), ''10'') || ''% family discount''']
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
