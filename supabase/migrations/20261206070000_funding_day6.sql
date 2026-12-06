-- Funding families: a day-6 check-in to support@, and a "hold until funded" switch.
--
-- What this adds:
--   * orders.funding_hold_confirmed_at: when LLA confirmed the family is pursuing funding.
--     Their spots are then held with no end date, until staff mark them paid or cancel them.
--   * orders.funding_day6_sent_at: when the day-6 check-in went to support@.
--   * lla_hold_for_funding('family@email'): one line for staff to run in the SQL editor.
--     Holds every funding spot for that family until funded, puts back any that were released
--     (if the class still has room), and records that the family replied.
--   * send_funding_day6_reminders(): one day before a funding family's spots would be released,
--     emails support@ once per family, signed by Ariyah (replies go to ariyahtaylorlla@gmail.com),
--     asking: 1) intake done and funding under way, 2) called but no reply, or 3) not called yet.
--   * cron job lla-funding-day6, every 10 minutes.
-- What changes in existing code (one line):
--   * orders_support_hold: does nothing for a family already held until funded,
--     so a later call note can't shorten their hold.
-- Nothing else changes: the 7-day hold, the 48-hour and 30-day rules, and the release emails work as before.
-- Run this in the Supabase SQL editor. Safe to run more than once.

alter table public.orders add column if not exists funding_hold_confirmed_at timestamptz;
alter table public.orders add column if not exists funding_day6_sent_at timestamptz;

create or replace function public.orders_support_hold()
returns trigger language plpgsql security definer set search_path to 'public' as $function$
declare until_at timestamptz;
begin
  if new.method <> 'funding' or new.status <> 'pending' then return new; end if;
  if new.funding_hold_confirmed_at is not null then return new; end if;  -- CHANGED: held until funded
  if new.family_replied_at is not null and old.family_replied_at is null then
    until_at := new.family_replied_at + interval '30 days';
  elsif new.contact_attempted_at is not null and old.contact_attempted_at is null and new.family_replied_at is null then
    until_at := new.contact_attempted_at + interval '48 hours';
  else
    return new;
  end if;
  update public.registrations set hold_expires_at = until_at
   where order_id = new.id and not paid and not cancelled and released_at is null;
  return new;
end $function$;

create or replace function public.lla_hold_for_funding(p_email text)
returns text language plpgsql security definer set search_path to 'public' as $function$
declare o public.orders; r public.registrations; cap int; n int := 0;
begin
  for o in
    select * from public.orders
    where lower(trim(email)) = lower(trim(p_email)) and method = 'funding' and status in ('pending', 'released')
    order by created_at
  loop
    -- Put back spots that were released, if the class still has room.
    for r in select * from public.registrations where order_id = o.id and not paid and not cancelled and released_at is not null loop
      select capacity into cap from public.course_capacity where course_id = r.course_id for update;
      if public.spots_taken(r.course_id) >= cap then
        raise exception '% is full, so % can''t be put back. Nothing was changed.', r.course_name, r.child_first_name;
      end if;
      update public.registrations set released_at = null where id = r.id;
    end loop;
    update public.registrations set hold_expires_at = 'infinity' where order_id = o.id and not paid and not cancelled;
    update public.orders
       set status = 'pending', funding_hold_confirmed_at = coalesce(funding_hold_confirmed_at, now()),
           family_replied_at = coalesce(family_replied_at, now()), release_email_sent_at = null
     where id = o.id;
    n := n + 1;
  end loop;
  if n = 0 then raise exception 'No funding registrations found for %. Nothing was changed.', p_email; end if;
  return n || ' order(s) for ' || p_email || ' are now held until funded.';
end $function$;
revoke all on function public.lla_hold_for_funding(text) from public, anon, authenticated;

create or replace function public.send_funding_day6_reminders()
returns integer language plpgsql security definer set search_path to 'public' as $function$
declare fam record; o public.orders; kids text[]; items text; spots int; replied timestamptz; tried timestamptz; n int := 0;
  row text := '<tr><td style="padding:3px 14px 3px 0;color:#6b7280;vertical-align:top">';
