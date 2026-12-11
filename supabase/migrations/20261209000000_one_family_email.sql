-- One email per family, funding emails in the funding source's own words, and the per-class funding rule.
--
-- What this adds:
--   * send_family_emails() (every 5 minutes, job lla-family-emails):
--     1. Once a family has finished checking out (no new order for 5 minutes), ONE e-Transfer email for every
--        child they're paying for: each child, course and cost with the Bundle & Save breakdown, any Enrollment Fund
--        gift, and one total to send. Children with support needs stay in this email, with an intake-call line.
--        Children using funding get their own registration email instead, and the family email says
--        "Separate registration email for ...". Staff get one matching "e-Transfer expected" email.
--     2. When a family's e-Transfer orders are marked paid: ONE "You're all set" email for all of them.
--   * lla_mark_paid('family@email', 'Your name'): staff mark every unpaid e-Transfer order for that family paid at once.
--   * Funding: the family chooses to hold the spot (their child can start classes while funding is pending, and
--     they agree that if funding is denied they pay for the classes attended, at the course's per-class rate)
--     or to apply for funding approval without holding a spot. Indigenous funding is a new choice.
--   * lla_funding_denied('family@email', 'Child first name', classes_attended): when funding is denied, the family
--     gets one email with the amount owed (classes attended x per-class rate) and the choice to continue or withdraw.
--   * Funding emails use the wording for each funding source:
--       ASD funding: Life and Social Skills group tutoring sessions
--       OL School, Indigenous and other funding: Life and Social Skills group sessions to support Career Education
--       IEP: Life and Social Support group tutor sessions / extra needs
--   * Referral wording: "$20 off a future LLA course, product or event."
-- What changes in existing code:
--   * create_order: no e-Transfer email straight away (send_family_emails sends one per family);
--     records the funding hold choice and agreement; "apply only" registrations don't take a spot.
--   * orders_after_paid: e-Transfer orders wait for the one combined "You're all set" email.
--   * lla_send_support_received: the family's funding email moved to send_family_emails (support@'s email is unchanged).
--   * send_etransfer_reminders: newer orders get the combined staff email instead of one per order.
--   * send_checkout_reminders: an "apply only" funding order isn't treated as released.
--   * lla_send_thank_you: new referral wording.
-- Orders placed before this runs keep the old emails (lla_family_emails_start marks the moment it ran).
-- Run this in the Supabase SQL editor. Safe to run more than once.

-- 1. When this change started. Created once, on the first run.
do $start$
begin
  if to_regprocedure('public.lla_family_emails_start()') is null then
    execute format('create function public.lla_family_emails_start() returns timestamptz language sql immutable as %L',
                   format('select %L::timestamptz', now()));
  end if;
end $start$;

-- 2. New columns.
alter table public.orders add column if not exists family_email_sent_at timestamptz;
alter table public.orders add column if not exists hold_spot boolean not null default true;
alter table public.orders add column if not exists funding_hold_ack_at timestamptz;
alter table public.orders add column if not exists funding_hold_ack_text text;
alter table public.orders add column if not exists funding_denied_at timestamptz;

-- 3. Indigenous funding.
alter table public.orders drop constraint if exists orders_funding_source_check;
alter table public.orders add constraint orders_funding_source_check
  check (funding_source = any (array['self-pay', 'ol-school', 'iep', 'autism-funding', 'indigenous', 'other']));

create or replace function public.lla_funding_label(p text) returns text language sql immutable as $f$
  select case p
    when 'self-pay' then 'Paying themselves'
    when 'ol-school' then 'OL School funding'
    when 'iep' then 'IEP funding'
    when 'autism-funding' then 'ASD funding'
    when 'indigenous' then 'Indigenous funding'
    when 'other' then 'Other funding'
    else coalesce(p, '(not given)') end;
$f$;

-- 4. Per-class rate: the course's full price divided by its 8 classes ($278 / 8 = $34.75).
create or replace function public.lla_classes_per_course() returns int language sql immutable as $f$ select 8 $f$;
create or replace function public.lla_class_rate(p_course text) returns int
language sql stable set search_path to 'public' as $f$
  select round(coalesce((select price_cents from public.course_capacity where course_id = p_course), 27800)::numeric / lla_classes_per_course())::int;
$f$;
-- The rate(s) for an order's courses, e.g. "$34.75 per class".
create or replace function public.lla_order_rate_text(o public.orders) returns text
language sql stable set search_path to 'public' as $f$
  select coalesce(string_agg(distinct lla_money(lla_class_rate(x->>'course_id')), ' or '), lla_money(3475)) || ' per class'
    from jsonb_array_elements(o.items) x;
$f$;

-- 5. Each funding source's own words for the course.
create or replace function public.lla_funding_wording(p text) returns text language sql immutable as $f$
  select case p
    when 'autism-funding' then 'Life and Social Skills group tutoring sessions'
    when 'iep' then 'Life and Social Support group tutor sessions / extra needs'
    else 'Life and Social Skills group sessions to support Career Education' end;
$f$;

