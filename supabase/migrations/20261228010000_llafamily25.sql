-- Family and friends code: 25% off every course (replaces LLAFAMILY20, which is turned off).
-- A course never gets two discounts: the bigger one wins, so this beats the Boxing Week sale and Bundle & Save.
insert into public.discount_codes (code, percent, first_time_only, active, single_use, all_courses, notes)
select 'LLAFAMILY25', 25, false, true, false, true, '25% off every course in the order; family and friends'
where not exists (select 1 from public.discount_codes where code = 'LLAFAMILY25');

update public.discount_codes
   set percent = 25, active = true, single_use = false, first_time_only = false, all_courses = true
 where code = 'LLAFAMILY25';

update public.discount_codes set active = false where code = 'LLAFAMILY20';
