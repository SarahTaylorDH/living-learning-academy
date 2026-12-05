-- Mailing list with "tribes", so LLA can email everyone or only one group.
--
-- Who is on it (built automatically, nothing to keep up by hand):
--   * every family who has registered for a class or event (registrations)
--   * everyone who has filled in a form on the site (submissions: parent, mentor, community, volunteer, course request, updates)
-- Tribes:
--   * parent_tribe:             registered for a class or event, the parent form, or a course request from a family
--   * mentor_tribe:             the mentor form (prospective teachers and instructors)
--   * alternative_school_tribe: a course request from a church, school, homeschool co-op or other organization
--   * everyone is in "all"
-- can_email: true when they ticked updates or events on a form, or registered with LLA, and have not unsubscribed.
--   People who left both boxes unticked on a form are listed in their tribe but can_email is false.
-- To unsubscribe someone: insert into public.mailing_optouts (email, note) values ('their@email', 'why');
-- Ready-to-export lists (only people who can be emailed): mailing_tribe_all, mailing_tribe_parent,
--   mailing_tribe_mentor, mailing_tribe_alternative_school.
-- Staff only: nothing here can be read from the website.
-- Nothing existing is changed. Safe to run more than once.

create table if not exists public.mailing_optouts (
  email      text primary key check (email = lower(trim(email)) and char_length(email) <= 254),
  created_at timestamptz not null default now(),
  note       text check (char_length(note) <= 500)
);
alter table public.mailing_optouts enable row level security;
revoke all on public.mailing_optouts from public, anon, authenticated;

create or replace view public.mailing_list as
with src as (
  select lower(trim(r.email)) as email, r.parent_name as full_name,
         nullif(regexp_replace(coalesce(r.phone, ''), '\D', '', 'g'), '') as phone,
         'parent'::text as tribe, false as opted_in, true as registered, r.created_at as seen_at
  from public.registrations r
  union all
  select lower(trim(s.email)), s.full_name, s.phone,
         case when s.form_type = 'parent' then 'parent'
              when s.form_type = 'mentor' then 'mentor'
              when s.form_type = 'course_request' and s.organization_type in ('church', 'school', 'homeschool-co-op', 'other') then 'alternative-school'
              when s.form_type = 'course_request' then 'parent'
         end,
         (s.updates_opt_in or s.notify_events), false, s.created_at
  from public.submissions s
), people as (
  select email,
         (array_agg(full_name order by seen_at desc))[1] as full_name,
         (array_agg(phone order by seen_at desc) filter (where phone is not null))[1] as phone,
         coalesce(bool_or(tribe = 'parent'), false) as parent_tribe,
         coalesce(bool_or(tribe = 'mentor'), false) as mentor_tribe,
         coalesce(bool_or(tribe = 'alternative-school'), false) as alternative_school_tribe,
         bool_or(opted_in) as opted_in,
         bool_or(registered) as registered,
         min(seen_at) as first_seen,
         max(seen_at) as last_seen
  from src
  group by email
)
select p.email, p.full_name, p.phone,
       p.parent_tribe, p.mentor_tribe, p.alternative_school_tribe,
       p.opted_in, p.registered,
       (o.email is not null) as unsubscribed,
       (o.email is null and (p.opted_in or p.registered)) as can_email,
       p.first_seen, p.last_seen
from people p
left join public.mailing_optouts o on o.email = p.email;

create or replace view public.mailing_tribe_all as
  select full_name, email, phone from public.mailing_list where can_email order by full_name;
create or replace view public.mailing_tribe_parent as
  select full_name, email, phone from public.mailing_list where can_email and parent_tribe order by full_name;
create or replace view public.mailing_tribe_mentor as
  select full_name, email, phone from public.mailing_list where can_email and mentor_tribe order by full_name;
create or replace view public.mailing_tribe_alternative_school as
  select full_name, email, phone from public.mailing_list where can_email and alternative_school_tribe order by full_name;

revoke all on public.mailing_list, public.mailing_tribe_all, public.mailing_tribe_parent,
              public.mailing_tribe_mentor, public.mailing_tribe_alternative_school
  from public, anon, authenticated;
