-- Boxing Week sale: 10% off every course, applied automatically on the register page and shown in the site banner.
-- Expires by itself at the end of Sunday, Jan. 3, 2027 (BC time). A course never gets two discounts: the bigger one wins.
insert into public.discount_codes (code, percent, first_time_only, active, single_use, all_courses, expires_at, notes)
select 'BOXINGWEEK10', 10, false, true, false, true, '2027-01-03 23:59:59-07',
       'Boxing Week sale: 10% off every course; applied automatically on the site; ends Jan. 3, 2027'
where not exists (select 1 from public.discount_codes where code = 'BOXINGWEEK10');

update public.discount_codes
   set percent = 10, active = true, single_use = false, first_time_only = false, all_courses = true,
       expires_at = '2027-01-03 23:59:59-07'
 where code = 'BOXINGWEEK10';
