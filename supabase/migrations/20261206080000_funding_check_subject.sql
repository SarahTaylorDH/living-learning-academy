-- Day-6 funding email to support@: clearer subject that leads with the point.
--
-- What changes (everything else is exactly as before):
--   * subject: "Funding check: Did the Davidson family complete intake? Spots release tomorrow"
--     (was "Did the Davidson family start funding? Spots release tomorrow").
-- Run this in the Supabase SQL editor. Safe to run more than once.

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
      'Funding check: Did the ' || regexp_replace(trim(o.parent_name), '^.*\s', '') || ' family complete intake? '  -- CHANGED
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
