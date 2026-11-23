-- Druthion One -- STAGE 6b of the admin.app_user decommissioning: role provisioning is IDEMPOTENT against the one-active-assignment index. (docs/APP-USER-DECOMMISSION-PLAN.md)
--
-- The three functions that write admin.user_role rows (fn_assign_access(uuid[],...), fn_sync_role_holders, wfo.fn_materialize_employee_role) already skip an interface the login holds actively
-- (NOT EXISTS + a per-assignment advisory lock). With admin.uq_user_role_active_assignment (20261007104000) in place each INSERT ... SELECT additionally ends with
--     ON CONFLICT (auth_user_id, organization_id, role_id, application_id, module_id, interface_id) WHERE status DO NOTHING
-- so even a race the advisory lock did not see can never create a second effective row: a retried provisioning, a double click and a concurrent assignment all converge on ONE assignment.
-- The bodies are patched by an asserted text edit (the live text is the source), not re-typed.
begin;

do $pre$ begin
  if not exists (select 1 from pg_indexes where schemaname = 'admin' and indexname = 'uq_user_role_active_assignment') then
    raise exception '20261007197000 requires 20261007104000 (the unique index). Nothing was changed.';
  end if;
end $pre$;

do $patch$
declare
  v_sig text; v_old text; v_new text; v_changed int := 0;
  v_tail constant text := ' on conflict (auth_user_id, organization_id, role_id, application_id, module_id, interface_id) where status do nothing;';
begin
  foreach v_sig in array array['admin.fn_assign_access(uuid[],bigint[],bigint)', 'admin.fn_sync_role_holders(bigint)', 'wfo.fn_materialize_employee_role(uuid,bigint,bigint)'] loop
    v_old := pg_get_functiondef(v_sig::regprocedure);
    if v_old like '%on conflict (auth_user_id, organization_id, role_id, application_id, module_id, interface_id) where status do nothing%' then continue; end if;
    -- the user_role INSERT ... SELECT ends with the NOT EXISTS (... existing.status = true) predicate and its closing parenthesis + semicolon
    v_new := regexp_replace(v_old, '(insert\s+?into\s+admin\.user_role\s*\(.*?existing\.status\s*=\s*true\s*\))\s*;', '\1' || v_tail, 'is');
    if v_new = v_old then raise exception 'Could not locate the user_role INSERT in % to make it idempotent. Nothing was changed.', v_sig; end if;
    execute v_new; v_changed := v_changed + 1;
  end loop;
  raise notice '% provisioning functions made idempotent.', v_changed;
end $patch$;

commit;
notify pgrst, 'reload schema';