create or replace function public.lla_funding_course_text(o public.orders) returns text
language sql stable set search_path to 'public' as $f$
  select '<p>' || coalesce(string_agg('<strong>' || lla_html(x->>'name') || '</strong> for ' || lla_html(x->>'child'), '<br>' order by k), '')
    || '<br><span style="color:#6b7280">' || lla_html(lla_funding_wording(o.funding_source)) || '</span></p>'
  from jsonb_array_elements(o.items) with ordinality t(x, k);
$f$;

-- 6. Small helpers for the family emails.
-- Children in an order with support needs (parents describe each child as "First Last: ...").
create or replace function public.lla_support_kids(o public.orders) returns text[]
language sql stable set search_path to 'public' as $f$
  select case when not coalesce(o.support_needs, false) then '{}'::text[]
    else coalesce(nullif(array(
      select distinct x->>'child' from jsonb_array_elements(o.items) x
       where position(lower(coalesce(x->>'child', '') || ' ' || coalesce(x->>'child_last', '') || ':') in lower(coalesce(o.support_notes, ''))) > 0
    ), '{}'::text[]), lla_order_children(o)) end;
$f$;

-- One course's cost, with its discount.
create or replace function public.lla_item_cost(x jsonb) returns text
language sql stable set search_path to 'public' as $f$
  select case when coalesce((x->>'amount_cents')::int, 0) = 0 then 'No charge' else lla_money((x->>'amount_cents')::int) end
    || case when x->>'discount_code' is not null then ' (code ' || lla_html(x->>'discount_code') || ')'
            when coalesce((x->>'family_discount')::boolean, false) then ' (' || coalesce(x->>'family_percent', '10') || '% Bundle &amp; Save)'
            else '' end;
$f$;

-- Table rows: learner, course (with when), cost.
create or replace function public.lla_item_rows(p_ids uuid[]) returns text
language sql stable set search_path to 'public' as $f$
  select coalesce(string_agg(
    '<tr><td style="padding:6px 12px 6px 0;border-bottom:1px solid #eee7da;vertical-align:top">' || lla_html(x->>'child') || '</td>'
    || '<td style="padding:6px 12px 6px 0;border-bottom:1px solid #eee7da;vertical-align:top"><strong>' || lla_html(x->>'name') || '</strong>'
    || coalesce('<br><span style="color:#6b7280;font-size:13px">' || lla_html(x->>'schedule') || '</span>', '') || '</td>'
    || '<td style="padding:6px 0;border-bottom:1px solid #eee7da;vertical-align:top">' || lla_item_cost(x) || '</td></tr>',
    '' order by o.created_at, k), '')
  from public.orders o, jsonb_array_elements(o.items) with ordinality t(x, k)
  where o.id = any(p_ids);
$f$;

-- Children across several orders, in the order they were registered.
create or replace function public.lla_orders_children(p_ids uuid[]) returns text[]
language sql stable set search_path to 'public' as $f$
  select coalesce(array_agg(c order by t, k), '{}') from (
    select x->>'child' as c, min(o.created_at) as t, min(k) as k
      from public.orders o, jsonb_array_elements(o.items) with ordinality e(x, k)
     where o.id = any(p_ids) group by 1) s;
$f$;

-- 7. The family's one e-Transfer email.
create or replace function public.lla_send_family_payment(p_ids uuid[], p_funding_kids text[])
returns void language plpgsql security definer set search_path to 'public' as $function$
declare
  o public.orders; total int; gift int; msg text; kids text[]; sup text[]; fk text[]; hold timestamptz; one boolean; who text;
  td text := '<td style="padding:6px 12px 6px 0;border-bottom:1px solid #eee7da;vertical-align:top">';
