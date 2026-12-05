-- The support team's email now says plainly that a family needs a call.
--
-- What changes (everything else is exactly as before):
--   * subject: "Call needed: support intake for ..." or "Call needed: funding intake for ..."
--   * the email opens with "Please call this family.", why, and the best way and time to reach them
-- lla_send_support_received is the version from 20261205000000 with only the lines marked CHANGED.
-- Run this in the Supabase SQL editor. Safe to run more than once.

create or replace function public.lla_send_support_received(p_order uuid)
returns void language plpgsql security definer set search_path = public as $$
declare o public.orders; kids text[]; one boolean; row text;
begin
  select * into o from public.orders where id = p_order;
  kids := lla_order_children(o);
  one := jsonb_array_length(o.items) = 1;
  row := '<tr><td style="padding:3px 14px 3px 0;color:#6b7280;vertical-align:top">';

  perform send_email(lla_support_emails(),
    'Call needed: ' || case when o.support_needs then 'support intake for ' else 'funding intake for ' end || lla_join(kids) || ' (' || lla_funding_label(o.funding_source) || ')',
    lla_email_wrap(
      -- CHANGED: says plainly that a call is needed, and when
      '<p style="font-size:18px"><strong>Please call this family.</strong></p>'
      || case when o.support_needs then '<p>They registered with a disability or additional support needs.</p>'
              else '<p>They registered using ' || lla_html(lla_funding_label(o.funding_source)) || '.</p>' end
      || '<p>Best way and time to reach them: <strong>' || lla_html(o.best_contact) || '</strong></p>'
      || '<table style="border-collapse:collapse">'
      || row || 'Parent</td><td>' || lla_html(o.parent_name) || '</td></tr>'
      || row || 'Email</td><td>' || lla_html(o.email) || '</td></tr>'
      || row || 'Phone</td><td>' || lla_html(o.phone) || '</td></tr>'
      || row || 'Best way and time</td><td><strong>' || lla_html(o.best_contact) || '</strong></td></tr>'
      || case when o.support_needs and coalesce(array_length(o.support_types, 1), 0) > 0 then row || 'Type of support need</td><td><strong>' || lla_html(lla_support_types_label(o.support_types)) || '</strong></td></tr>' else '' end
      || row || 'Paying by</td><td>' || lla_html(lla_funding_label(o.funding_source)) || case when o.ol_school is not null then ' · ' || lla_html(o.ol_school) else '' end || '</td></tr>'
      || case when o.support_needs then row || 'About their child</td><td>' || coalesce(nullif(lla_html(o.support_notes), ''), '(not given)') || '</td></tr>' else '' end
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
        || lla_where_note(o)
        || lla_funding_course_text(o)
        || case when o.support_needs then '<p>Because you told us your child has a disability or additional support needs, someone from our support team will contact you '
                else '<p>Because you''re using ' || lla_html(lla_funding_label(o.funding_source)) || ', someone from our support team will contact you ' end
        || '(you asked: <strong>' || lla_html(o.best_contact) || '</strong>) to:</p>'
        || '<ul style="padding-left:20px">'
        || case when o.support_needs then '<li>talk about what helps your child do well, including whether a support worker would help in class'
             || case when 'autism' = any(coalesce(o.support_types, '{}')) or o.funding_source = 'autism-funding'
                     then ' and how we can best support children with autism (ASD)' else '' end || '</li>' else '' end
        || '<li>connect the course to your child''s IEP goals, if they have an IEP</li>'
        || '<li>help you with the next steps for ' || lla_html(lla_funding_label(o.funding_source)) || '</li></ul>'
        || case o.funding_source
             when 'ol-school' then '<p><strong>Helpful next step:</strong> let your OL teacher know you''d like to use your child''s learning funds for this course, as schools approve providers before services begin. If your teacher asks for anything from us, just let us know.</p>'
             when 'autism-funding' then '<p><strong>Helpful next step:</strong> Autism Funding asks families to authorize a provider before services begin. We''ll walk you through it when we talk.</p>'
             else '' end
        || '<p><strong>' || case when one then 'Your spot is' else 'Your spots are' end || ' held while we connect.</strong> '
        || 'If we attempt to reach you and don''t hear back within 48 hours of our call, we will release your ' || case when one then 'spot' else 'spots' end || '. You can always email '  -- CHANGED: new wording
        || '<a href="mailto:support@livinglearningacademy.com">support@livinglearningacademy.com</a> to set up a call and rejoin if spots are still available.</p>'
        || '<p>Warmly,<br>The LLA Support Team</p>'),
      'support@livinglearningacademy.com');
  end if;
exception when others then
  raise warning 'support emails failed: %', sqlerrm;  -- never block a registration because of email
end $$;

revoke all on function public.lla_send_support_received(uuid) from public, anon, authenticated;

