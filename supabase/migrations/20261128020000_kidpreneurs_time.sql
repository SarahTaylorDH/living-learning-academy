-- Kidpreneurs runs Fridays 3:30-5:30 pm (the stored schedule text said 3-5 pm).
update public.course_capacity
   set schedule = 'Fridays 3:30–5:30 pm, January 15 to March 5, 2027 (8 weeks)'
 where course_id = 'kidpreneurs';
