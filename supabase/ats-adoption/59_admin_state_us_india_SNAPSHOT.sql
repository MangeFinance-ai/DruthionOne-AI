-- SNAPSHOT for file 59. READ-ONLY. Run BEFORE applying and paste the output. Expected: 2 rows (AZ, TG), no US or India row beyond those.
select s.state_id, s.state_code, s.state_name, s.status, c.country_code from admin.state s join admin.country c using (country_id) order by s.state_id;
select c.country_id, c.country_code, c.country_name from admin.country c where upper(btrim(c.country_code)) in ('US', 'USA', 'IN', 'IND');
select count(*) as employee_addresses_with_a_state, count(distinct state_id) as distinct_states from wfo.wfo_employee_address where state_id is not null;
