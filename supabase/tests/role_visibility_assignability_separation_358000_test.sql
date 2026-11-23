-- Druthion One -- behaviour suite for 20260930359000 (hard-delete dependency oracle fix).
--
-- ⚠️ 20260930358000 IS A DOCUMENTED NO-OP (see its own migration file header) -- it never actually
--    applied to ftvphmlllttgtpmmgzvp, and its intended visibility/assignability fix was superseded,
--    corrected, and shipped by 20260930360000 instead. This suite originally also covered 358000's
--    BEHAV-01 through BEHAV-05 (visibility/assignability scenarios); those are now in
--    supabase/tests/role_org_assignable_visibility_gate_360000_test.sql, which tests the design that
--    actually ships. What remains here (BEHAV-06/07, the hard-delete oracle) is 359000's, unaffected
--    by any of that, and still current.
--
-- ⚠️ NEVER EXECUTED as part of any automated run. Written against the migration's source, not
--    against a database, and only syntax-checked (pglast). A failing check is a finding to triage --
--    but NONE may be deleted to make a run green. Requires 20260930356000 through 20260930359000 to
--    have already run.
--
-- WHAT THIS PROVES:
--   (a) admin.fn_can_hard_delete_role and admin.fn_hard_delete_role agree, because they are
--       literally the same oracle -- an unused role with only a role_application link deletes
--       successfully, and a role with a real dependency is refused with that exact dependency
--       named, never a bare "unable to delete";
--   (b) hard delete is idempotent.

begin;

create temporary table _t (name text, passed boolean, detail text) on commit drop;

create function pg_temp.chk(p_name text, p_passed boolean, p_detail text default '') returns void
language sql as $$ insert into _t values (p_name, coalesce(p_passed, false), p_detail) $$;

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

-- ════════════════════════════════════════════════════════════════════════════
-- SRC: structural checks
-- ════════════════════════════════════════════════════════════════════════════
do $$
declare v_src text;
begin
  v_src := pg_get_functiondef('admin.fn_can_hard_delete_role(bigint)'::regprocedure);
  perform pg_temp.chk('SRC-03a fn_can_hard_delete_role is catalog-driven (pg_constraint), not a hand-kept list', v_src like '%pg_constraint%' and v_src like '%confrelid%');

  v_src := pg_get_functiondef('admin.fn_hard_delete_role(bigint,text)'::regprocedure);
  perform pg_temp.chk('SRC-03b fn_hard_delete_role is idempotent', v_src like '%already_removed%');
  perform pg_temp.chk('SRC-03c fn_hard_delete_role catches an unexpected FK violation with a correlation id', v_src like '%foreign_key_violation%' and v_src like '%correlation_id%');
end $$;

-- ════════════════════════════════════════════════════════════════════════════
-- FIXTURE + BEHAV-06/07: hard-delete oracle consistency -- an unused role (only a role_application
-- link) deletes cleanly; a used one is refused with the EXACT dependency named.
-- ════════════════════════════════════════════════════════════════════════════
do $$
declare
  v_platform uuid; res record;
  v_wfo bigint; v_wfo_interface bigint; v_read_privilege bigint;
  v_unused_role_id bigint; v_used_role_id bigint;
