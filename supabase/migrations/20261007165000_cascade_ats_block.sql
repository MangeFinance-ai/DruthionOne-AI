-- Druthion One -- STAGE 4b of the admin.app_user decommissioning: keep the ATS rows in the organization-deletion cascade. (docs/APP-USER-DECOMMISSION-PLAN.md)
--
-- WHY THIS EXISTS. The UUID-native admin.fn_delete_organization_cascade (20261007160000) was derived from the LIVE body, which does not yet know the seven wfo_ats_* tables. The proposed ATS
-- hardening (20261005120000, md5-guarded against the 20260930364000 body) adds exactly that block. Whichever order the two are applied in, the deletion must still remove recruiting data
-- BEFORE its parents, or an organization with ATS rows fails to delete with a raw 23503. This migration inserts the SAME block into the current body when it is missing, and does nothing
-- when it is already there (idempotent). It changes nothing else.
--
-- ⚠️ 20261005120000 must be applied BEFORE this series (its md5 preflight matches only the old body and refuses afterwards; refusing is safe, but its revokes would then need a rebased copy).
begin;

do $patch$
declare v_old text; v_new text;
  v_anchor constant text := $a$  delete from wfo.wfo_employee_job_history    where organization_id = any(v_org_ids);
$a$;
  v_block  constant text := $a$  -- ⚠️ ATS (re-stated by 20261007165000): the seven wfo_ats_* tables (20261002022033) carry NOT NULL FKs to
  -- admin.organization with no ON DELETE action, and opening/application/scorecard also reference
  -- wfo_employee, wfo_department and wfo_job -- so they must go BEFORE those parents below, or any
  -- organization with recruiting data fails to delete with a raw 23503. Children first.
  v_counts := v_counts || jsonb_build_object(
    'wfo_ats_opening', (select count(*) from wfo.wfo_ats_opening where organization_id = any(v_org_ids)),
    'wfo_ats_candidate', (select count(*) from wfo.wfo_ats_candidate where organization_id = any(v_org_ids)),
    'wfo_ats_application', (select count(*) from wfo.wfo_ats_application where organization_id = any(v_org_ids)),
    'wfo_ats_offer', (select count(*) from wfo.wfo_ats_offer where organization_id = any(v_org_ids))
  );
  delete from wfo.wfo_ats_scorecard           where organization_id = any(v_org_ids);
  delete from wfo.wfo_ats_interview           where organization_id = any(v_org_ids);
  delete from wfo.wfo_ats_offer               where organization_id = any(v_org_ids);
  delete from wfo.wfo_ats_stage_history       where organization_id = any(v_org_ids);
  delete from wfo.wfo_ats_application         where organization_id = any(v_org_ids);
  delete from wfo.wfo_ats_candidate           where organization_id = any(v_org_ids);
  delete from wfo.wfo_ats_opening             where organization_id = any(v_org_ids);
$a$;
begin
  if to_regclass('wfo.wfo_ats_opening') is null then
    raise notice 'wfo_ats_* tables are not present; nothing to add to the deletion cascade.';
    return;
  end if;
  v_old := pg_get_functiondef('admin.fn_delete_organization_cascade(bigint,text,text)'::regprocedure);
  if v_old like '%delete from wfo.wfo_ats_opening%' then
    raise notice 'The deletion cascade already removes ATS rows; nothing to do.';
    return;
  end if;
  if position(v_anchor in v_old) = 0 then
    raise exception 'The expected anchor (the wfo_employee_job_history delete) was not found in admin.fn_delete_organization_cascade. Nothing was changed.';
  end if;
  v_new := replace(v_old, v_anchor, v_anchor || v_block);
  execute v_new;
end $patch$;

commit;
notify pgrst, 'reload schema';
