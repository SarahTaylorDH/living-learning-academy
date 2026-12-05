-- Funding emails: say what the child will practise in their specific course.
-- funding_summary is written for funders and families on the support path (skills only, no worldview wording).
-- To change a summary: Supabase > Table Editor > course_capacity > funding_summary.

alter table public.course_capacity add column if not exists funding_summary text check (char_length(funding_summary) <= 400);

update public.course_capacity set funding_summary = case course_id
  when 'truth-hunters' then 'observing carefully, asking thoughtful questions, checking claims, working as a team, and presenting their conclusions to the class and parents'
  when 'kidpreneurs' then 'choosing a product, naming and branding a small business, understanding costs and profit, selling to customers, and running their own shop at a final Market Day'
  when 'intro-entrepreneurship' then 'branding their own business idea, pricing, budgeting and profit, marketing safely online, and launching their business to the class and parents'
  when 'critical-thinking-debate' then 'investigating claims, checking sources, recognizing bias in the news and on social media, building arguments from evidence, debating respectfully, and presenting their findings'
  else funding_summary end
where funding_summary is null;

-- One paragraph per course the family registered for, then what the course(s) build.
create or replace function public.lla_funding_course_text(o public.orders)
returns text language sql stable set search_path = public as $$
  with c as (
    select x->>'name' as name, string_agg(distinct x->>'child', ', ') as kids, min(cc.funding_summary) as summary
    from jsonb_array_elements(o.items) x left join public.course_capacity cc on cc.course_id = x->>'course_id'
    group by x->>'name'
  )
  select string_agg('<p>In <strong>' || lla_html(c.name) || '</strong>, ' || lla_html(c.kids) || ' will practise '
           || coalesce(lla_html(c.summary), 'real-world life skills') || ', in a small, hands-on group alongside peers.</p>', '' order by c.name)
    || '<p>' || case when (select count(*) from c) > 1 then 'These courses build' else 'The course builds' end
    || ' social and communication skills and real-world life skills, and '
    || case when (select count(*) from c) > 1 then 'support and enrich' else 'supports and enriches' end
    || ' learning in <strong>Applied Design, Skills and Technologies (ADST)</strong> and <strong>Career Education</strong>. '
    || case when (select count(*) from c) > 1 then 'They' else 'It' end
    || ' can also support your child''s IEP goals, with optional extra support in class.</p>'
  from c;
$$;
