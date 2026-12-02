-- Staff emails now show each child's full name, age and gender (the family emails are unchanged).
-- Safe to run more than once.

create or replace function public.lla_order_items_staff_html(o public.orders)
returns text language sql stable set search_path = public as $$
  select coalesce(string_agg(
    '<div style="border:1px solid #eee7da;border-radius:8px;padding:12px 14px;margin:10px 0">'
    || '<strong>' || lla_html(x->>'name') || '</strong>'
    || '<br><span style="color:#6b7280">Child:</span> <strong>' || lla_html(trim(coalesce(x->>'child', '') || ' ' || coalesce(x->>'child_last', ''))) || '</strong>'
    || coalesce(', age ' || r.child_age::text, '')
    || coalesce(', ' || case r.child_gender when 'male' then 'Male' when 'female' then 'Female' else r.child_gender end, '')
    || coalesce('<br><span style="color:#6b7280">When:</span> ' || lla_html(x->>'schedule'), '')
    || coalesce('<br><span style="color:#6b7280">Where:</span> ' || lla_html(x->>'place'), '')
    || '</div>', '' order by ord), '')
  from jsonb_array_elements(o.items) with ordinality as t(x, ord)
  left join public.registrations r on r.id = nullif(x->>'registration_id', '')::uuid;
$$;
revoke all on function public.lla_order_items_staff_html(public.orders) from public, anon, authenticated;

create or replace function public.lla_send_support_received(p_order uuid)
returns void language plpgsql security definer set search_path = public as $$
declare o public.orders; kids text[]; one boolean; row text;
begin
  select * into o from public.orders where id = p_order;
  kids := lla_order_children(o);
  one := jsonb_array_length(o.items) = 1;
  row := '<tr><td style="padding:3px 14px 3px 0;color:#6b7280;vertical-align:top">';

  perform send_email(lla_support_emails(),
    'Support intake needed: ' || lla_join(kids) || ' (' || lla_funding_label(o.funding_source) || ')',
    lla_email_wrap(
      '<p><strong>A family registered with a disability or additional support needs.</strong> Please contact them at the time they chose.</p>'
      || '<table style="border-collapse:collapse">'
      || row || 'Parent</td><td>' || lla_html(o.parent_name) || '</td></tr>'
      || row || 'Email</td><td>' || lla_html(o.email) || '</td></tr>'
      || row || 'Phone</td><td>' || lla_html(o.phone) || '</td></tr>'
      || row || 'Best way and time</td><td><strong>' || lla_html(o.best_contact) || '</strong></td></tr>'
      || row || 'Type of support need</td><td><strong>' || lla_html(lla_support_types_label(o.support_types)) || '</strong></td></tr>'
      || row || 'Paying by</td><td>' || lla_html(lla_funding_label(o.funding_source)) || case when o.ol_school is not null then ' · ' || lla_html(o.ol_school) else '' end || '</td></tr>'
      || row || 'What helps their child</td><td>' || coalesce(nullif(lla_html(o.support_notes), ''), '(not given)') || '</td></tr>'
      || '</table>'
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
        || lla_funding_course_text(o)
        || '<p>Because you told us your child has a disability or additional support needs, someone from our support team will contact you '
        || '(you asked: <strong>' || lla_html(o.best_contact) || '</strong>) to:</p>'
        || '<ul style="padding-left:20px">'
        || '<li>talk about what helps your child do well, including whether a support worker would help in class'
        || case when 'autism' = any(coalesce(o.support_types, '{}')) or o.funding_source = 'autism-funding'
                then ' and how we can best support children with autism (ASD)' else '' end || '</li>'
        || '<li>connect the course to your child''s IEP goals, if they have an IEP</li>'
        || '<li>help you with the next steps for ' || lla_html(lla_funding_label(o.funding_source)) || '</li></ul>'
        || case o.funding_source
             when 'ol-school' then '<p><strong>Helpful next step:</strong> let your OL teacher know you''d like to use your child''s learning funds for this course, as schools approve providers before services begin. If your teacher asks for anything from us, just let us know.</p>'
             when 'autism-funding' then '<p><strong>Helpful next step:</strong> Autism Funding asks families to authorize a provider before services begin. We''ll walk you through it when we talk.</p>'
             else '' end
        || '<p><strong>' || case when one then 'Your spot is' else 'Your spots are' end || ' held while we connect.</strong> '
        || 'If we can''t reach you within 48 hours of our first try, the spot will be released. You can always email '
        || '<a href="mailto:support@livinglearningacademy.com">support@livinglearningacademy.com</a> to set up a call and rejoin if spots are still available.</p>'
        || '<p>Warmly,<br>The LLA Support Team</p>'),
      'support@livinglearningacademy.com');
  end if;
exception when others then
  raise warning 'support emails failed: %', sqlerrm;  -- never block a registration because of email
end $$;
revoke all on function public.lla_send_support_received(uuid) from public, anon, authenticated;


create or replace function public.orders_after_paid()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  update public.registrations set paid = true, cancelled = false, released_at = null where order_id = new.id and not paid;
  perform lla_send_thank_you(new.id);
  perform send_email(case when new.method = 'funding' then lla_staff_emails() || lla_support_emails() else lla_staff_emails() end,
    case when new.method = 'funding' then 'Confirmed (funding): ' || lla_join(lla_order_children(new))
         else 'Paid: ' || lla_join(lla_order_children(new)) || ' (' || lla_money(case when new.plan = 'monthly' then new.monthly_cents else new.total_cents end)
           || case when new.plan = 'monthly' then ' first monthly payment' else '' end || ')' end,
    lla_email_wrap('<p><strong>' || case when new.method = 'funding' then 'Registration confirmed' else 'Payment received' end || '</strong> from '
      || lla_html(new.parent_name) || ' · ' || lla_html(new.email) || ' · ' || lla_html(new.phone) || '</p>'
      || lla_order_items_staff_html(new)
      || '<p>' || case
           when new.method = 'funding' then 'Funding: ' || lla_html(lla_funding_label(new.funding_source)) || case when new.ol_school is not null then ' (' || lla_html(new.ol_school) || ')' else '' end
             || ', ' || lla_money(new.total_cents) || ' for the full term. Invoice the funder (or the family, for OL schools that need it) per the support plan.'
           else case new.method when 'etransfer' then 'e-Transfer' else 'Card' end || ', '
             || case when new.plan = 'monthly' then lla_money(new.monthly_cents) || ' a month for ' || new.months || ' months (ends by itself)'
                     else 'paid in full: ' || lla_money(new.total_cents) end end
      || '. The "you''re all set" email with the address has gone to the family.</p>'),
    new.email);
  return new;
exception when others then
  raise warning 'order paid handling failed: %', sqlerrm;
  return new;
end $$;

