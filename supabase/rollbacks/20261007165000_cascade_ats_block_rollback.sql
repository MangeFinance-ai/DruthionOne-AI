-- Rollback for 20261007165000_cascade_ats_block.sql: removes the ATS block from the deletion cascade again (exact text match; a body that never had it is left alone).
begin;
do $unpatch$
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
  v_old := pg_get_functiondef('admin.fn_delete_organization_cascade(bigint,text,text)'::regprocedure);
  v_new := replace(v_old, v_anchor || v_block, v_anchor);
  if v_new = v_old then raise notice 'The ATS block is not present in exactly the inserted form; nothing to remove.'; return; end if;
  execute v_new;
end $unpatch$;
commit;
notify pgrst, 'reload schema';
