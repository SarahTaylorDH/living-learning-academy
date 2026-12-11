-- support@'s "Call needed" email waits until the registration is complete.
--
-- Before: a family with support needs who reached checkout (e-Transfer or card) set off the "Call needed"
-- email right away, even if they never paid.
-- Now:
--   * Paying families (e-Transfer or card): support@ gets "Call needed" once the order is paid.
--   * Funding families: unchanged. Submitting the funding registration IS completing it (no payment),
--     so support@ still hears right away.
--   * $0 orders (e.g. LLAFAMILY100): they're confirmed at checkout, so support@ hears then.
-- Orders placed before this runs already sent their "Call needed" email at checkout, so they don't get a second one.
-- Run this in the Supabase SQL editor. Safe to run more than once.

-- When this fix started. Created once, on the first run.
do $start$
begin
  if to_regprocedure('public.lla_support_call_after_paid_start()') is null then
    execute format('create function public.lla_support_call_after_paid_start() returns timestamptz language sql immutable as %L',
                   format('select %L::timestamptz', now()));
  end if;
end $start$;

do $migration$
declare edits text[][]; fn text; def text; i int; n int;
begin
  edits := array[
    -- create_order: only funding registrations call for support straight away
    ['create_order(jsonb)',
     $e$  if v_support or meth = 'funding' or lla_support_history(oid) <> '' then perform lla_send_support_received(oid); end if;$e$,
     $e$  -- CHANGED (20261209010000): paying families call for support once they've paid (orders_after_paid)
  if meth = 'funding' then perform lla_send_support_received(oid); end if;$e$],
    -- orders_after_paid: paying families with support needs, once paid
    ['orders_after_paid()',
     $e$  if upper(coalesce(new.discount_code, '')) = 'LLAFAMILY100' then$e$,
     $e$  -- Support needs (now or on an earlier registration): ask support@ to call, now that the registration is complete.
  if new.method <> 'funding' and new.created_at >= lla_support_call_after_paid_start()
     and (coalesce(new.support_needs, false) or lla_support_history(new.id) <> '') then
    perform lla_send_support_received(new.id);
  end if;
  if upper(coalesce(new.discount_code, '')) = 'LLAFAMILY100' then$e$],
    -- lla_send_support_received: say the family has paid
    ['lla_send_support_received(uuid)',
     $e$'<p>This family is paying themselves (' || case o.method when 'etransfer' then 'e-Transfer' else 'card' end || '), so their payment hold works as usual.</p>'$e$,
     $e$'<p>This family has paid (' || case when o.total_cents = 0 then 'no payment needed' when o.method = 'etransfer' then 'e-Transfer' else 'card' end || '), so their registration is complete.</p>'$e$]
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
