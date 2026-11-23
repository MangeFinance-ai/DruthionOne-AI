-- Behaviour suite for 20261015110000 (WFO project rebaseline/repoint against live drift).
-- ⚠️ NEVER EXECUTED. Written against the migration source, syntax-checked only (pglast). NOT run against live.
-- WHERE TO RUN: a restored copy of live, AFTER this migration has been applied. Rolls everything back at the end.

begin;

create temporary table _t (name text, passed boolean, detail text) on commit drop;
create function pg_temp.chk(p_name text, p_passed boolean, p_detail text default '') returns void
language sql as $$ insert into _t values (p_name, coalesce(p_passed, false), p_detail) $$;

do $$
declare v_admin uuid; v_cust uuid; v_pipe_id uuid; v_promoted uuid; v_promoted_again uuid;
begin
  select ur.auth_user_id into v_admin from admin.user_role ur join admin.role r on r.role_id = ur.role_id
  where r.role_code in ('DTS_CORE_ADMIN', 'PLATFORM_ADMINISTRATOR') and ur.status = true
    and admin.fn_user_holds_admin_role(ur.auth_user_id) limit 1;

  perform pg_temp.chk('0.1 wfo.wfo_project exists again (renamed back), wfo_project_old does not',
    to_regclass('wfo.wfo_project') is not null and to_regclass('wfo.wfo_project_old') is null);
  perform pg_temp.chk('0.2 exactly 3 wfo_project rows -- none deleted', (select count(*) from wfo.wfo_project) = 3);

  perform pg_temp.chk('A1-01 zero orphaned wfo_employee_project rows',
    not exists (select 1 from wfo.wfo_employee_project ep where not exists (select 1 from mfin.project p where p.id = ep.project_id and p.organization_id = ep.organization_id)));
  perform pg_temp.chk('A1-02 zero orphaned wfo_timesheet_entry rows',
    not exists (select 1 from wfo.wfo_timesheet_entry te where te.project_id is not null and not exists (select 1 from mfin.project p where p.id = te.project_id and p.organization_id = te.organization_id)));
  perform pg_temp.chk('A1-03 both composite FKs are VALIDATED',
    exists (select 1 from pg_constraint where conname = 'wfo_employee_project_project_fkey' and convalidated)
    and exists (select 1 from pg_constraint where conname = 'wfo_timesheet_entry_project_fkey' and convalidated));
  perform pg_temp.chk('A1-04 the timesheet-entry guard trigger is enabled (tgenabled = O)',
    (select tgenabled from pg_trigger where tgname = 'trg_wfo_timesheet_entry_guard' and tgrelid = 'wfo.wfo_timesheet_entry'::regclass) = 'O');

  perform pg_temp.chk('Security 0.3 fn_replace_timesheet_entries no longer exists', to_regprocedure('wfo.fn_replace_timesheet_entries(uuid,jsonb,bigint,uuid)') is null);
  perform pg_temp.chk('Security 0.4 fn_save_my_timesheet keeps its WFO_MY_TIMESHEET UPDATE privilege check',
    (select prosrc from pg_proc where oid = 'wfo.fn_save_my_timesheet(date,jsonb,text)'::regprocedure) ilike '%WFO_MY_TIMESHEET%');

  perform pg_temp.chk('A2-01 wfo_project carries a pipeline_stage from the six-value vocabulary',
    not exists (select 1 from wfo.wfo_project where pipeline_stage is null or pipeline_stage not in ('PROSPECT','QUALIFIED','PROPOSAL','NEGOTIATION','WON','LOST')));
  perform pg_temp.chk('A2-02 wfo_project still carries its active_organization_only RESTRICTIVE policy',
    exists (select 1 from pg_policies where schemaname = 'wfo' and tablename = 'wfo_project' and policyname = 'active_organization_only' and permissive = 'RESTRICTIVE'));
  perform pg_temp.chk('A2-03 wfo_project''s 3 outbound FKs are restored',
    (select count(*) from pg_constraint where conrelid = 'wfo.wfo_project'::regclass and contype = 'f'
     and conname in ('wfo_project_organization_id_fkey','wfo_project_created_by_auth_user_id_fkey','wfo_project_updated_by_auth_user_id_fkey')) = 3);

  update wfo.wfo_project set pipeline_stage = 'WON' where organization_id = 3 returning project_id into v_pipe_id;
  select id into v_cust from mfin.customer where organization_id = 3 limit 1;
  select wfo.fn_promote_pipeline_project(v_pipe_id, v_cust, v_admin) into v_promoted;
  select wfo.fn_promote_pipeline_project(v_pipe_id, v_cust, v_admin) into v_promoted_again;
  perform pg_temp.chk('A3-01 promoting a WON pipeline project twice yields one mfin.project, not two',
    v_promoted is not null and v_promoted = v_promoted_again);
end $$;

select case when passed then 'PASS' else 'FAIL' end as result, name, detail from _t order by passed, name;
select count(*) filter (where passed) as passed, count(*) filter (where not passed) as failed, count(*) as total from _t;

rollback;
