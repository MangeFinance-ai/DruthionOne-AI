-- READ-ONLY verify for 20261106131000. Triggers present, and how many EXISTING values would fail the new rules (left unchanged).
select (select count(*) from pg_trigger where not tgisinternal and tgname like 'trg_wfo_employee%field_checks') as triggers_4_expected,
       (select count(*) from wfo.wfo_employee where nullif(btrim(coalesce(work_phone,'')),'') is not null and work_phone !~ '^[0-9]{10}$') as old_work_phones,
       (select count(*) from wfo.wfo_employee_personal where nullif(btrim(coalesce(personal_phone,'')),'') is not null and personal_phone !~ '^[0-9]{10}$') as old_personal_phones,
       (select count(*) from wfo.wfo_employee_contact where upper(contact_type) = 'PHONE' and contact_value !~ '^[0-9]{10}$') as old_contact_phones,
       (select count(*) from wfo.wfo_employee_personal where date_of_birth > (current_date - interval '10 years')::date) as old_dob_under_10;
