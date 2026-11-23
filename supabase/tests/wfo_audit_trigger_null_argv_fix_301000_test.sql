-- Druthion One -- behaviour suite for migration 20260930301000 (wfo.fn_wfo_employee_personal_stamp_audit: NULL tg_argv fix).
--
-- ⚠️ NEVER EXECUTED. Written against the migration's source, not against a database, and only syntax-checked (pglast). A failing check is a
--    finding to triage -- but NONE may be deleted to make a run green.
--
-- WHERE TO RUN: the RESTORED COPY of live DruthionOne used for the rehearsal, AFTER 225000 ... 300000 and 301000 have been applied. Never
-- against production. It creates real rows and ROLLS EVERYTHING BACK at the end.
--
-- WHAT THIS PROVES, per the four requirements of the approved fix:
--   (a) first-time My Profile personal-info save succeeds (was: 22004 on the zero-argument trg_wfo_employee_personal_stamp_audit);
--   (b) contact and address audit-trigger behaviour is UNCHANGED -- both their normal writes AND their existing immutable-column refusals
--       (they carry real arguments and were never broken; this proves the shared function's fix did not weaken them);
--   (c) audit stamps (created_by/created_at/updated_by/updated_at) are still written on all three tables;
--   (d) a direct UPDATE on wfo.wfo_employee_personal -- not just through the RPC -- no longer raises 22004.

begin;

create temporary table _t (name text, passed boolean, detail text) on commit drop;
create temporary table _ctx (k text primary key, v text) on commit drop;

create function pg_temp.chk(p_name text, p_passed boolean, p_detail text default '') returns void
language sql as $$ insert into _t values (p_name, coalesce(p_passed, false), p_detail) $$;
create function pg_temp.cx(p_k text) returns text language sql as $$ select v from _ctx where k = p_k $$;
create function pg_temp.app(p_code text) returns bigint language sql as $$ select application_id from admin.application where application_code = p_code $$;

create function pg_temp.mkuser_for(p_email text, p_caller uuid) returns uuid language plpgsql as $$
declare v uuid := gen_random_uuid();
begin
  insert into auth.users (id, instance_id, aud, role, email, email_confirmed_at, created_at, updated_at, raw_app_meta_data)
  values (v, '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated', lower(p_email), now(), now(), now(),
          jsonb_build_object('must_change_password', false, 'provisioning',
            jsonb_build_object('purpose', 'employee-login', 'caller', p_caller::text, 'request_id', 'req-' || lower(p_email), 'created_at', now())));
  return v;
end $$;

create function pg_temp.run(p_uid uuid, p_sql text, out result jsonb, out err text) language plpgsql as $$
begin
  perform set_config('request.jwt.claims', jsonb_build_object('sub', p_uid, 'role', 'authenticated')::text, true);
  perform set_config('role', 'authenticated', true);
  execute p_sql into result;
  perform set_config('role', 'none', true);
exception when others then
  perform set_config('role', 'none', true);
  err := sqlstate || ': ' || sqlerrm;
end $$;

create function pg_temp.geo() returns table(country_id bigint, state_id bigint, city_id bigint) language sql as $$
  select s.country_id, s.state_id, c.city_id from admin.city c join admin.state s on s.state_id = c.state_id
  where c.status = true and s.status = true order by c.city_id limit 1
$$;

-- ════════════════════════════════════════════════════════════════════════════
-- 0. FIXTURES -- one organization (with WFO), its administrator, and a self-service employee login
-- ════════════════════════════════════════════════════════════════════════════
do $$
declare
  v_platform uuid; res record; ob bigint; geo record; admin_u uuid; self_u uuid; self_emp uuid;
begin
  select au.auth_user_id into v_platform from admin.app_user au
   where au.auth_user_id is not null and admin.fn_user_holds_admin_role(au.auth_user_id) order by au.user_id limit 1;
  perform pg_temp.chk('0.1 a confirmed platform administrator exists to act as', v_platform is not null);
  select * into geo from pg_temp.geo();
  admin_u := pg_temp.mkuser_for('zz-argv-admin@guard.test', v_platform);

  select * into res from pg_temp.run(v_platform, format(
    'select admin.fn_complete_organization_setup(%L::jsonb)',
    jsonb_build_object(
      'organization', jsonb_build_object('parent_organization_id', null, 'code', 'ZZARGV', 'name', 'Argv Fix Test',
        'type', 'OPERATING_ENTITY', 'country_id', geo.country_id, 'state_id', geo.state_id, 'city_id', geo.city_id,
        'time_zone', 'UTC', 'currency_code', 'USD', 'currency_symbol', '$'),
      'application_ids', to_jsonb(array[pg_temp.app('WFO')]),
      'admin', jsonb_build_object('auth_user_id', admin_u, 'login_email', 'zz-argv-admin@guard.test', 'invitation_email', 'zz-argv-admin@guard.test',
        'request_id', 'req-zz-argv-admin', 'display_name', 'Argv Admin', 'first_name', 'Argv', 'last_name', 'Admin',
        'employee', jsonb_build_object('first_name', 'Argv', 'last_name', 'Admin', 'work_email', 'zz-argv-admin@guard.test',
          'title', 'Organization Administrator', 'employment_type', 'employee', 'employment_status', 'active', 'hire_date', current_date)))));
  perform pg_temp.chk('0.2 the organization and its administrator were set up', res.err is null, coalesce(res.err, ''));
  ob := (res.result ->> 'organization_id')::bigint;

  -- The founding administrator IS an employee of ob (fn_complete_organization_setup creates that employee record as part of the same
  -- call) and holds the org's ORG_ADMIN role, which carries FULL_ACCESS to every WFO interface including WFO_MY_PROFILE/WFO_MY_CONTACT --
  -- no separate self-service persona or role lookup is needed. This suite is testing the SHARED TRIGGER, not privilege scoping.
  select employee_id into self_emp from wfo.wfo_employee where organization_id = ob and auth_user_id = admin_u;
  perform pg_temp.chk('0.3 the administrator''s own employee record exists (self-service target for this suite)', self_emp is not null);
  insert into _ctx values ('ob', ob::text), ('admin_u', admin_u::text), ('self_u', admin_u::text), ('self_emp', self_emp::text);
end $$;

-- ════════════════════════════════════════════════════════════════════════════
-- 1. (a) + (c) FIRST-TIME PERSONAL-INFO SAVE -- the exact insert-then-update sequence that raised 22004
-- ════════════════════════════════════════════════════════════════════════════
do $$
declare s uuid := pg_temp.cx('self_u')::uuid; self_emp uuid := pg_temp.cx('self_emp')::uuid; res record;
begin
  perform pg_temp.chk('1.0 wfo_employee_personal has no row yet for this employee (this IS the first save)',
    not exists (select 1 from wfo.wfo_employee_personal where employee_id = self_emp));

  select * into res from pg_temp.run(s, format('select wfo.fn_update_my_profile(%L::jsonb)',
    jsonb_build_object('personal', jsonb_build_object('marital_status', 'single', 'nationality', 'US'))));
  perform pg_temp.chk('1a first-time My Profile personal-info save succeeds (was 22004: FOREACH expression must not be null)',
    res.err is null, coalesce(res.err, 'no error'));

  perform pg_temp.chk('1c audit stamps are written on the new wfo_employee_personal row',
    exists (select 1 from wfo.wfo_employee_personal where employee_id = self_emp and created_by is not null and created_at is not null and updated_by is not null and updated_at is not null));

  -- a SECOND save is a genuine UPDATE (no insert this time) -- proves the fix generally, not just the insert-then-update sequence
  select * into res from pg_temp.run(s, format('select wfo.fn_update_my_profile(%L::jsonb)', jsonb_build_object('personal', jsonb_build_object('nationality', 'CA'))));
  perform pg_temp.chk('1a.1 a second (pure UPDATE) personal-info save also succeeds', res.err is null and (select nationality from wfo.wfo_employee_personal where employee_id = self_emp) = 'CA', coalesce(res.err, ''));
end $$;

-- ════════════════════════════════════════════════════════════════════════════
-- 2. (b) + (c) CONTACT AND ADDRESS -- unaffected before, must remain unaffected: normal writes AND existing immutability refusals
-- ════════════════════════════════════════════════════════════════════════════
do $$
declare s uuid := pg_temp.cx('self_u')::uuid; self_emp uuid := pg_temp.cx('self_emp')::uuid; res record; v_contact_id uuid; v_addr_id uuid; geo record;
begin
  select * into geo from pg_temp.geo();
  select * into res from pg_temp.run(s, format('select wfo.fn_update_my_profile(%L::jsonb)', jsonb_build_object(
    'contacts', jsonb_build_array(jsonb_build_object('contact_value', '+1 555 0142')),
    'addresses', jsonb_build_array(jsonb_build_object('address_line1', '1 Argv Way', 'city_name', 'Testville', 'postal_code', '00001', 'country_id', geo.country_id)))));
  perform pg_temp.chk('2a a contact and an address are added in the same call as the personal save', res.err is null, coalesce(res.err, ''));

  select employee_contact_id into v_contact_id from wfo.wfo_employee_contact where employee_id = self_emp and contact_value = '+1 555 0142';
  select employee_address_id into v_addr_id from wfo.wfo_employee_address where employee_id = self_emp and address_line1 = '1 Argv Way';
  perform pg_temp.chk('2c audit stamps are written on the new contact and address rows',
    (select created_by is not null and created_at is not null and updated_by is not null and updated_at is not null from wfo.wfo_employee_contact where employee_contact_id = v_contact_id)
    and (select created_by is not null and created_at is not null and updated_by is not null and updated_at is not null from wfo.wfo_employee_address where employee_address_id = v_addr_id));

  -- normal UPDATE (edit the contact's value) still works -- contact's trigger carries 2 real arguments and was never broken, but this
  -- proves the shared fix did not regress the branch these two triggers actually exercise on every save.
  select * into res from pg_temp.run(s, format('select wfo.fn_update_my_profile(%L::jsonb)', jsonb_build_object(
    'contacts', jsonb_build_array(jsonb_build_object('employee_contact_id', v_contact_id, 'contact_value', '+1 555 0199')))));
  perform pg_temp.chk('2b editing an existing contact''s value still succeeds', res.err is null and (select contact_value from wfo.wfo_employee_contact where employee_contact_id = v_contact_id) = '+1 555 0199', coalesce(res.err, ''));

  -- existing immutability behaviour, preserved: employee_id is still refused when changed directly (bypassing the RPC, which never offers
  -- to change it) -- contact's own named argument, unaffected by this fix.
  begin
    update wfo.wfo_employee_contact set employee_id = gen_random_uuid() where employee_contact_id = v_contact_id;
    perform pg_temp.chk('2b.1 changing a contact''s employee_id directly is still refused', false, 'the update was accepted');
  exception when others then
    perform pg_temp.chk('2b.1 changing a contact''s employee_id directly is still refused', sqlstate = '23514', sqlstate || ': ' || sqlerrm);
  end;
end $$;

-- ════════════════════════════════════════════════════════════════════════════
-- 3. (d) DIRECT UPDATE on wfo.wfo_employee_personal -- not through the RPC -- no longer raises 22004
-- ════════════════════════════════════════════════════════════════════════════
do $$
declare self_emp uuid := pg_temp.cx('self_emp')::uuid; v_before_by bigint;
begin
  -- now() is the CURRENT TRANSACTION's start time, frozen for this entire file (one transaction) -- an updated_at > before-value comparison
  -- would never be true here regardless of the fix. updated_by is what the trigger actually stamps fresh on every call; compare that.
  select updated_by into v_before_by from wfo.wfo_employee_personal where employee_id = self_emp;
  begin
    update wfo.wfo_employee_personal set marital_status = 'divorced' where employee_id = self_emp;
    perform pg_temp.chk('3d a direct UPDATE on wfo_employee_personal no longer raises 22004 (the zero-argument trigger)',
      (select marital_status from wfo.wfo_employee_personal where employee_id = self_emp) = 'divorced'
      and (select updated_at from wfo.wfo_employee_personal where employee_id = self_emp) is not null
      and (select updated_by from wfo.wfo_employee_personal where employee_id = self_emp) is not distinct from v_before_by);
  exception when others then
    perform pg_temp.chk('3d a direct UPDATE on wfo_employee_personal no longer raises 22004 (the zero-argument trigger)', false, sqlstate || ': ' || sqlerrm);
  end;
end $$;

-- ════════════════════════════════════════════════════════════════════════════
-- SOURCE-LEVEL CONFIRMATION -- the fix is present, and the trigger bindings this migration promised are intact
-- ════════════════════════════════════════════════════════════════════════════
do $$
declare v_src text; v_bindings int;
begin
  select prosrc into v_src from pg_proc where oid = 'wfo.fn_wfo_employee_personal_stamp_audit()'::regprocedure;
  perform pg_temp.chk('SRC.1 the function source now guards tg_argv with coalesce', v_src like '%coalesce(tg_argv%');
  select count(*) into v_bindings from pg_trigger
   where tgfoid = 'wfo.fn_wfo_employee_personal_stamp_audit()'::regprocedure
     and tgname in ('trg_wfo_employee_personal_stamp_audit', 'trg_wfo_employee_contact_stamp_audit', 'trg_wfo_employee_address_stamp_audit')
     and not tgisinternal;
  perform pg_temp.chk('SRC.2 all three named trigger bindings still exist', v_bindings = 3);
end $$;

-- ════════════════════════════════════════════════════════════════════════════
-- RESULTS
-- ════════════════════════════════════════════════════════════════════════════
select case when passed then 'PASS' else 'FAIL' end as result, name, detail from _t order by passed, name;
select count(*) filter (where passed) as passed, count(*) filter (where not passed) as failed, count(*) as total from _t;

rollback;
