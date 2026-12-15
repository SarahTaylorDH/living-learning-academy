-- Dec 14, 2026: better availability answers on the family waitlist and mentor forms.
--  * Days of the week now include Saturday and Sunday, and are asked of families and mentors.
--  * New "times" question: morning, afternoon, late afternoon, evening, flexible.
--  * Schooling: "Private or faith-based school" is split in two, plus "Other" with a short answer.
--    Earlier "private" answers stay valid (they meant private or faith-based).
-- Run this in Supabase (SQL Editor) BEFORE the website change goes live: the new form sends these columns.
-- Ran in Supabase on Dec 14, 2026.

alter table public.submissions
  add column if not exists times           text[] not null default '{}',
  add column if not exists schooling_other text;

alter table public.submissions
  drop constraint if exists schooling_allowed,
  drop constraint if exists weekdays_allowed,
  drop constraint if exists times_allowed,
  drop constraint if exists schooling_other_length,
  add constraint schooling_allowed check (schooling <@ array['public','homeschool','private','faith','alternative','other']),
  add constraint weekdays_allowed  check (weekdays <@ array['mon','tue','wed','thu','fri','sat','sun']),
  add constraint times_allowed     check (times <@ array['morning','afternoon','late-afternoon','evening','flexible']),
  add constraint schooling_other_length check (coalesce(char_length(schooling_other),0) <= 200);

alter table public.survey_responses
  drop constraint if exists survey_schooling_allowed,
  add constraint survey_schooling_allowed check (schooling <@ array['public','homeschool','private','faith','alternative','other']);

-- The website may add the two new answers (insert only, like every other form column).
grant insert (times, schooling_other) on public.submissions to anon;

-- Staff view: the new answers are added at the end.
create or replace view public.submissions_overview with (security_invoker = true) as
select s.created_at, s.form_type, s.full_name, s.email, s.phone, s.sms_opt_in, s.postal_code, s.city, s.province,
       s.notify_events, s.updates_opt_in, s.staff_status,
       (select string_agg(c.gender || ' ' || c.age_range || ': ' || array_to_string(c.interests, ', '), ' | ' order by c.created_at)
          from public.submission_children c where c.submission_id = s.id) as children,
       s.schooling, s.formats, s.weekdays, s.learn_wish, s.values_gap,
       s.skills, s.skills_other, s.motivation, s.has_children,
       s.communities, s.teen_permission, s.interests, s.event_request,
       s.help_types, s.availability, s.about_you,
       s.requested, s.requested_other, s.expected_students, s.organization_type, s.organization_name, s.message,
       s.id,
       s.schooling_other, s.times
from public.submissions s
order by s.created_at desc;
revoke all on public.submissions_overview from anon, authenticated;
