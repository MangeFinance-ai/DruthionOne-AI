-- Rollback for 20260930304500_wfo_employee_role_materialization.sql.
-- Run only after rolling back later migrations that depend on the internal materializer.

begin;

do $$
declare
  v_provision_md5 text;
  v_grant_md5 text;
  v_helper_md5 text;
  v_dominance_md5 text;
  v_def text;
  v_old constant text := 'v_assign := wfo.fn_materialize_employee_role(v_auth, v_org, v_entry.role_id);';
  v_new constant text := 'v_assign := admin.fn_assign_access(array[v_profile], array[v_org], v_entry.role_id);';
  v_old_grant constant text := 'v_assign := wfo.fn_materialize_employee_role(v_auth, v_org, p_role_id);';
  v_new_grant constant text := 'v_assign := admin.fn_assign_access(array[v_profile], array[v_org], p_role_id);';
  v_old_dominance constant text := 'if not wfo.fn_employee_access_within_caller_authority(v_auth, v_org) then';
  v_new_dominance constant text := 'if not admin.fn_can_reset_user_credentials(v_profile) then';
begin
  select md5(replace(p.prosrc, E'\r', '')) into v_provision_md5
  from pg_proc p where p.oid = to_regprocedure('wfo.fn_provision_employee(jsonb)');
  if v_provision_md5 not in ('1955c3209c35671a0dcb05b9a7f9845e', '5637a0409231560e7d431933b8c17412', '5b0cf9b5354831b5970c8c14aaf5b493') then
    raise exception 'Rollback 20260930304500: wfo.fn_provision_employee changed (current md5 %); refusing to overwrite it.', v_provision_md5;
  end if;

  select md5(replace(p.prosrc, E'\r', '')) into v_grant_md5
  from pg_proc p where p.oid = to_regprocedure('wfo.fn_grant_employee_role(uuid,bigint,bigint)');
  if v_grant_md5 not in ('b2711e69b7cc6e1cb91ed661197051f5', 'cb3582a253fac37e0b89b08b03274b39') then
    raise exception 'Rollback 20260930304500: wfo.fn_grant_employee_role changed (current md5 %); refusing to overwrite it.', v_grant_md5;
  end if;

  if to_regprocedure('wfo.fn_materialize_employee_role(uuid,bigint,bigint)') is not null then
    select md5(replace(p.prosrc, E'\r', '')) into v_helper_md5
    from pg_proc p where p.oid = 'wfo.fn_materialize_employee_role(uuid,bigint,bigint)'::regprocedure;
    if v_helper_md5 <> 'e0ce40f09b3771027bb91bb797a80a0f' then
      raise exception 'Rollback 20260930304500: wfo.fn_materialize_employee_role changed (current md5 %); refusing to drop it.', v_helper_md5;
    end if;
  end if;
  if to_regprocedure('wfo.fn_employee_access_within_caller_authority(uuid,bigint)') is not null then
    select md5(replace(p.prosrc, E'\r', '')) into v_dominance_md5
    from pg_proc p where p.oid = 'wfo.fn_employee_access_within_caller_authority(uuid,bigint)'::regprocedure;
    if v_dominance_md5 <> 'c197bf0742a5e7f96f147e4d3830174f' then
      raise exception 'Rollback 20260930304500: wfo.fn_employee_access_within_caller_authority changed (current md5 %); refusing to drop it.', v_dominance_md5;
    end if;
  end if;

  if v_provision_md5 in ('1955c3209c35671a0dcb05b9a7f9845e', '5637a0409231560e7d431933b8c17412') then
    select pg_get_functiondef('wfo.fn_provision_employee(jsonb)'::regprocedure) into v_def;
    if position(v_old in v_def) = 0 then
      raise exception 'Rollback 20260930304500: the expected WFO materializer call was not found.';
    end if;
    execute replace(v_def, v_old, v_new);
  end if;
  if v_grant_md5 = 'b2711e69b7cc6e1cb91ed661197051f5' then
    select pg_get_functiondef('wfo.fn_grant_employee_role(uuid,bigint,bigint)'::regprocedure) into v_def;
    if position(v_old_grant in v_def) = 0 or position(v_old_dominance in v_def) = 0 then
      raise exception 'Rollback 20260930304500: the expected WFO employee-role helper calls were not found.';
    end if;
    execute replace(replace(v_def, v_old_grant, v_new_grant), v_old_dominance, v_new_dominance);
  end if;
end $$;

drop function if exists wfo.fn_materialize_employee_role(uuid, bigint, bigint);
drop function if exists wfo.fn_employee_access_within_caller_authority(uuid, bigint);

do $$
declare v_md5 text; v_grant_md5 text;
begin
  select md5(replace(p.prosrc, E'\r', '')) into v_md5
  from pg_proc p where p.oid = 'wfo.fn_provision_employee(jsonb)'::regprocedure;
  if v_md5 not in ('5b0cf9b5354831b5970c8c14aaf5b493', 'c69a211c5740f1e77dfc441469e49e5c')
     or to_regprocedure('wfo.fn_materialize_employee_role(uuid,bigint,bigint)') is not null
     or to_regprocedure('wfo.fn_employee_access_within_caller_authority(uuid,bigint)') is not null then
    raise exception 'Rollback 20260930304500 post-condition failed.';
  end if;
  select md5(replace(p.prosrc, E'\r', '')) into v_grant_md5
  from pg_proc p where p.oid = 'wfo.fn_grant_employee_role(uuid,bigint,bigint)'::regprocedure;
  if v_grant_md5 <> 'cb3582a253fac37e0b89b08b03274b39' then
    raise exception 'Rollback 20260930304500 post-condition: unexpected wfo.fn_grant_employee_role body (md5 %).', v_grant_md5;
  end if;
end $$;

commit;
