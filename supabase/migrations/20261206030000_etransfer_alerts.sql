-- e-Transfer registrations: LLA is told, the family is reminded, and LLA is asked to check when time runs out.
--
-- What changes (everything else is exactly as before):
--   1. New e-Transfer order: payments@ and ariyahtaylorlla@gmail.com (lla_staff_emails) get
--      "e-Transfer expected: $X from <parent> (<children>)" with the amount, sender, message and hold time.
--   2. About 3 hours before the hold ends, the family gets
--      "3 hours left to complete <child>'s registration for <class>". Replies go to payments@.
--   3. When the hold ends and the order isn't marked paid, payments@ and ariyahtaylorlla@gmail.com get
--      "Please check: did <parent> send $X by e-Transfer?" with what to do either way.
--      This replaces the per-child "Spot released (unpaid)" email for e-Transfer orders only.
--   4. etransfers_waiting: every e-Transfer still waiting (or whose time ran out in the last 14 days), staff only.
-- Emails 1-3 are sent by a job that runs every 10 minutes (lla-etransfer-reminders), so each email goes out within 10 minutes.
-- To mark an e-Transfer paid: Supabase > Table Editor > orders, find the order, set status to paid.
-- Run this in the Supabase SQL editor. Safe to run more than once.

alter table public.orders
  add column if not exists etransfer_expected_sent_at timestamptz,
  add column if not exists etransfer_reminder_sent_at timestamptz,
  add column if not exists etransfer_check_sent_at timestamptz;

-- Orders from before this change are already handled: no emails for them.
update public.orders
   set etransfer_expected_sent_at = coalesce(etransfer_expected_sent_at, now()),
       etransfer_reminder_sent_at = coalesce(etransfer_reminder_sent_at, now()),
       etransfer_check_sent_at    = coalesce(etransfer_check_sent_at, now())
 where method = 'etransfer' and status <> 'pending';

-- The amount / to / message table, used in the emails below.
create or replace function public.lla_etransfer_table(o public.orders, p_staff boolean)
returns text language sql stable security definer set search_path = public as $$
  select '<table style="border-collapse:collapse">'
    || '<tr><td style="padding:4px 14px 4px 0;color:#6b7280">Amount</td><td><strong>' || lla_money(o.total_cents) || '</strong></td></tr>'
    || '<tr><td style="padding:4px 14px 4px 0;color:#6b7280">To</td><td><strong>payments@livinglearningacademy.com</strong></td></tr>'
    || '<tr><td style="padding:4px 14px 4px 0;color:#6b7280">' || case when p_staff then 'From' else 'Send it from' end || '</td><td><strong>' || lla_html(coalesce(o.etransfer_from, o.email)) || '</strong></td></tr>'
    || '<tr><td style="padding:4px 14px 4px 0;color:#6b7280">Message</td><td><strong>' || lla_html(coalesce(o.etransfer_message, '')) || '</strong></td></tr>'
    || case when p_staff then
         '<tr><td style="padding:4px 14px 4px 0;color:#6b7280">Parent</td><td>' || lla_html(o.parent_name) || '</td></tr>'
         || '<tr><td style="padding:4px 14px 4px 0;color:#6b7280">Email</td><td>' || lla_html(o.email) || '</td></tr>'
         || '<tr><td style="padding:4px 14px 4px 0;color:#6b7280">Phone</td><td>' || lla_html(o.phone) || '</td></tr>'
       else '' end
    || '</table>';
$$;
revoke all on function public.lla_etransfer_table(public.orders, boolean) from public, anon, authenticated;

create or replace function public.send_etransfer_reminders()
returns int language plpgsql security definer set search_path = public as $$
declare
  o     public.orders;
  kids  text[];
  one   boolean;
  hold  timestamptz;
  holdt text;
  spots text;
  n     int := 0;