begin
  select * into o from public.orders where id = p_ids[1];
  select sum(total_cents)::int, sum(fund_cents)::int, string_agg(etransfer_message, ', ' order by created_at)
    into total, gift, msg from public.orders where id = any(p_ids);
  kids := lla_orders_children(p_ids);
  sup := array(select distinct s from public.orders o2, unnest(lla_support_kids(o2)) s where o2.id = any(p_ids) order by 1);
  fk := coalesce(p_funding_kids, '{}');
  select min(hold_expires_at) into hold from public.registrations
   where order_id = any(p_ids) and not cancelled and not paid and released_at is null;
  one := cardinality(kids) = 1;
  who := lla_html(lla_join(kids));
  perform send_email(array[o.email],
    'Almost done: send one e-Transfer of ' || lla_money(total) || ' for ' || lla_join(kids),
    lla_email_wrap(
      '<p>Hi ' || lla_html(split_part(trim(o.parent_name), ' ', 1)) || ',</p>'
      || '<p>Thanks for choosing LLA! You''re almost done: ' || case when one then who || '''s spot is' else 'your children''s spots are' end
      || ' held while we wait for your e-Transfer. Here''s everything in one place:</p>'
      || '<table style="border-collapse:collapse;margin:8px 0 14px;width:100%">'
      || '<tr>' || td || '<strong>Learner</strong></td>' || td || '<strong>Course</strong></td>' || td || '<strong>Cost</strong></td></tr>'
      || lla_item_rows(p_ids)
      || coalesce((select string_agg('<tr>' || td || lla_html(k) || '</td>' || td || 'Using funding</td>' || td || 'Separate registration email</td></tr>', '' order by k) from unnest(fk) k), '')
      || case when gift > 0 then '<tr>' || td || '</td>' || td || 'Enrollment Fund gift</td>' || td || lla_money(gift) || '</td></tr>' else '' end
      || '<tr>' || td || '</td>' || td || '<strong>Total to send</strong></td>' || td || '<strong>' || lla_money(total) || '</strong></td></tr>'
      || '</table>'
      || case when cardinality(fk) > 0 then
           '<p><strong>Separate registration email for ' || lla_html(lla_join(fk)) || '.</strong> Because '
           || case when cardinality(fk) = 1 then lla_html(fk[1]) || ' is' else 'they are' end
           || ' using funding, we''ll email you about ' || case when cardinality(fk) = 1 then 'that registration' else 'those registrations' end
           || ' separately. It isn''t included in the total above.</p>' else '' end
      || '<p><strong>How to pay:</strong> send one Interac e-Transfer for the full amount</p>'
      || '<table style="border-collapse:collapse">'
      || '<tr><td style="padding:4px 14px 4px 0;color:#6b7280">Amount</td><td><strong>' || lla_money(total) || '</strong></td></tr>'
      || '<tr><td style="padding:4px 14px 4px 0;color:#6b7280">To</td><td><strong>payments@livinglearningacademy.com</strong></td></tr>'
      || '<tr><td style="padding:4px 14px 4px 0;color:#6b7280">Message</td><td><strong>' || coalesce(lla_html(msg), '') || '</strong></td></tr></table>'
      || '<p>Please include the message so we can match your payment to your registration. We''ll watch for your e-Transfer from <strong>'
      || lla_html(coalesce(o.etransfer_from, o.email)) || '</strong>. '
      || case when one then 'Your spot is' else 'Your spots are' end || ' held until <strong>'
      || coalesce(to_char(hold at time zone 'America/Vancouver', 'FMHH12:MI am "on" FMDay, FMMonth FMDD'), 'the hold ends') || '</strong> (Pacific).</p>'
      || case when gift > 0 then '<p><strong>Thank you for your ' || lla_money(gift) || ' gift to the Enrollment Fund.</strong> It helps another child join an LLA course. <span style="color:#6b7280">Gifts are not tax-deductible.</span></p>' else '' end
      || case when cardinality(sup) > 0 then
           '<p><strong>Intake call:</strong> someone from our support team will contact you soon to talk more about ' || lla_html(lla_join(sup))
           || '''s support needs, so our mentors know how best to support ' || case when cardinality(sup) = 1 then lla_html(sup[1]) else 'them' end || '.</p>' else '' end
      || '<p>Once your e-Transfer arrives, we''ll email to confirm ' || who || case when one then ' is' else ' are' end || ' registered. '
      || 'One week before classes start, we''ll email ' || case when one then who || '''s course itinerary' else 'each child''s course itinerary' end
      || ' and the exact address of our Langley Hub in Walnut Grove.</p>'
      || '<p>Questions? Just reply to this email.</p>'
      || '<p>Warmly,<br>The LLA Team</p>'),
    'payments@livinglearningacademy.com');
end $function$;

-- 8. Staff: one "e-Transfer expected" email for the family's one e-Transfer.
create or replace function public.lla_staff_etransfer_expected(p_ids uuid[])
returns void language plpgsql security definer set search_path to 'public' as $function$
declare o public.orders; total int; msg text; kids text[]; hold timestamptz; items text; n int := cardinality(p_ids);
  row text := '<tr><td style="padding:4px 14px 4px 0;color:#6b7280">';
begin
  select * into o from public.orders where id = p_ids[1];
  select sum(total_cents)::int, string_agg(etransfer_message, ', ' order by created_at), string_agg(lla_order_items_staff_html(o2), '' order by created_at)
    into total, msg, items from public.orders o2 where id = any(p_ids);
  kids := lla_orders_children(p_ids);
  select max(hold_expires_at) into hold from public.registrations where order_id = any(p_ids) and not cancelled;
  perform send_email(lla_staff_emails(),
    'e-Transfer expected: ' || lla_money(total) || ' from ' || o.parent_name || ' (' || lla_join(kids) || ')',
    lla_email_wrap(
      '<p><strong>New registration, paying by e-Transfer.</strong> Please watch payments@ for one transfer:</p>'
      || '<table style="border-collapse:collapse">'
      || row || 'Amount</td><td><strong>' || lla_money(total) || '</strong></td></tr>'
      || row || 'From</td><td>' || lla_html(coalesce(o.etransfer_from, o.email)) || '</td></tr>'
      || row || 'Message</td><td>' || coalesce(lla_html(msg), '') || '</td></tr>'
      || row || 'Family</td><td>' || lla_html(o.parent_name) || ' · ' || lla_html(o.email) || ' · ' || lla_html(o.phone) || '</td></tr></table>'
      || case when n > 1 then '<p>This family checked out ' || n || ' times, so this one e-Transfer covers ' || n || ' orders.</p>' else '' end
      || '<p><strong>Spots held until ' || coalesce(to_char(hold at time zone 'America/Vancouver', 'FMHH12:MI am "on" Dy, Mon FMDD'), '(not set)') || ' (Pacific).</strong></p>'
      || coalesce(items, '')
      || '<p><strong>When it arrives:</strong> in the Supabase SQL editor, run <code>select lla_mark_paid(''' || lla_html(o.email) || ''', ''your name'');</code> '
      || 'It marks every order in this e-Transfer paid, and the family gets one "you''re all set" email within about 10 minutes. '
      || '(Or in Table Editor &gt; <em>orders</em>, change <em>status</em> to <em>paid</em> on each order.)</p>'
      || '<p>The family gets a reminder when about 3 hours are left. If time runs out first, you''ll get an email asking you to check whether it arrived.</p>'),
    o.email);
  update public.orders set etransfer_expected_sent_at = now() where id = any(p_ids);
end $function$;

-- 9. The family's one "You're all set" email once their e-Transfer orders are paid.
create or replace function public.lla_send_family_paid(p_ids uuid[])
returns void language plpgsql security definer set search_path to 'public' as $function$
declare
  o public.orders; total int; gift int; kids text[]; sup text[]; one boolean; who text;
  td text := '<td style="padding:6px 12px 6px 0;border-bottom:1px solid #eee7da;vertical-align:top">';
begin
  select * into o from public.orders where id = p_ids[1];
  select sum(total_cents)::int, sum(fund_cents)::int into total, gift from public.orders where id = any(p_ids);
  kids := lla_orders_children(p_ids);
  sup := array(select distinct s from public.orders o2, unnest(lla_support_kids(o2)) s where o2.id = any(p_ids) order by 1);
  one := cardinality(kids) = 1;
  who := lla_html(lla_join(kids));
  perform send_email(array[o.email],
    'You''re all set! ' || lla_join(kids) || case when one then ' is' else ' are' end || ' registered',
    lla_email_wrap(
      '<p>Hi ' || lla_html(split_part(trim(o.parent_name), ' ', 1)) || ',</p>'
      || '<p>Thank you! Your e-Transfer of <strong>' || lla_money(total) || '</strong> has arrived, and ' || who
      || case when one then ' is' else ' are all' end || ' registered. We can''t wait to meet ' || case when one then who else 'them' end || '!</p>'
      || '<table style="border-collapse:collapse;margin:8px 0 14px;width:100%">'
      || '<tr>' || td || '<strong>Learner</strong></td>' || td || '<strong>Course</strong></td>' || td || '<strong>Cost</strong></td></tr>'
      || lla_item_rows(p_ids)
      || case when gift > 0 then '<tr>' || td || '</td>' || td || 'Enrollment Fund gift</td>' || td || lla_money(gift) || '</td></tr>' else '' end
      || '<tr>' || td || '</td>' || td || '<strong>Total paid</strong></td>' || td || '<strong>' || lla_money(total) || '</strong></td></tr>'
      || '</table>'
      || case when gift > 0 then '<p><strong>Thank you for your ' || lla_money(gift) || ' gift to the Enrollment Fund.</strong> It helps another child join an LLA course. <span style="color:#6b7280">Gifts are not tax-deductible.</span></p>' else '' end
      || case when cardinality(sup) > 0 then
           '<p><strong>Intake call:</strong> someone from our support team will contact you soon to talk more about ' || lla_html(lla_join(sup))
           || '''s support needs, so our mentors know how best to support ' || case when cardinality(sup) = 1 then lla_html(sup[1]) else 'them' end || '.</p>' else '' end
      || '<p><strong>What''s next:</strong> one week before classes start, we''ll email ' || case when one then who || '''s course itinerary' else 'each child''s course itinerary' end
      || ' and the exact address of our Langley Hub in Walnut Grove.</p>'
      || '<p><strong>Know a family who would love LLA?</strong> When they register and add your name and email, you get $20 off a future LLA course, product or event.</p>'
      || '<p>Questions? Just reply to this email.</p>'
      || '<p>Warmly,<br>The LLA Team</p>'),
    'info@livinglearningacademy.com');
  update public.orders set thank_you_sent_at = now() where id = any(p_ids);
end $function$;

-- 10. The separate registration email for children using funding, in their funding source's words.
create or replace function public.lla_send_funding_registration(p_order uuid)
returns void language plpgsql security definer set search_path to 'public' as $function$
declare o public.orders; kids text[]; one boolean; who text; label text; spot text;
begin
  select * into o from public.orders where id = p_order;
  kids := lla_order_children(o);
  one := cardinality(kids) = 1;
  who := lla_html(lla_join(kids));
  label := lla_funding_label(o.funding_source);
  spot := case when jsonb_array_length(o.items) = 1 then 'spot' else 'spots' end;
  perform send_email(array[o.email],
    case when o.hold_spot then 'Next steps for ' else 'Funding application for ' end || lla_join(kids) || ': ' || label,
    lla_email_wrap(
      '<p>Hi ' || lla_html(split_part(trim(o.parent_name), ' ', 1)) || ',</p>'
      || case when o.hold_spot then '<p>Thank you for registering ' || who || ' with Living Learning Academy! We''re glad you''re here.</p>'
              else '<p>Thank you for your interest in Living Learning Academy! We''re glad to help you apply for funding for ' || who || '.</p>' end
      || lla_funding_course_text(o)
      || lla_order_items_html(o, true)
      || '<p>Someone from our support team will contact you (you asked: <strong>' || coalesce(nullif(lla_html(o.best_contact), ''), 'by phone or email') || '</strong>) to:</p>'
      || '<ul style="padding-left:20px">'
      || case when o.support_needs then '<li>talk about what helps ' || who || ' do well, whether extra support in class would help, and whether you have a support worker in mind. If extra support is needed and you don''t have a support worker, we can bring one in.</li>' else '' end
      || '<li>connect the course to your child''s IEP goals, if they have an IEP</li>'
      || '<li>help you with the next steps for ' || lla_html(label) || '</li></ul>'
      || case o.funding_source
           when 'ol-school' then '<p><strong>Helpful next step:</strong> let your OL teacher know you''d like to use your child''s learning funds for this course, as schools approve providers before services begin. If your teacher asks for anything from us, just let us know.</p>'
           when 'autism-funding' then '<p><strong>Helpful next step:</strong> Autism Funding asks families to authorize a provider before services begin. We''ll walk you through it when we talk.</p>'
           else '' end
      || case when o.hold_spot then
           '<p><strong>' || case when one and spot = 'spot' then who || '''s spot is' else 'Your ' || spot || ' are' end || ' held while your funding is approved</strong>, and '
           || who || case when one then ' is' else ' are' end || ' welcome to start classes in the meantime.</p>'
           || '<p><strong>While you wait for funding:</strong> as you agreed when you registered, if the funding is denied after '
           || who || case when one then ' has' else ' have' end || ' started, you''re responsible for paying for the classes attended ('
           || lla_order_rate_text(o) || '). You can then choose to pay for the rest of the course or withdraw.</p>'
           || '<p><strong>Please send us proof that you''ve applied</strong> within 3 days of our call: a photo of the filled-out funding form, a screenshot of your request, or the email saying it was received.</p>'
           || '<p>If we attempt to reach you and don''t hear back within 48 hours of our call, we will release the ' || spot || '. You can always email '
           || '<a href="mailto:support@livinglearningacademy.com">support@livinglearningacademy.com</a> to set up a call and rejoin if spots are still available.</p>'
         else '<p><strong>No spot is being held, and nothing is owed.</strong> Once your funding is approved, you can register ' || who || ' if spots are still available.</p>' end
      || '<p>Warmly,<br>The LLA Support Team</p>'),
    'support@livinglearningacademy.com');
  update public.orders set family_email_sent_at = now() where id = p_order;
