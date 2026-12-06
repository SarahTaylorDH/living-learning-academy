-- e-Transfer instructions email: say "Almost done" instead of "You're registered", since the family hasn't paid yet.
--
-- What changes (everything else in the email is exactly as before):
--   * subject: "You're registered: Brooks in <class>" -> "Almost done: send your e-Transfer to hold Brooks's spot in <class>"
--   * first line: "Thank you for registering Brooks. We're so excited!" ->
--     "Thanks for choosing LLA! You're almost done: Brooks's spot is held while we wait for your e-Transfer. Send it using the details below to finish registering."
--   * "Once your e-Transfer arrives, we'll email a thank-you with everything you need" ->
--     "Once your e-Transfer arrives, we'll email to confirm Brooks is registered, with everything you need"
-- The lines marked CHANGED are the only changes to the live version.
-- Run this in the Supabase SQL editor. Safe to run more than once.

create or replace function public.lla_send_order_instructions(p_order uuid)
returns void language plpgsql security definer set search_path = public as $$
declare o public.orders; kids text[]; hold timestamptz; one boolean;
begin
  select * into o from public.orders where id = p_order;
  kids := lla_order_children(o);
  one := jsonb_array_length(o.items) = 1;
  select min(hold_expires_at) into hold from public.registrations where order_id = o.id;
  perform send_email(array[o.email],
    'Almost done: send your e-Transfer to hold ' || case when one then (o.items->0->>'child') || '''s spot in ' || (o.items->0->>'name') else 'your spots for ' || lla_join(kids) end,  -- CHANGED
    lla_email_wrap(
      '<p>Hi ' || lla_html(split_part(trim(o.parent_name), ' ', 1)) || ',</p>'
      || '<p>Thanks for choosing LLA! You''re almost done: ' || case when one then lla_html(o.items->0->>'child') || '''s spot is' else 'your children''s spots are' end || ' held while we wait for your e-Transfer. Send it using the details below to finish registering.</p>'  -- CHANGED
      || lla_order_items_html(o, false)
      || lla_where_note(o)
      || lla_fund_note(o)
      || '<p><strong>How to pay:</strong> send an Interac e-Transfer</p>'
      || '<table style="border-collapse:collapse">'
      || '<tr><td style="padding:4px 14px 4px 0;color:#6b7280">Amount</td><td><strong>' || lla_money(o.total_cents) || '</strong>'
      || case when o.items @> '[{"family_discount": true}]' then ' (includes your 10% family discount)' else '' end
      || case when o.fund_cents > 0 then ' (includes your ' || lla_money(o.fund_cents) || ' Enrollment Fund gift)' else '' end || '</td></tr>'
      || '<tr><td style="padding:4px 14px 4px 0;color:#6b7280">To</td><td><strong>payments@livinglearningacademy.com</strong></td></tr>'
      || '<tr><td style="padding:4px 14px 4px 0;color:#6b7280">Message</td><td><strong>' || lla_html(o.etransfer_message) || '</strong></td></tr></table>'
      || '<p>We''ll watch for your e-Transfer from <strong>' || lla_html(coalesce(o.etransfer_from, o.email)) || '</strong>. '
      || case when one then 'Your spot is' else 'Your spots are' end || ' held for 12 hours while we wait for payment.</p>'
      || '<p>Once your e-Transfer arrives, we''ll email to confirm ' || lla_html(lla_join(kids)) || case when one then ' is' else ' are' end || ' registered, with everything you need for the first class. '  -- CHANGED
      || 'Our mentors look forward to helping ' || lla_html(lla_join(kids)) || ' build confidence, character and real-world skills!</p>'
      || '<p>Questions? Just reply to this email.</p>'));
end $$;