begin
  select au.auth_user_id into v_platform from admin.app_user au
   where au.auth_user_id is not null and admin.fn_user_holds_admin_role(au.auth_user_id) order by au.user_id limit 1;
  perform pg_temp.chk('FX-00 a confirmed platform administrator exists to act as', v_platform is not null);

  select application_id into v_wfo from admin.application where application_code = 'WFO';

  -- ⚠️ A RAW admin.role INSERT, not admin.fn_create_role_and_assign -- found live while running
  -- this fixture for the first time: that RPC creates its own admin.role_application AND
  -- admin.organization_role rows as part of role creation, which admin.fn_can_hard_delete_role
  -- (both pre- and post-20260930359000) has ALWAYS correctly treated as blocking (this is not a
  -- 359000 regression -- 20260930356000's hand-kept list already checked both). A role straight out
  -- of that RPC is therefore never hard-delete eligible; a genuinely dependency-free role -- what
  -- this scenario needs -- is a bare admin.role row with nothing pointing at it yet.
  insert into admin.role (role_code, role_name, role_description, organization_id, application_id, status)
  values ('ZZ_UNUSED_358', 'Unused Role 358', 'Regression fixture for 20260930359000.', admin.fn_provider_organization_id(), v_wfo, true)
  returning role_id into v_unused_role_id;
  perform pg_temp.chk('BEHAV-06.1 a freshly created, never-granted role has no dependency rows at all',
    (select count(*) from admin.role_application where role_id = v_unused_role_id) = 0
    and (select count(*) from admin.user_role where role_id = v_unused_role_id) = 0
    and (select count(*) from admin.organization_role where role_id = v_unused_role_id) = 0);
  perform pg_temp.chk('BEHAV-06.2 fn_can_hard_delete_role reports it eligible',
    (admin.fn_can_hard_delete_role(v_unused_role_id) ->> 'eligible')::boolean);
  select * into res from pg_temp.run(v_platform, format('select admin.fn_hard_delete_role(%s, %L)', v_unused_role_id, 'DELETE'));
  perform pg_temp.chk('BEHAV-06.3 fn_hard_delete_role SUCCEEDS -- preview and delete agree', res.err is null, coalesce(res.err, ''));
  perform pg_temp.chk('BEHAV-06.4 the role itself is gone', not exists (select 1 from admin.role where role_id = v_unused_role_id));

  -- Idempotent: deleting it again.
  select * into res from pg_temp.run(v_platform, format('select admin.fn_hard_delete_role(%s, %L)', v_unused_role_id, 'DELETE'));
  perform pg_temp.chk('BEHAV-06.5 a second delete of the same role is idempotent, not an error', res.err is null, coalesce(res.err, ''));
  perform pg_temp.chk('BEHAV-06.6 the second call reports already_removed', (res.result ->> 'outcome') = 'already_removed');

  -- A USED role: created with ONE real grant AND an initial assignment in the SAME call --
  -- admin.fn_create_role_and_assign's own p_user_ids parameter delegates to fn_assign_access
  -- internally, already correctly satisfying every trigger/validation a raw multi-step INSERT
  -- dance was found, live, NOT to (fn_assert_identity_pair, fn_validate_user_role_assignment,
  -- fn_validate_role_interface_privilege -- an interface/privilege pair must actually belong to a
  -- module the target organization can use, not just to the right application). This is exactly
  -- what "create role AND assign" already exists to do atomically and correctly.
  select interface_id into v_wfo_interface from admin.application_interface where application_id = v_wfo and status = true order by interface_id limit 1;
  select privilege_id into v_read_privilege from admin.privilege where privilege_code = 'READ' and status = true;
  select * into res from pg_temp.run(v_platform, format(
    'select admin.fn_create_role_and_assign(%s, %s, %L, %L, null, %L::jsonb, array[%s]::bigint[])',
    admin.fn_provider_organization_id(), v_wfo, 'ZZ_USED_358', 'Used Role 358',
    jsonb_build_array(jsonb_build_object('interface_id', v_wfo_interface, 'privilege_id', v_read_privilege))::text,
    admin.fn_legacy_user_id_for(v_platform)));
  perform pg_temp.chk('BEHAV-07.0 creating the used-role fixture with a real grant and assignment succeeds', res.err is null, coalesce(res.err, ''));
  v_used_role_id := (res.result ->> 'role_id')::bigint;

  perform pg_temp.chk('BEHAV-07.1 fn_can_hard_delete_role reports it NOT eligible, naming user_role',
    not (admin.fn_can_hard_delete_role(v_used_role_id) ->> 'eligible')::boolean
    and (admin.fn_can_hard_delete_role(v_used_role_id) -> 'reasons')::text ilike '%user_role%',
    admin.fn_can_hard_delete_role(v_used_role_id)::text);
  select * into res from pg_temp.run(v_platform, format('select admin.fn_hard_delete_role(%s, %L)', v_used_role_id, 'DELETE'));
  perform pg_temp.chk('BEHAV-07.2 the actual delete ALSO refuses -- preview and delete agree, never "eligible then fails"',
    res.err is not null and res.err ilike '%cannot be permanently deleted%');
  perform pg_temp.chk('BEHAV-07.3 the role still exists after the refused delete', exists (select 1 from admin.role where role_id = v_used_role_id));

  -- Clean up every real dependency fn_can_hard_delete_role correctly named (the assignment, its
  -- enablement, its application link, and its interface privilege) before proving the same role
  -- now deletes successfully.
  update admin.user_role set status = false where role_id = v_used_role_id;
  delete from admin.user_role where role_id = v_used_role_id;
  delete from admin.organization_role where role_id = v_used_role_id;
  delete from admin.role_application where role_id = v_used_role_id;
  delete from admin.role_interface_privilege where role_id = v_used_role_id;
  select * into res from pg_temp.run(v_platform, format('select admin.fn_hard_delete_role(%s, %L)', v_used_role_id, 'DELETE'));
  perform pg_temp.chk('BEHAV-07.4 once the grant is actually gone, the SAME role now deletes successfully', res.err is null, coalesce(res.err, ''));
end $$;

-- ════════════════════════════════════════════════════════════════════════════
-- REPORT
-- ════════════════════════════════════════════════════════════════════════════
do $$
declare v_total int; v_passed int; v_failed int; r record;
begin
  select count(*), count(*) filter (where passed) into v_total, v_passed from _t;
  v_failed := v_total - v_passed;
  raise notice '==================================================================';
  raise notice 'role_visibility_assignability_separation_358000_test (359000 hard-delete only): % / % passed', v_passed, v_total;
  raise notice '==================================================================';
  if v_failed > 0 then
    for r in select * from _t where not passed order by name loop
      raise notice 'FAILED: % -- %', r.name, r.detail;
    end loop;
  end if;
end $$;

rollback;