end $function$;

-- 11. The job: one email per family, a few minutes after they finish.
create or replace function public.send_family_emails()
returns int language plpgsql security definer set search_path to 'public' as $function$
declare h record; ids uuid[]; fids uuid[]; fkids text[]; fid uuid; n int := 0;
begin
  -- 1. Registration emails, once the family hasn't placed an order for 5 minutes.
  for h in
    select household_key(email, phone) as hk from public.orders
     where family_email_sent_at is null and created_at >= lla_family_emails_start() and method in ('etransfer', 'funding')
     group by 1
  loop
    continue when exists (select 1 from public.orders where household_key(email, phone) = h.hk and created_at > now() - interval '5 minutes');
    begin
      ids := array(select id from public.orders where household_key(email, phone) = h.hk and family_email_sent_at is null
                     and created_at >= lla_family_emails_start() and method = 'etransfer' and status = 'pending' order by created_at);
      fids := array(select id from public.orders where household_key(email, phone) = h.hk and family_email_sent_at is null
                      and created_at >= lla_family_emails_start() and method = 'funding' order by created_at);
      -- Children with a funding registration from this family today (even if that email already went out).
      fkids := array(select distinct x->>'child' from public.orders o2, jsonb_array_elements(o2.items) x
                      where household_key(o2.email, o2.phone) = h.hk and o2.method = 'funding'
                        and o2.created_at >= greatest(lla_family_emails_start(), now() - interval '1 day') order by 1);
      if cardinality(ids) > 0 then
        perform lla_send_family_payment(ids, fkids);
        perform lla_staff_etransfer_expected(ids);
      end if;
      foreach fid in array fids loop perform lla_send_funding_registration(fid); end loop;
      update public.orders set family_email_sent_at = now()
       where household_key(email, phone) = h.hk and family_email_sent_at is null and created_at >= lla_family_emails_start();
      n := n + 1;
    exception when others then
      raise warning 'family email failed for %: %', h.hk, sqlerrm;
    end;
  end loop;

  -- 2. "You're all set": once the family's e-Transfer orders are marked paid (and none for 5 minutes).
  for h in
    select household_key(email, phone) as hk from public.orders
     where method = 'etransfer' and status = 'paid' and thank_you_sent_at is null and total_cents > 0
       and created_at >= lla_family_emails_start()
     group by 1 having max(paid_at) <= now() - interval '5 minutes'
  loop
    begin
      ids := array(select id from public.orders where household_key(email, phone) = h.hk and method = 'etransfer' and status = 'paid'
                     and thank_you_sent_at is null and total_cents > 0 and created_at >= lla_family_emails_start() order by created_at);
      perform lla_send_family_paid(ids);
      n := n + 1;
    exception when others then
      raise warning 'family paid email failed for %: %', h.hk, sqlerrm;
    end;
  end loop;

  return n;
