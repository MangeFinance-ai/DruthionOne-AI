-- LOCAL ONLY. Shared assertion helpers for the rbac tests.
create or replace function public.t(p_name text, p_ok boolean) returns void language plpgsql as $f$
begin if p_ok then raise notice 'PASS %', p_name; else raise notice 'FAIL %', p_name; end if; end $f$;
create or replace function public.n_rows() returns text language sql as $f$
  select (select count(*) from admin.role_interface_privilege)||'/'||(select count(*) from admin.user_role)||'/'||(select count(*) from admin.organization_role)||'/'||(select count(*) from admin.role_application)
    ||'/'||(select count(*) filter (where org_assignable)||'' from admin.role)||'/'||(select md5(string_agg(effect||status::text, ',' order by role_interface_privilege_id)) from admin.role_interface_privilege) $f$;