begin
  -- 1. New e-Transfer order: tell LLA to watch for it.
  for o in select * from public.orders
            where method = 'etransfer' and status = 'pending' and etransfer_expected_sent_at is null
            order by created_at loop
    begin
      kids := lla_order_children(o);
      select max(hold_expires_at) into hold from public.registrations where order_id = o.id and not cancelled;
      holdt := to_char(hold at time zone 'America/Vancouver', 'FMHH12:MI am "on" Dy, Mon FMDD');
      perform send_email(lla_staff_emails(),
        'e-Transfer expected: ' || lla_money(o.total_cents) || ' from ' || o.parent_name || ' (' || lla_join(kids) || ')',
        lla_email_wrap(
          '<p><strong>New registration, paying by e-Transfer.</strong> Please watch payments@ for this transfer:</p>'
          || lla_etransfer_table(o, true)
          || '<p><strong>Spot held until ' || coalesce(holdt, '(not set)') || ' (Pacific).</strong></p>'
          || lla_order_items_staff_html(o)
          || '<p><strong>When it arrives:</strong> in Supabase, go to Table Editor &gt; <em>orders</em>, find this order (search the parent''s email) and change <em>status</em> to <em>paid</em>. '
          || 'The family then gets their "you''re all set" email with the address, and you get a "Paid" email.</p>'
          || '<p>The family gets a reminder when about 3 hours are left. If time runs out first, you''ll get an email asking you to check whether it arrived.</p>'
          || '<p>Every e-Transfer still waiting is listed in <em>etransfers_waiting</em> in Supabase.</p>'
          || '<p style="color:#6b7280;font-size:13px">Order ' || o.id || '</p>'),
        o.email);
      update public.orders set etransfer_expected_sent_at = now() where id = o.id;
      n := n + 1;
    exception when others then
      raise warning 'e-Transfer expected email failed for %: %', o.id, sqlerrm;
    end;
  end loop;

  -- 2. About 3 hours left: remind the family.
  for o in select * from public.orders ord
            where ord.method = 'etransfer' and ord.status = 'pending' and ord.etransfer_reminder_sent_at is null
              and (select min(r.hold_expires_at) from public.registrations r
                    where r.order_id = ord.id and not r.cancelled and not r.paid and r.released_at is null)
                  between now() and now() + interval '3 hours'
            order by ord.created_at loop
    begin
      kids := lla_order_children(o);
      one := jsonb_array_length(o.items) = 1;
      select min(hold_expires_at) into hold from public.registrations
       where order_id = o.id and not cancelled and not paid and released_at is null;
      holdt := to_char(hold at time zone 'America/Vancouver', 'FMHH12:MI am "on" Dy, Mon FMDD');
      perform send_email(array[o.email],
        '3 hours left to complete ' || case when one then (o.items->0->>'child') || '''s registration for ' || (o.items->0->>'name')
                                            else 'your registration for ' || lla_join(kids) end,
        lla_email_wrap(
          '<p>Hi ' || lla_html(split_part(trim(o.parent_name), ' ', 1)) || ',</p>'
          || '<p>Just a friendly reminder: we haven''t received your e-Transfer yet. You have <strong>about 3 hours left</strong> to complete registration before '
          || case when one then lla_html(o.items->0->>'child') || '''s spot is' else 'your children''s spots are' end || ' released.</p>'
          || '<p><strong>' || case when one then 'Your spot is' else 'Your spots are' end || ' held until ' || coalesce(holdt, '(not set)') || ' (Pacific).</strong></p>'
          || lla_order_items_html(o, false)
          || '<p><strong>How to pay:</strong> send an Interac e-Transfer</p>'
          || lla_etransfer_table(o, false)
          || '<p>Please include the message above so we can match your payment to your registration.</p>'
          || '<p><strong>Already sent it?</strong> Thank you! There''s nothing more to do. We''ll email you as soon as it arrives.</p>'
          || '<p>Questions, or need a little more time? Just reply to this email.</p>'
          || '<p>Warmly,<br>The LLA Team</p>'),
        'payments@livinglearningacademy.com');
      update public.orders set etransfer_reminder_sent_at = now() where id = o.id;
      n := n + 1;
    exception when others then
      raise warning 'e-Transfer reminder failed for %: %', o.id, sqlerrm;
    end;
  end loop;

  -- 3. Time ran out and it isn't marked paid: ask LLA to check whether it arrived.
  for o in select * from public.orders ord
            where ord.method = 'etransfer' and ord.status in ('pending', 'released') and ord.etransfer_check_sent_at is null
              and exists (select 1 from public.registrations r where r.order_id = ord.id and not r.cancelled)
              and not exists (select 1 from public.registrations r where r.order_id = ord.id and not r.cancelled
                                and (r.paid or r.hold_expires_at > now()))
            order by ord.created_at loop
    begin
      kids := lla_order_children(o);
      select max(hold_expires_at) into hold from public.registrations where order_id = o.id and not cancelled;
      holdt := to_char(hold at time zone 'America/Vancouver', 'FMHH12:MI am "on" Dy, Mon FMDD');
      select string_agg(lla_html(c.course_name) || ': <strong>' || greatest(c.capacity - public.spots_taken(c.course_id), 0) || '</strong>', '<br>' order by c.course_name)
        into spots
        from public.course_capacity c
       where c.course_id in (select x->>'course_id' from jsonb_array_elements(o.items) x);
      perform send_email(lla_staff_emails(),
        'Please check: did ' || o.parent_name || ' send ' || lla_money(o.total_cents) || ' by e-Transfer? (' || lla_join(kids) || ')',
        lla_email_wrap(
          '<p><strong>Time to pay ran out at ' || coalesce(holdt, '(not set)') || ' (Pacific), and this e-Transfer registration isn''t marked paid.</strong> '
          || 'Please check the payments@ inbox (and the bank) for this transfer:</p>'
          || lla_etransfer_table(o, true)
          || lla_order_items_staff_html(o)
          || '<p><strong>Spots left right now:</strong><br>' || coalesce(spots, '(unknown)') || '</p>'
          || '<p><strong>If the e-Transfer arrived:</strong> in Supabase, go to Table Editor &gt; <em>orders</em>, find this order (search the parent''s email) and change <em>status</em> to <em>paid</em>. '
          || 'Their spot comes back, the family gets their "you''re all set" email with the address, and you get a "Paid" email. '
          || 'If a class above shows 0 spots left, contact the family before marking it paid.</p>'
          || '<p><strong>If it didn''t arrive:</strong> there''s nothing to do. The spot is open for another family, and this family can register again if spots are still available.</p>'
          || '<p style="color:#6b7280;font-size:13px">Order ' || o.id || '</p>'),
        o.email);
      update public.orders set etransfer_check_sent_at = now() where id = o.id;
      n := n + 1;
    exception when others then
      raise warning 'e-Transfer check email failed for %: %', o.id, sqlerrm;
    end;
  end loop;

  return n;