begin
  for fam in
    select lower(trim(ord.email)) as email, min(r.hold_expires_at) as release_at, array_agg(distinct ord.id) as ids
      from public.orders ord join public.registrations r on r.order_id = ord.id
     where ord.method = 'funding' and ord.status = 'pending'
       and ord.funding_hold_confirmed_at is null and ord.funding_day6_sent_at is null
       and not r.paid and not r.cancelled and r.released_at is null
     group by lower(trim(ord.email))
    having min(r.hold_expires_at) > now() and min(r.hold_expires_at) <= now() + interval '24 hours'
  loop
    select * into o from public.orders where id = any(fam.ids) order by created_at desc limit 1;
    kids := array(select distinct x->>'child' from public.orders o2, jsonb_array_elements(o2.items) x where o2.id = any(fam.ids) order by 1);
    select string_agg(lla_order_items_staff_html(o2), '' order by o2.created_at), max(o2.family_replied_at), max(o2.contact_attempted_at)
      into items, replied, tried from public.orders o2 where o2.id = any(fam.ids);
    select count(*) into spots from public.registrations where order_id = any(fam.ids) and not paid and not cancelled and released_at is null;

    perform send_email(lla_support_emails(),
      'Did the ' || regexp_replace(trim(o.parent_name), '^.*\s', '') || ' family start funding? '
        || case when spots = 1 then 'Spot releases' else 'Spots release' end || ' tomorrow',
      lla_email_wrap(
        '<p>Hi team,</p>'
        || '<p><strong>' || lla_html(o.parent_name) || '''s ' || case when spots = 1 then 'spot' else 'spots' end
        || ' for ' || lla_html(lla_join(kids)) || ' will be released tomorrow</strong> ('
        || to_char(fam.release_at at time zone 'America/Vancouver', 'FMDay, FMMonth FMDD "at" FMHH12:MI am') || ', Pacific)'
        || ' unless we tell the system to keep holding them. '
        || case when replied is not null then 'The system shows the family replied on ' || to_char(replied at time zone 'America/Vancouver', 'FMMonth FMDD') || ', but their spots aren''t marked as held until funded.'
                when tried is not null then 'We tried to reach them on ' || to_char(tried at time zone 'America/Vancouver', 'FMMonth FMDD') || ', but the system doesn''t show a reply.'
                else 'The system doesn''t show that we''ve finished their intake call.' end
        || '</p>'
        || '<table style="border-collapse:collapse">'
        || row || 'Parent</td><td>' || lla_html(o.parent_name) || '</td></tr>'
        || row || 'Email</td><td>' || lla_html(o.email) || '</td></tr>'
        || row || 'Phone</td><td>' || lla_html(o.phone) || '</td></tr>'
        || row || 'Best way to reach them</td><td>' || coalesce(nullif(lla_html(o.best_contact), ''), '(not given)') || '</td></tr>'
        || row || 'Funding</td><td>' || lla_html(lla_funding_label(o.funding_source)) || '</td></tr>'
        || row || 'Registered</td><td>' || to_char((select min(created_at) from public.orders where id = any(fam.ids)) at time zone 'America/Vancouver', 'FMMonth FMDD') || '</td></tr>'
        || row || 'Call attempted</td><td>' || coalesce(to_char(tried at time zone 'America/Vancouver', 'FMMonth FMDD'), 'not recorded') || '</td></tr>'
        || row || 'Family replied</td><td>' || coalesce(to_char(replied at time zone 'America/Vancouver', 'FMMonth FMDD'), 'not recorded') || '</td></tr>'
        || '</table>'
        || items
        || '<p><strong>Please reply with 1, 2 or 3:</strong></p>'
        || '<ol style="padding-left:20px">'
        || '<li><strong>Intake done, funding under way.</strong> We''ll hold their ' || case when spots = 1 then 'spot' else 'spots' end || ' until funding comes through.</li>'
        || '<li><strong>We called but haven''t heard back.</strong> Their ' || case when spots = 1 then 'spot will be' else 'spots will be' end || ' released tomorrow as planned.</li>'
        || '<li><strong>We haven''t called yet.</strong> Please call today. The family was told we''d call within 48 hours.</li>'
        || '</ol>'
        || '<p>Thank you!<br>Ariyah</p>'
        || '<p style="color:#6b7280;font-size:13px">To hold their spots yourself, run this in the Supabase SQL editor: '
        || '<code>select lla_hold_for_funding(''' || lla_html(o.email) || ''');</code></p>'),
      'ariyahtaylorlla@gmail.com');

    update public.orders set funding_day6_sent_at = now() where id = any(fam.ids);
    n := n + 1;
  end loop;
  return n;
end $function$;
revoke all on function public.send_funding_day6_reminders() from public, anon, authenticated;

select cron.schedule('lla-funding-day6', '*/10 * * * *', 'select public.send_funding_day6_reminders();');