end $function$;

-- 12. Staff: mark every unpaid e-Transfer order for a family paid at once.
create or replace function public.lla_mark_paid(p_email text, p_confirmed_by text default null)
returns text language plpgsql security definer set search_path to 'public' as $function$
declare n int; total int;
begin
  select count(*), sum(total_cents)::int into n, total from public.orders
   where lower(trim(email)) = lower(trim(p_email)) and method = 'etransfer' and status = 'pending';
  if n = 0 then raise exception 'No unpaid e-Transfer orders found for %. Nothing was changed.', p_email; end if;
  update public.orders
     set status = 'paid',
         staff_notes = concat_ws(E'\n', nullif(staff_notes, ''), 'e-Transfer of ' || lla_money(total) || ' received'
           || coalesce(', confirmed by ' || nullif(trim(p_confirmed_by), ''), '') || ', ' || to_char(now() at time zone 'America/Vancouver', 'Mon DD, YYYY') || '.')
   where lower(trim(email)) = lower(trim(p_email)) and method = 'etransfer' and status = 'pending';
  return n || ' order(s) for ' || p_email || ' marked paid (' || lla_money(total) || '). The family gets one "you''re all set" email within about 10 minutes.';
end $function$;

-- 13. Funding denied: the family pays for the classes attended, then chooses to continue or withdraw.
--     Staff run: select lla_funding_denied('family@email', 'Child first name', classes_attended);
--     If the child is in more than one funded course, add the course name: ..., 3, 'Kidpreneurs');
create or replace function public.lla_funding_denied(p_email text, p_child text, p_classes int, p_course text default null)
returns text language plpgsql security definer set search_path to 'public' as $function$
declare o public.orders; oid_ uuid; x jsonb; n int; rate int; owed int; full_amt int; rest int; child text; course text; msg text;
begin
  if p_classes is null or p_classes < 0 or p_classes > lla_classes_per_course() then
    raise exception 'Classes attended must be between 0 and %.', lla_classes_per_course();
  end if;
  select count(*) into n from public.orders ord, jsonb_array_elements(ord.items) e
   where lower(trim(ord.email)) = lower(trim(p_email)) and ord.method = 'funding' and ord.status = 'pending'
     and lower(e->>'child') = lower(trim(p_child))
     and (p_course is null or e->>'name' ilike '%' || p_course || '%');
  if n = 0 then raise exception 'No pending funding registration found for % (%). Nothing was changed.', p_child, p_email; end if;
  if n > 1 then raise exception '% is in % funded courses. Add the course name as the last value. Nothing was changed.', p_child, n; end if;
  select ord.id, e into oid_, x from public.orders ord, jsonb_array_elements(ord.items) e
   where lower(trim(ord.email)) = lower(trim(p_email)) and ord.method = 'funding' and ord.status = 'pending'
     and lower(e->>'child') = lower(trim(p_child))
     and (p_course is null or e->>'name' ilike '%' || p_course || '%');
  select * into o from public.orders where id = oid_;
  child := x->>'child'; course := x->>'name';
  rate := lla_class_rate(x->>'course_id');
  owed := p_classes * rate;
  full_amt := greatest(coalesce((x->>'amount_cents')::int, rate * lla_classes_per_course()), owed);
  rest := full_amt - owed;
  msg := coalesce(nullif(o.etransfer_message, ''), child || ' ' || coalesce(x->>'ref', course));
  perform send_email(array[o.email],
    'About ' || child || '''s funding for ' || course,
    lla_email_wrap(
      '<p>Hi ' || lla_html(split_part(trim(o.parent_name), ' ', 1)) || ',</p>'
      || '<p>We''re sorry: the ' || lla_html(lla_funding_label(o.funding_source)) || ' for ' || lla_html(child) || '''s place in <strong>' || lla_html(course) || '</strong> wasn''t approved.</p>'
      || case when p_classes > 0 then
           '<p>As you agreed when you registered, the classes ' || lla_html(child) || ' attended while we waited are yours to pay: '
           || p_classes || ' class' || case when p_classes = 1 then '' else 'es' end || ' &times; ' || lla_money(rate) || ' = <strong>' || lla_money(owed) || '</strong>.</p>'
         else '<p>' || lla_html(child) || ' hasn''t attended any classes yet, so nothing is owed.</p>' end
      || '<p><strong>Your choices:</strong></p><ul style="padding-left:20px">'
      || '<li><strong>Keep ' || lla_html(child) || '''s spot:</strong> pay ' || lla_money(full_amt) || ' for the full course'
      || case when p_classes > 0 then ' (' || lla_money(owed) || ' for the classes attended plus ' || lla_money(rest) || ' for the rest)' else '' end || '.</li>'
      || '<li><strong>Withdraw:</strong> reply to let us know' || case when p_classes > 0 then ', and pay ' || lla_money(owed) || ' for the classes attended' else '' end || '.</li></ul>'
      || case when p_classes > 0 or full_amt > 0 then
           '<p><strong>How to pay:</strong> send an Interac e-Transfer to <strong>payments@livinglearningacademy.com</strong> with the message <strong>' || lla_html(msg) || '</strong>.</p>' else '' end
      || '<p>Please reply within a week to let us know which you''d like. Questions? Just reply to this email.</p>'
      || '<p>Warmly,<br>The LLA Support Team</p>'),
    'support@livinglearningacademy.com');
  perform send_email(lla_support_emails() || lla_staff_emails(),
    'Funding denied: ' || o.parent_name || ' owes ' || lla_money(owed) || ' (' || child || ', ' || course || ')',
    lla_email_wrap('<p><strong>' || lla_html(o.parent_name) || ' has been emailed</strong> that the funding for ' || lla_html(child) || ' (' || lla_html(course) || ') was denied.</p>'
      || '<p>Classes attended: ' || p_classes || ' &times; ' || lla_money(rate) || ' = <strong>' || lla_money(owed) || '</strong>. To continue: ' || lla_money(full_amt) || ' in all.</p>'
      || '<p>Watch payments@ for an e-Transfer with the message <strong>' || lla_html(msg) || '</strong>. If they continue and pay in full, set this order''s <em>status</em> to <em>paid</em>. '
      || 'If they withdraw, tick <em>cancelled</em> on ' || lla_html(child) || '''s registration once the classes attended are paid.</p>'
      || '<p>' || lla_html(o.email) || ' · ' || lla_html(o.phone) || '</p>'),
    o.email);
  update public.orders set funding_denied_at = now(),
         staff_notes = concat_ws(E'\n', nullif(staff_notes, ''), 'Funding denied for ' || child || ' (' || course || '): ' || p_classes || ' classes attended, '
           || lla_money(owed) || ' owed, ' || to_char(now() at time zone 'America/Vancouver', 'Mon DD, YYYY') || '.')
   where id = o.id;
  return child || ': family emailed. ' || p_classes || ' classes attended = ' || lla_money(owed) || ' owed; ' || lla_money(full_amt) || ' to continue.';
