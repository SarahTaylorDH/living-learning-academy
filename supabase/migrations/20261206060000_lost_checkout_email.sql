-- Card checkouts that were never finished: a second email once the spots are released.
--
-- What this adds (nothing existing is changed):
--   * orders.lost_checkout_email_sent_at: when the "spot released" email went out.
--     Orders already released before this file was run are marked as done, so nobody gets a late email.
--   * send_lost_checkout_emails(): for card orders whose spots were released in the last 2 days,
--     emails the family once: "Eilon's spot has been released", their classes (When / Where: Langley Hub,
--     Walnut Grove), and a "Register Eilon" button to livinglearningacademy.com/register/.
--     A class that is now full says so and offers the waitlist.
--     A class the child is already booked into again (paid, or a new checkout under way) is left out;
--     if that is every class, no email is sent.
--   * cron job lla-lost-checkout-emails, every 10 minutes.
-- The first reminder ("You're almost done securing...") is unchanged. e-Transfer and funding orders are not included.
-- Run this in the Supabase SQL editor. Safe to run more than once.

do $$ begin
  if not exists (select 1 from information_schema.columns
                 where table_schema = 'public' and table_name = 'orders' and column_name = 'lost_checkout_email_sent_at') then
    alter table public.orders add column lost_checkout_email_sent_at timestamptz;
    update public.orders set lost_checkout_email_sent_at = now() where status = 'released';
  end if;
end $$;

create or replace function public.send_lost_checkout_emails()
returns integer language plpgsql security definer set search_path to 'public' as $function$
declare o public.orders; items jsonb; kids text[]; one_kid boolean; many boolean; who text; n int := 0;
begin
  for o in
    select ord.* from public.orders ord
    where ord.status = 'released' and ord.method = 'card' and ord.lost_checkout_email_sent_at is null
      and (select max(r.released_at) from public.registrations r where r.order_id = ord.id) > now() - interval '2 days'
  loop
    update public.orders set lost_checkout_email_sent_at = now() where id = o.id;

    -- Leave out any class this child is already booked into again (paid, or still held).
    select coalesce(jsonb_agg(x order by k), '[]'::jsonb) into items
      from jsonb_array_elements(o.items) with ordinality t(x, k)
     where not exists (
       select 1 from public.registrations r2
        where lower(trim(r2.email)) = lower(trim(o.email))
          and r2.course_id = x->>'course_id'
          and lower(trim(r2.child_first_name)) = lower(trim(x->>'child'))
          and r2.order_id is distinct from o.id
          and not r2.cancelled and r2.released_at is null);
    continue when jsonb_array_length(items) = 0;

    kids := array(select distinct x->>'child' from jsonb_array_elements(items) x order by 1);
    one_kid := cardinality(kids) = 1;
    many := jsonb_array_length(items) > 1;
    who := lla_html(lla_join(kids));

    perform send_email(array[o.email],
      case when one_kid then kids[1] || '''s ' || case when many then 'spots have' else 'spot has' end || ' been released'
           else 'Spots released for ' || lla_join(kids) end,
      lla_email_wrap(
        '<p>Hi ' || lla_html(split_part(trim(o.parent_name), ' ', 1)) || ',</p>'
        || '<p>We held ' || case when one_kid then who || '''s ' || case when many then 'spots' else 'spot' end
                                 else 'the spots for ' || who end
        || ' for 24 hours, but checkout wasn''t completed, so we''ve released '
        || case when many then 'them' else 'it' end || ' for other families.</p>'
        || (select string_agg(
              '<div style="border:1px solid #eee7da;border-radius:8px;padding:12px 14px;margin:10px 0">'
              || '<strong>' || lla_html(x->>'name') || '</strong> · ' || lla_html(x->>'child')
              || coalesce('<br><span style="color:#6b7280">When:</span> ' || lla_html(x->>'schedule'), '')
              || '<br><span style="color:#6b7280">Where:</span> Langley Hub, Walnut Grove'
              || case when c.capacity is not null and c.capacity - spots_taken(c.course_id) <= 0
                      then '<br><em>This class is now full. Reply and we''ll add ' || lla_html(x->>'child') || ' to the waitlist.</em>'
                      else '' end
              || '</div>', '' order by k)
            from jsonb_array_elements(items) with ordinality t(x, k)
            left join public.course_capacity c on c.course_id = x->>'course_id')
        || '<p><strong>Still interested?</strong> Good news: while spots last, you can register '
        || case when one_kid then who else 'them' end || ' again in just a few minutes:</p>'
        || '<p style="margin:22px 0"><a href="https://livinglearningacademy.com/register/" style="background:#b8924a;color:#fff;text-decoration:none;padding:12px 22px;border-radius:6px;font-weight:bold;display:inline-block">'
        || case when one_kid then 'Register ' || who else 'Register again' end || '</a></p>'
        || '<p>If you ran into a problem with payment, or have any questions, just reply to this email and we''ll be happy to help.</p>'
        || '<p>We''d love to have ' || who || ' join us!</p>'
        || '<p>Blessings,<br>The LLA Team</p>'));
    n := n + 1;
  end loop;
  return n;
end $function$;
revoke all on function public.send_lost_checkout_emails() from public, anon, authenticated;

select cron.schedule('lla-lost-checkout-emails', '*/10 * * * *', 'select public.send_lost_checkout_emails();');
