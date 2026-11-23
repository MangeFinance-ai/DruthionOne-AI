-- Structural regression suite for 20260930304500.
-- Run on a restored rehearsal database after applying 304500; never on production.

begin;

create temporary table _t (name text, passed boolean, detail text) on commit drop;
create function pg_temp.chk(p_name text, p_passed boolean, p_detail text default '') returns void
language sql as $$ insert into _t values (p_name, coalesce(p_passed, false), p_detail) $$;

do $$
declare v_src text; v_grant_src text;
begin
  select prosrc into v_src from pg_proc where oid = 'wfo.fn_provision_employee(jsonb)'::regprocedure;
  select prosrc into v_grant_src from pg_proc where oid = 'wfo.fn_grant_employee_role(uuid,bigint,bigint)'::regprocedure;
  perform pg_temp.chk('ROLEMAT-01 employee provisioning uses the WFO-only materializer',
    v_src like '%wfo.fn_materialize_employee_role(v_auth, v_org, v_entry.role_id)%');
  perform pg_temp.chk('ROLEMAT-02 employee provisioning no longer calls the Hub assignment entry point',
    v_src not like '%admin.fn_assign_access%');
  perform pg_temp.chk('ROLEMAT-03 the login dominance check remains WFO-scoped',
    v_src like '%wfo.fn_can_provision_employee_login(v_auth, v_org)%'
    and v_src not like '%fn_can_reset_user_credentials%');
  perform pg_temp.chk('ROLEMAT-04 the internal materializer is not client-callable',
    to_regprocedure('wfo.fn_materialize_employee_role(uuid,bigint,bigint)') is not null
    and not has_function_privilege('authenticated', 'wfo.fn_materialize_employee_role(uuid,bigint,bigint)', 'EXECUTE')
    and not has_function_privilege('anon', 'wfo.fn_materialize_employee_role(uuid,bigint,bigint)', 'EXECUTE')
    and not has_function_privilege('service_role', 'wfo.fn_materialize_employee_role(uuid,bigint,bigint)', 'EXECUTE'));
  perform pg_temp.chk('ROLEMAT-05 existing-employee role grants also remain entirely WFO-scoped',
    v_grant_src like '%wfo.fn_materialize_employee_role(v_auth, v_org, p_role_id)%'
    and v_grant_src like '%wfo.fn_employee_access_within_caller_authority(v_auth, v_org)%'
    and v_grant_src not like '%admin.fn_assign_access%'
    and v_grant_src not like '%admin.fn_can_reset_user_credentials%');
  perform pg_temp.chk('ROLEMAT-06 the WFO dominance helper is not client-callable',
    to_regprocedure('wfo.fn_employee_access_within_caller_authority(uuid,bigint)') is not null
    and not has_function_privilege('authenticated', 'wfo.fn_employee_access_within_caller_authority(uuid,bigint)', 'EXECUTE')
    and not has_function_privilege('anon', 'wfo.fn_employee_access_within_caller_authority(uuid,bigint)', 'EXECUTE')
    and not has_function_privilege('service_role', 'wfo.fn_employee_access_within_caller_authority(uuid,bigint)', 'EXECUTE'));
end $$;

select case when passed then 'PASS' else 'FAIL' end as result, name, detail from _t order by name;
select count(*) filter (where passed) as passed, count(*) filter (where not passed) as failed, count(*) as total from _t;

rollback;