end $function$;

-- Only staff (in the SQL editor) and the database's own jobs can use these.
revoke execute on function public.lla_funding_denied(text, text, int, text) from public, anon, authenticated;
revoke execute on function public.lla_send_family_payment(uuid[], text[]) from public, anon, authenticated;
revoke execute on function public.lla_staff_etransfer_expected(uuid[]) from public, anon, authenticated;
revoke execute on function public.lla_send_family_paid(uuid[]) from public, anon, authenticated;
revoke execute on function public.lla_send_funding_registration(uuid) from public, anon, authenticated;
revoke execute on function public.send_family_emails() from public, anon, authenticated;
revoke execute on function public.lla_mark_paid(text, text) from public, anon, authenticated;
revoke execute on function public.lla_item_rows(uuid[]) from public, anon, authenticated;
revoke execute on function public.lla_orders_children(uuid[]) from public, anon, authenticated;

-- 14. Changes to existing functions: each piece of text must be found exactly once, or nothing changes.
do $migration$
declare edits text[][]; fn text; def text; i int; n int;
begin
  edits := array[
    -- create_order: Indigenous funding
    ['create_order(jsonb)',
     $e$if v_source is null or v_source not in ('ol-school', 'iep', 'autism-funding', 'other') then raise exception 'bad_funding_source'; end if;$e$,
     $e$if v_source is null or v_source not in ('ol-school', 'iep', 'autism-funding', 'indigenous', 'other') then raise exception 'bad_funding_source'; end if;$e$],
    ['create_order(jsonb)',
     $e$if v_source is null or v_source not in ('self-pay', 'ol-school', 'iep', 'autism-funding', 'other') then$e$,
     $e$if v_source is null or v_source not in ('self-pay', 'ol-school', 'iep', 'autism-funding', 'indigenous', 'other') then$e$],
    -- create_order: hold the spot, or apply for funding only
    ['create_order(jsonb)',
     $e$  dc       jsonb;$e$,
     $e$  dc       jsonb;
  v_hold   boolean := coalesce((p->'support'->>'hold_spot')::boolean, true);  -- funding: hold the spot, or apply only$e$],
    ['create_order(jsonb)',
     $e$    if char_length(trim(coalesce(s->>'best_contact', ''))) < 3 then raise exception 'best_contact_required'; end if;
  end if;
  if v_support then$e$,
     $e$    if char_length(trim(coalesce(s->>'best_contact', ''))) < 3 then raise exception 'best_contact_required'; end if;
    -- Holding a spot: the family agreed that if funding is denied, they pay for the classes attended.
    if v_hold and s ? 'hold_spot' and coalesce((s->>'hold_ack')::boolean, false) is not true then raise exception 'funding_hold_ack_required'; end if;
  end if;
  if v_support then$e$],
    ['create_order(jsonb)',
     $e$  for it in select value from jsonb_array_elements(p->'items') loop$e$,
     $e$  -- Funding: the family's choice, and their agreement when holding a spot.
  if meth = 'funding' then
    update public.orders set hold_spot = v_hold,
        funding_hold_ack_at = case when v_hold and coalesce((s->>'hold_ack')::boolean, false) then now() end,
        funding_hold_ack_text = case when v_hold then nullif(left(trim(coalesce(s->>'hold_ack_text', '')), 500), '') end
     where id = oid;
  end if;

  for it in select value from jsonb_array_elements(p->'items') loop$e$],
    ['create_order(jsonb)',
     $e$  msg := left(array_to_string(msgs, ', '), 120);$e$,
     $e$  -- Funding application only: no spot is held, so these registrations don't take a place in class.
  if meth = 'funding' and not v_hold then
    update public.registrations set cancelled = true, staff_notes = 'Funding application only: no spot held.' where order_id = oid;
  end if;
  msg := left(array_to_string(msgs, ', '), 120);$e$],
    ['create_order(jsonb)',
     $e$  elsif meth = 'etransfer' then perform lla_send_order_instructions(oid); end if;$e$,
     $e$  end if;
  -- CHANGED (20261209000000): e-Transfer and funding families get one email from send_family_emails(), a few minutes after they finish.
  if meth = 'card' or (v_total + fund = 0 and meth <> 'funding') then update public.orders set family_email_sent_at = now() where id = oid; end if;$e$],
    -- orders_after_paid: e-Transfer families get one combined "You're all set" email
    ['orders_after_paid()',
     $e$  perform lla_send_thank_you(new.id);$e$,
     $e$  -- e-Transfer families: one combined "You're all set" email from send_family_emails().
  if not (new.method = 'etransfer' and new.total_cents > 0 and new.created_at >= lla_family_emails_start()) then perform lla_send_thank_you(new.id); end if;$e$],
    ['orders_after_paid()',
     $e$email has gone to the family.</p>'$e$,
     $e$email goes to the family (e-Transfer families get one combined email within about 10 minutes).</p>'$e$],
    -- lla_send_thank_you: referral wording
    ['lla_send_thank_you(uuid)',
     $e$When they register and add your name, you get $20 off.</p>'$e$,
     $e$When they register and add your name and email, you get $20 off a future LLA course, product or event.</p>'$e$],
    -- lla_send_support_received: the family's funding email now comes from send_family_emails()
    ['lla_send_support_received(uuid)',
     $e$  if o.method = 'funding' then
    perform send_email(array[o.email],$e$,
     $e$  if false then  -- CHANGED (20261209000000): the family's funding email now comes from send_family_emails()
    perform send_email(array[o.email],$e$],
    ['lla_send_support_received(uuid)',
     $e$case when o.method = 'funding' then
           '<p><strong>Spot held, no payment taken.</strong>$e$,
     $e$case when o.method = 'funding' and not o.hold_spot then
           '<p><strong>Funding application only: no spot is held.</strong> Help the family get funding approval. Once it''s approved, they can register if spots are still available.</p>'
         when o.method = 'funding' then
           '<p><strong>Spot held, no payment taken.</strong> The child can start classes while funding is pending. The family agreed that if funding is denied, they pay for the classes attended (' || lla_order_rate_text(o) || '). If it''s denied, run <code>select lla_funding_denied(''' || lla_html(o.email) || ''', ''child first name'', classes_attended);</code>$e$],
    -- send_etransfer_reminders: newer orders get the combined staff email
    ['send_etransfer_reminders()',
     $e$where method = 'etransfer' and status = 'pending' and etransfer_expected_sent_at is null$e$,
     $e$where method = 'etransfer' and status = 'pending' and etransfer_expected_sent_at is null
              and created_at < lla_family_emails_start()  -- newer orders: one combined email from send_family_emails()$e$],
    -- send_checkout_reminders: an "apply only" funding order holds no spot, so it isn't "released"
    ['send_checkout_reminders()',
     $e$   where ord.status = 'pending' and not exists ($e$,
     $e$   where ord.status = 'pending' and ord.hold_spot and not exists ($e$]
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

-- 15. Run the family emails every 5 minutes.
select cron.schedule('lla-family-emails', '*/5 * * * *', 'select public.send_family_emails();');
