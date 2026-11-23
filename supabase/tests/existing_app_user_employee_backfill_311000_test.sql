-- Behaviour check for 20260930311000. Run only on the rehearsal database; everything rolls back.

begin;

create temporary table _t (name text, passed boolean, detail text) on commit drop;
create function pg_temp.chk(p_name text, p_passed boolean, p_detail text default '') returns void
language sql as $$ insert into _t values (p_name, coalesce(p_passed, false), p_detail) $$;

do $$
declare
  v_org bigint;
  v_org2 bigint;
  v_auth uuid := gen_random_uuid();
  v_user bigint;
  v_email text := 'zz-legacy-employee-311000@backfill.test';
  v_before_employees bigint;
  v_before_memberships bigint;
  v_before_roles bigint;
  v_emp uuid;
begin
  select o.organization_id into v_org
  from admin.organization o
  join admin.application a on a.application_code = 'WFO'
  where admin.fn_is_organization_effectively_active(o.organization_id)
    and admin.fn_effective_organization_application(o.organization_id, a.application_id)
  order by o.organization_id
  limit 1;
  perform pg_temp.chk('AUEMP-00 a WFO organization exists for the fixture', v_org is not null);

  insert into auth.users (id, instance_id, aud, role, email, email_confirmed_at, created_at, updated_at, raw_app_meta_data)
  values (v_auth, '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated', v_email, now(), now(), now(), '{}'::jsonb);
  v_user := admin.fn_create_login_profile(v_auth, v_org, v_email, v_email, v_email,
    '  Legacy   Employee  ', '  Legacy   Employee  ', '  Example  ', '+1 555 0100', 'ACTIVE');
  update admin.app_user
  set first_name = '  Legacy   Employee  ', last_name = '  Example  ', profile_image_path = 'legacy/profile.png'
  where user_id = v_user;

  -- A second active membership proves this is a per-organization employee backfill, not the old
  -- home/primary-only path. WFO provisioning is intentionally irrelevant to identity migration.
  select o.organization_id into v_org2
  from admin.organization o
  where o.organization_id <> v_org
  order by o.organization_id
  limit 1;
  if v_org2 is not null then
    insert into admin.user_organization (user_id, auth_user_id, organization_id, status, is_primary)
    values (v_user, v_auth, v_org2, true, false);
  end if;

  v_before_employees := (select count(*) from wfo.wfo_employee);
  v_before_memberships := (select count(*) from admin.user_organization);
  v_before_roles := (select count(*) from admin.user_role);

  perform pg_temp.chk('AUEMP-01 the backfill is postgres-only',
    not has_function_privilege('public', 'wfo.fn_backfill_existing_app_users(boolean)', 'EXECUTE')
    and not has_function_privilege('authenticated', 'wfo.fn_backfill_existing_app_users(boolean)', 'EXECUTE')
    and not has_function_privilege('service_role', 'wfo.fn_backfill_existing_app_users(boolean)', 'EXECUTE'));
  perform pg_temp.chk('AUEMP-02 dry-run reports the missing employee and writes nothing',
    exists (select 1 from wfo.fn_backfill_existing_app_users(true) where auth_user_id = v_auth and organization_id = v_org and outcome = 'would_create')
    and (select count(*) from wfo.wfo_employee) = v_before_employees);

  perform wfo.fn_backfill_existing_app_users(false);
  select employee_id into v_emp from wfo.wfo_employee where auth_user_id = v_auth and organization_id = v_org;
  perform pg_temp.chk('AUEMP-03 one canonical employee is created and linked by Auth UUID',
    v_emp is not null
    and (select count(*) from wfo.wfo_employee where auth_user_id = v_auth and organization_id = v_org) = 1
    and (select app_user_id from wfo.wfo_employee where employee_id = v_emp) is null);
  perform pg_temp.chk('AUEMP-03B every active organization membership gets its own employee context',
    v_org2 is null
    or (select count(*) from wfo.wfo_employee where auth_user_id = v_auth and organization_id = v_org2) = 1);
  perform pg_temp.chk('AUEMP-04 names are trimmed and internal whitespace is collapsed',
    exists (select 1 from wfo.wfo_employee where employee_id = v_emp and first_name = 'Legacy Employee' and last_name = 'Example'));
  perform pg_temp.chk('AUEMP-05 safe profile fields are carried to the employee',
    exists (select 1 from wfo.wfo_employee where employee_id = v_emp and work_email = v_email and work_phone = '+1 555 0100' and profile_image_path = 'legacy/profile.png'));
  perform pg_temp.chk('AUEMP-06 login, membership and roles are untouched',
    (select count(*) from auth.users where id = v_auth) = 1
    and (select count(*) from admin.user_organization) = v_before_memberships
    and (select count(*) from admin.user_role) = v_before_roles);
  perform pg_temp.chk('AUEMP-07 the operation is idempotent',
    not exists (select 1 from wfo.fn_backfill_existing_app_users(false) where auth_user_id = v_auth and outcome in ('created', 'would_create'))
    and (select count(*) from wfo.wfo_employee) = v_before_employees + case when v_org2 is null then 1 else 2 end);
  perform pg_temp.chk('AUEMP-08 the audit record identifies this migration and the derived sources',
    exists (select 1 from wfo.wfo_employee_backfill_log where employee_id = v_emp and migration = '20260930311000'
      and derived ->> 'first_name' = 'legacy_profile.first_name'));
end $$;

select case when passed then 'PASS' else 'FAIL' end as result, name, detail from _t order by passed, name;
select count(*) filter (where passed) as passed, count(*) filter (where not passed) as failed, count(*) as total from _t;

rollback;
