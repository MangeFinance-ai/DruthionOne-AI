-- SNAPSHOT for file 54a. READ-ONLY. Run BEFORE applying and paste the output.
select p.proname, md5(p.prosrc) as body_md5, p.prosecdef, p.proconfig,
       (select string_agg(coalesce(r.rolname, 'public') || '=' || a.privilege_type, ',' order by 1) from aclexplode(p.proacl) a left join pg_roles r on r.oid = a.grantee) as acl
from pg_proc p where p.pronamespace = 'wfo'::regnamespace and p.proname in ('fn_wfo_save_employee_tax_profile', 'fn_wfo_save_employee_bank_account') order by 1;
-- expected before: tax d447b94d7718f0e76fe47cab22507a5f, bank 24bcb27e3f5e5139dc50bfee1b841225
select count(*) as tax_rows, count(distinct employee_id) as tax_people from wfo.wfo_employee_tax_profile;
select count(*) as bank_rows, count(*) filter (where status) as active_bank_rows from wfo.wfo_employee_bank_account;
