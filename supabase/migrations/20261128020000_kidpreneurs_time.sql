-- Match the stored schedules and course names to the website:
-- Music Theatre ends March 5; every other course ends March 12 (no class February 19); Kidpreneurs is 3:30-5:30 pm.
update public.course_capacity set schedule = 'Fridays 9–11 am, January 15 to March 5, 2027 (8 weeks)' where course_id = 'music-theatre';
update public.course_capacity set schedule = 'Fridays 12–2 pm, January 15 to March 12, 2027 (8 weeks; no class February 19)' where course_id = 'truth-hunters';
update public.course_capacity set course_name = 'LLA Young Entrepreneurs', ref_name = 'Young Entrepreneurs',
  schedule = 'Fridays 12–2 pm, January 15 to March 12, 2027 (8 weeks; no class February 19)' where course_id = 'intro-entrepreneurship';
update public.course_capacity set schedule = 'Fridays 3:30–5:30 pm, January 15 to March 12, 2027 (8 weeks; no class February 19)' where course_id = 'kidpreneurs';
update public.course_capacity set schedule = 'Fridays 3:30–5:30 pm, January 15 to March 12, 2027 (8 weeks; no class February 19)' where course_id = 'critical-thinking-debate';
