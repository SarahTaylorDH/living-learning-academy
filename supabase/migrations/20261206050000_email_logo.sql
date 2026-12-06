-- Every LLA email: add the LLA logo to the footer.
--
-- What changes (everything else is exactly as before):
--   * the footer shows the LLA logo (from the website, 120 px wide, links to livinglearningacademy.com)
--     above the existing "Living Learning Academy / livinglearningacademy.com" text.
-- Every email the database sends goes through lla_email_wrap, so this one change covers them all.
-- If an email app hides images, the text footer still shows.
-- Run this in the Supabase SQL editor. Safe to run more than once.

create or replace function public.lla_email_wrap(p_body text)
returns text language sql immutable as $function$
  select '<div style="font-family:Arial,Helvetica,sans-serif;font-size:15px;line-height:1.55;color:#1d2a44;max-width:560px">'
    || p_body
    || '<p style="margin-top:28px;color:#6b7280;font-size:13px">'
    || '<a href="https://livinglearningacademy.com/" style="display:inline-block;margin:0 0 8px"><img src="https://livinglearningacademy.com/assets/img/lla-logo.png" alt="Living Learning Academy" width="120" height="53" style="display:block;width:120px;height:auto;border:0"></a><br>'  -- CHANGED: logo
    || 'Living Learning Academy<br>livinglearningacademy.com</p></div>';
$function$;