end $$;
revoke all on function public.send_etransfer_reminders() from public, anon, authenticated;

-- CHANGED: e-Transfer orders get the one "Please check: did they pay?" email above instead of this per-child email.
create or replace function public.registrations_after_release()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if new.order_id is not null and new.payment_choice = 'etransfer' then return new; end if;  -- CHANGED (20261206030000)
  perform send_email(
    lla_staff_emails(),
    'Spot released (unpaid): ' || new.child_first_name || ' ' || new.child_last_name || ', ' || new.course_name,
    lla_email_wrap('<p><strong>An unpaid registration''s hold ran out</strong>, so the spot is open again.</p>'
      || '<p>' || lla_html(new.parent_name) || ' · ' || lla_html(new.email) || ' · ' || lla_html(new.phone) || '<br>'
      || 'Chose: ' || lla_html(lla_payment_text(new)) || '</p>'
      || '<p>If they did pay, mark the registration paid in Supabase and clear released_at.</p>'),
    new.email);
  return new;
exception when others then
  raise warning 'release email failed: %', sqlerrm;
  return new;
end $$;

-- Every e-Transfer still waiting, or whose time ran out in the last 14 days. Staff only.
create or replace view public.etransfers_waiting as
select o.parent_name, o.email, o.phone,
       lla_money(o.total_cents) as amount,
       coalesce(o.etransfer_from, o.email) as etransfer_from,
       o.etransfer_message,
       lla_join(lla_order_children(o)) as children,
       (select string_agg(x->>'name', ', ') from jsonb_array_elements(o.items) x) as classes,
       to_char(h.hold at time zone 'America/Vancouver', 'Mon FMDD, FMHH12:MI am') as hold_until_pacific,
       case when h.hold > now() then 'waiting: spot held' else 'time ran out: check if it arrived' end as hold_status,
       o.created_at, o.id as order_id
from public.orders o
cross join lateral (select max(r.hold_expires_at) as hold from public.registrations r where r.order_id = o.id and not r.cancelled) h
where o.method = 'etransfer'
  and (o.status = 'pending' or (o.status = 'released' and h.hold > now() - interval '14 days'))
order by h.hold;
revoke all on public.etransfers_waiting from public, anon, authenticated;

select cron.unschedule(jobid) from cron.job where jobname = 'lla-etransfer-reminders';
select cron.schedule('lla-etransfer-reminders', '*/10 * * * *', 'select public.send_etransfer_reminders();');
