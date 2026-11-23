-- MFin/WFO Sprint 4, Part A1-A3 -- REBASELINED against live drift (2026-10-15).
--
-- ⚠️ WHY THIS FILE REPLACES 20261014110000 (deleted, not kept as dead code). Between that draft being written and
-- today, a separate session applied five migrations directly to live (now exported, unchanged, as
-- 20261014223257/232902/232919/233128/233221 in this same directory) that already did most of Part A1's function
-- work: renamed wfo.wfo_project to wfo.wfo_project_old, rewrote 8 WFO functions to read mfin.project, added
-- single-column NOT VALID FKs from wfo_employee_project/wfo_timesheet_entry to mfin.project(id), and introduced
-- wfo.fn_replace_timesheet_entries -- SECURITY DEFINER, EXECUTE granted to anon and authenticated, taking
-- organization and employee as plain parameters with no identity check. That grant (an unauthenticated,
-- cross-tenant timesheet-rewrite hole) was revoked directly against live the moment it was confirmed, ahead of and
-- independent of this migration. This file does NOT redo any of that work. It:
--   1. Creates the 3 mapped mfin.project rows (same as before -- that logic never depended on wfo_project's name).
--   2. Remaps the 14 orphaned rows (7 wfo_employee_project + 7 wfo_timesheet_entry) from wfo_project_old's ids to
--      the new mfin.project ids -- confirmed live: 100% of both tables, zero exceptions.
--   3. Replaces the single-column NOT VALID FKs with real composite (organization_id, project_id) ones, VALIDATEd.
--   4. Renames wfo_project_old back to wfo.wfo_project, restores its 3 outbound FKs (confirmed live: all three
--      -- organization_id, created_by_auth_user_id, updated_by_auth_user_id -- had been dropped and never
--      restored), then applies A2's pipeline reshape and A3's promotion function, neither of which ever ran.
--   5. Inlines fn_replace_timesheet_entries's body into fn_save_my_timesheet (taking the live "v2" body as the
--      base to edit, not reverting to any earlier draft) and drops the helper. fn_my_timesheet, fn_team_timesheets,
--      fn_wfo_bench_status, fn_my_profile, fn_wfo_employee_project_guard, fn_wfo_timesheet_entry_guard and
--      fn_wfo_dashboard_summary are NOT touched here -- the other session's rewrites of those are correct and
--      already live; redefining them again would risk silently reverting something this review did not re-derive.
--
-- NOT APPLIED to any database. Every live fact this migration depends on is re-verified in PART 0 before anything
-- is written -- if even one has changed again, the whole transaction aborts.
-- ROLLBACK: supabase/rollbacks/20261015110000_wfo_project_rebaseline_and_repoint_rollback.sql
-- TEST: supabase/tests/wfo_project_rebaseline_20261015110000_test.sql

begin;

-- ═══════════════════════════════════════════════════════════════════════════════
-- PART 0: PREFLIGHT -- the live facts this migration was written against, re-confirmed by name.
-- ═══════════════════════════════════════════════════════════════════════════════
do $$
declare v_bad text; v_orphans int;
begin
  if to_regclass('wfo.wfo_project_old') is null or to_regclass('wfo.wfo_project') is not null then
    raise exception '20261015110000: expected wfo.wfo_project_old to exist and wfo.wfo_project to NOT exist. Live state has moved again -- nothing was changed.';
  end if;
  if (select count(*) from wfo.wfo_project_old) <> 3 then
    raise exception '20261015110000: expected exactly 3 rows in wfo.wfo_project_old, found %. Nothing was changed.', (select count(*) from wfo.wfo_project_old);
  end if;
  select string_agg(w.project_id::text, ', ') into v_bad
  from wfo.wfo_project_old w
  where w.project_id not in ('ec508646-dc0b-4b8a-bf14-1f7ca8f2f681'::uuid, '36faf456-f7e3-4f7a-ae83-edf672662e11'::uuid, '58fc1df1-f756-489d-8dae-fef4d9e22cf5'::uuid);
  if v_bad is not null then
    raise exception '20261015110000: wfo.wfo_project_old has row(s) the mapping does not account for (%). Nothing was changed.', v_bad;
  end if;
  if not exists (select 1 from pg_constraint where conname = 'wfo_employee_project_project_fkey' and pg_get_constraintdef(oid) ilike '%mfin.project%' and not convalidated)
     or not exists (select 1 from pg_constraint where conname = 'wfo_timesheet_entry_project_fkey' and pg_get_constraintdef(oid) ilike '%mfin.project%' and not convalidated) then
    raise exception '20261015110000: expected single-column NOT VALID FKs to mfin.project under the names the live-only migration used. Nothing was changed.';
  end if;
  select count(*) into v_orphans from wfo.wfo_employee_project ep where not exists (select 1 from mfin.project p where p.id = ep.project_id);
  if v_orphans <> 7 then raise exception '20261015110000: expected exactly 7 orphaned wfo_employee_project rows, found %. Nothing was changed.', v_orphans; end if;
  select count(*) into v_orphans from wfo.wfo_timesheet_entry te where te.project_id is not null and not exists (select 1 from mfin.project p where p.id = te.project_id);
  if v_orphans <> 7 then raise exception '20261015110000: expected exactly 7 orphaned wfo_timesheet_entry rows, found %. Nothing was changed.', v_orphans; end if;
  if to_regprocedure('wfo.fn_replace_timesheet_entries(uuid,jsonb,bigint,uuid)') is null
     or to_regprocedure('wfo.fn_save_my_timesheet(date,jsonb,text)') is null then
    raise exception '20261015110000: an expected live-only function is missing. Nothing was changed.';
  end if;
  if has_function_privilege('anon', 'wfo.fn_replace_timesheet_entries(uuid,jsonb,bigint,uuid)'::regprocedure, 'EXECUTE')
     or has_function_privilege('authenticated', 'wfo.fn_replace_timesheet_entries(uuid,jsonb,bigint,uuid)'::regprocedure, 'EXECUTE') then
    raise exception '20261015110000: wfo.fn_replace_timesheet_entries is STILL executable by anon/authenticated. The security revoke (applied separately, ahead of this migration) has not taken effect. Nothing was changed.';
  end if;
  raise notice '20261015110000 PREFLIGHT PASSED: live state matches exactly what this migration was written against.';
end $$;

-- ═══════════════════════════════════════════════════════════════════════════════
-- PART A1a-d: the explicit mapping, the minimum MFin footprint for orgs with none, the 3 mapped mfin.project rows,
-- and a reported mapping table. Unchanged from the original draft -- none of this depended on wfo_project's name.
-- ═══════════════════════════════════════════════════════════════════════════════
alter table mfin.project add column if not exists project_type text;
alter table mfin.project add column if not exists billing_model text;

create temporary table _wfo_project_mapping (
  wfo_project_id uuid primary key,
  organization_id bigint not null,
  project_code text not null,
  project_name text not null
) on commit drop;

insert into _wfo_project_mapping (wfo_project_id, organization_id, project_code, project_name) values
  ('ec508646-dc0b-4b8a-bf14-1f7ca8f2f681'::uuid, 2,   'MFIN',   'MFIN Development'),
  ('36faf456-f7e3-4f7a-ae83-edf672662e11'::uuid, 3,   '0001',   'Druthi AI'),
  ('58fc1df1-f756-489d-8dae-fef4d9e22cf5'::uuid, 158, 'MovieR', 'Movie');

do $$
declare v_actor uuid; v_le158 uuid; v_term158 uuid; v_country158 bigint;
begin
  select ur.auth_user_id into v_actor from admin.user_role ur join admin.role r on r.role_id = ur.role_id
  where r.role_code in ('DTS_CORE_ADMIN', 'PLATFORM_ADMINISTRATOR') and ur.status = true
    and admin.fn_user_holds_admin_role(ur.auth_user_id) limit 1;
  if v_actor is null then raise exception '20261015110000: no platform administrator found to stamp created_by/updated_by. Nothing was changed.'; end if;

  if not exists (select 1 from mfin.legal_entity where organization_id = 2)
     and admin.fn_effective_organization_application(2, (select application_id from admin.application where application_code = 'MFIN')) is true then
    perform mfin.fn_mfin_provision_organization_defaults(2, v_actor, 'BLANK');
  end if;

  select o.country_id into v_country158 from admin.organization o where o.organization_id = 158;
  if not exists (select 1 from mfin.legal_entity where organization_id = 158) then
    insert into mfin.legal_entity (organization_id, legal_entity_code, legal_name, country_id,
                                   functional_currency_code, status, created_by, updated_by)
    values (158, 'META10011', 'META', v_country158, 'USD', 'ACTIVE', v_actor, v_actor);
  end if;
  if not exists (select 1 from mfin.payment_term where organization_id = 158) then
    insert into mfin.payment_term (organization_id, term_code, term_name, due_days, status, created_by, updated_by)
    values (158, 'NET30', 'Net 30', 30, 'ACTIVE', v_actor, v_actor);
  end if;
end $$;

do $$
declare v_actor uuid; r record; v_le uuid; v_term uuid; v_ccy text; v_new_id uuid;
begin
  select ur.auth_user_id into v_actor from admin.user_role ur join admin.role r on r.role_id = ur.role_id
  where r.role_code in ('DTS_CORE_ADMIN', 'PLATFORM_ADMINISTRATOR') and ur.status = true
    and admin.fn_user_holds_admin_role(ur.auth_user_id) limit 1;

  for r in select * from _wfo_project_mapping loop
    select le.id, le.functional_currency_code into v_le, v_ccy
    from mfin.legal_entity le where le.organization_id = r.organization_id and le.status = 'ACTIVE' order by le.created_at limit 1;
    select pt.id into v_term from mfin.payment_term pt
    where pt.organization_id = r.organization_id and pt.status = 'ACTIVE' order by pt.due_days, pt.id limit 1;
    if v_le is null or v_term is null or v_ccy is null then
      raise exception '20261015110000: organization % has no legal entity / payment term / currency to attach the mapped project to. Nothing was changed.', r.organization_id;
    end if;

    if not exists (select 1 from mfin.project where organization_id = r.organization_id and upper(project_code) = upper(r.project_code)) then
      insert into mfin.project (organization_id, legal_entity_id, customer_id, project_code, project_name,
                                payment_term_id, billing_currency_code, project_type, billing_model,
                                start_date, status, created_by, updated_by)
      values (r.organization_id, v_le, null, r.project_code, r.project_name,
              v_term, v_ccy, 'INTERNAL', 'NON_BILLABLE', current_date, 'ACTIVE', v_actor, v_actor);
    end if;
  end loop;

  for r in select distinct organization_id from _wfo_project_mapping loop
    if not exists (select 1 from mfin.project where organization_id = r.organization_id and upper(project_code) = 'GENERAL') then
      select le.id, le.functional_currency_code into v_le, v_ccy from mfin.legal_entity le
      where le.organization_id = r.organization_id and le.status = 'ACTIVE' order by le.created_at limit 1;
      select pt.id into v_term from mfin.payment_term pt
      where pt.organization_id = r.organization_id and pt.status = 'ACTIVE' order by pt.due_days, pt.id limit 1;
      insert into mfin.project (organization_id, legal_entity_id, customer_id, project_code, project_name,
                                payment_term_id, billing_currency_code, project_type, billing_model,
                                start_date, status, created_by, updated_by)
      values (r.organization_id, v_le, null, 'GENERAL', 'General',
              v_term, v_ccy, 'INTERNAL', 'NON_BILLABLE', current_date, 'ACTIVE', v_actor, v_actor);
    end if;
  end loop;
end $$;

do $$
declare r record;
begin
  raise notice '--- A1 MAPPING: wfo_project_old -> mfin.project ---';
  for r in
    select m.wfo_project_id, m.organization_id, m.project_code, p.id as mfin_project_id
    from _wfo_project_mapping m
    join mfin.project p on p.organization_id = m.organization_id and upper(p.project_code) = upper(m.project_code)
  loop
    raise notice '  wfo_project_old % (org %, code %) -> mfin.project %', r.wfo_project_id, r.organization_id, r.project_code, r.mfin_project_id;
  end loop;
end $$;

-- ═══════════════════════════════════════════════════════════════════════════════
-- PART A1e-g: composite-FK anchor, remap the 14 orphans (disabling only the timesheet-entry guard, which blocks
-- edits to non-draft/non-rejected timesheets), drop the two single-column NOT VALID FKs, add real composite ones,
-- VALIDATE them explicitly.
-- ═══════════════════════════════════════════════════════════════════════════════
alter table mfin.project drop constraint if exists mfin_project_organization_id_id_key;
alter table mfin.project add constraint mfin_project_organization_id_id_key unique (organization_id, id);

alter table wfo.wfo_timesheet_entry disable trigger trg_wfo_timesheet_entry_guard;

update wfo.wfo_employee_project ep
   set project_id = p.id
  from _wfo_project_mapping m join mfin.project p on p.organization_id = m.organization_id and upper(p.project_code) = upper(m.project_code)
 where ep.project_id = m.wfo_project_id;

update wfo.wfo_timesheet_entry te
   set project_id = p.id
  from _wfo_project_mapping m join mfin.project p on p.organization_id = m.organization_id and upper(p.project_code) = upper(m.project_code)
 where te.project_id = m.wfo_project_id;

alter table wfo.wfo_timesheet_entry enable trigger trg_wfo_timesheet_entry_guard;
do $$
begin
  if (select tgenabled from pg_trigger where tgname = 'trg_wfo_timesheet_entry_guard' and tgrelid = 'wfo.wfo_timesheet_entry'::regclass) <> 'O' then
    raise exception '20261015110000: trg_wfo_timesheet_entry_guard was not re-enabled. Nothing further was committed past this point.';
  end if;
end $$;

alter table wfo.wfo_employee_project drop constraint if exists wfo_employee_project_project_fkey;
alter table wfo.wfo_employee_project
  add constraint wfo_employee_project_project_fkey foreign key (organization_id, project_id)
  references mfin.project (organization_id, id) on delete restrict not valid;
alter table wfo.wfo_employee_project validate constraint wfo_employee_project_project_fkey;

alter table wfo.wfo_timesheet_entry drop constraint if exists wfo_timesheet_entry_project_fkey;
alter table wfo.wfo_timesheet_entry
  add constraint wfo_timesheet_entry_project_fkey foreign key (organization_id, project_id)
  references mfin.project (organization_id, id) on delete restrict not valid;
alter table wfo.wfo_timesheet_entry validate constraint wfo_timesheet_entry_project_fkey;

do $$
declare v_orphans int;
begin
  select count(*) into v_orphans from wfo.wfo_employee_project ep where not exists (select 1 from mfin.project p where p.id = ep.project_id and p.organization_id = ep.organization_id);
  if v_orphans <> 0 then raise exception '20261015110000: % wfo_employee_project row(s) still orphaned after remap.', v_orphans; end if;
  select count(*) into v_orphans from wfo.wfo_timesheet_entry te where te.project_id is not null and not exists (select 1 from mfin.project p where p.id = te.project_id and p.organization_id = te.organization_id);
  if v_orphans <> 0 then raise exception '20261015110000: % wfo_timesheet_entry row(s) still orphaned after remap.', v_orphans; end if;
  if not exists (select 1 from pg_constraint where conname = 'wfo_employee_project_project_fkey' and convalidated)
     or not exists (select 1 from pg_constraint where conname = 'wfo_timesheet_entry_project_fkey' and convalidated) then
    raise exception '20261015110000: the composite FKs did not validate.';
  end if;
  raise notice '20261015110000: remap complete -- 0 orphans, both composite FKs VALIDATED.';
end $$;

-- ═══════════════════════════════════════════════════════════════════════════════
-- PART A2a: rename wfo_project_old back to wfo.wfo_project, restore its 3 outbound FKs (confirmed live: all three
-- had been dropped and never restored -- organization_id, created_by_auth_user_id, updated_by_auth_user_id).
-- Grants, RLS policies and triggers survive a RENAME automatically (confirmed: active_organization_only and
-- must_change_password_guard are both still present on the _old name right now) -- nothing to redo for those.
-- ═══════════════════════════════════════════════════════════════════════════════
alter table wfo.wfo_project_old rename to wfo_project;

alter table wfo.wfo_project drop constraint if exists wfo_project_organization_id_fkey;
alter table wfo.wfo_project add constraint wfo_project_organization_id_fkey
  foreign key (organization_id) references admin.organization(organization_id) on delete restrict;
alter table wfo.wfo_project drop constraint if exists wfo_project_created_by_auth_user_id_fkey;
alter table wfo.wfo_project add constraint wfo_project_created_by_auth_user_id_fkey
  foreign key (created_by_auth_user_id) references auth.users(id) on delete set null;
alter table wfo.wfo_project drop constraint if exists wfo_project_updated_by_auth_user_id_fkey;
alter table wfo.wfo_project add constraint wfo_project_updated_by_auth_user_id_fkey
  foreign key (updated_by_auth_user_id) references auth.users(id) on delete set null;

-- ═══════════════════════════════════════════════════════════════════════════════
-- PART A2b: the pipeline reshape, as originally written -- never applied, nothing here conflicts with anything
-- the other session did (it only touched project_id references, never wfo_project's own columns).
-- ═══════════════════════════════════════════════════════════════════════════════
alter table wfo.wfo_project add column if not exists pipeline_stage text;
alter table wfo.wfo_project add column if not exists expected_start_date date;
alter table wfo.wfo_project add column if not exists expected_end_date date;
alter table wfo.wfo_project add column if not exists expected_value numeric;
alter table wfo.wfo_project add column if not exists expected_customer_name text;
alter table wfo.wfo_project add column if not exists probability_pct numeric;
alter table wfo.wfo_project add column if not exists owner_employee_id uuid;
alter table wfo.wfo_project add column if not exists notes text;
alter table wfo.wfo_project add column if not exists promoted_mfin_project_id uuid references mfin.project(id);

update wfo.wfo_project set pipeline_stage = case status
  when 'planned' then 'PROSPECT' when 'active' then 'QUALIFIED' when 'on_hold' then 'NEGOTIATION'
  when 'completed' then 'WON' when 'cancelled' then 'LOST' else 'PROSPECT' end
where pipeline_stage is null;
alter table wfo.wfo_project alter column pipeline_stage set not null;
alter table wfo.wfo_project drop constraint if exists wfo_project_pipeline_stage_check;
alter table wfo.wfo_project add constraint wfo_project_pipeline_stage_check
  check (pipeline_stage in ('PROSPECT','QUALIFIED','PROPOSAL','NEGOTIATION','WON','LOST'));
alter table wfo.wfo_project drop constraint if exists wfo_project_probability_pct_check;
alter table wfo.wfo_project add constraint wfo_project_probability_pct_check
  check (probability_pct is null or (probability_pct >= 0 and probability_pct <= 100));

comment on table wfo.wfo_project is
  'FUTURE PIPELINE projects only (opportunities not yet won) -- 20261015110000, Part A2. Renamed back from wfo_project_old (a separate session had renamed it away mid-repoint). project_code/project_name/client_name are kept, not dropped yet, per this sprint''s own instruction.';

-- ═══════════════════════════════════════════════════════════════════════════════
-- PART A3: promotion, as originally written.
-- ═══════════════════════════════════════════════════════════════════════════════
create or replace function wfo.fn_promote_pipeline_project(p_pipeline_id uuid, p_customer_id uuid, p_actor uuid)
returns uuid
language plpgsql
volatile
security definer
set search_path = wfo, mfin, admin, pg_temp
as $$
declare
  v_pipe record; v_le uuid; v_term uuid; v_ccy text; v_code text; v_new_id uuid; v_n int := 0;
begin
  select * into v_pipe from wfo.wfo_project where project_id = p_pipeline_id for update;
  if v_pipe.project_id is null then raise exception 'Pipeline project % does not exist.', p_pipeline_id; end if;
  if v_pipe.promoted_mfin_project_id is not null then return v_pipe.promoted_mfin_project_id; end if;
  if v_pipe.pipeline_stage <> 'WON' then
    raise exception 'Pipeline project % is %, not WON. Only a WON opportunity promotes.', v_pipe.project_code, v_pipe.pipeline_stage
      using errcode = 'invalid_parameter_value';
  end if;
  if p_customer_id is null then
    raise exception 'An EXTERNAL project requires a customer. Supply one, or create it in MFin first.'
      using errcode = 'null_value_not_allowed';
  end if;
  if not exists (select 1 from mfin.customer c where c.id = p_customer_id and c.organization_id = v_pipe.organization_id) then
    raise exception 'That customer does not exist in this organization.' using errcode = 'foreign_key_violation';
  end if;

  select le.id, le.functional_currency_code into v_le, v_ccy from mfin.legal_entity le
  where le.organization_id = v_pipe.organization_id and le.status = 'ACTIVE' order by le.created_at limit 1;
  select pt.id into v_term from mfin.payment_term pt
  where pt.organization_id = v_pipe.organization_id and pt.status = 'ACTIVE' order by pt.due_days, pt.id limit 1;
  if v_le is null or v_term is null then
    raise exception 'Organization % has no legal entity or payment term to attach the promoted project to. Run MFin setup first.', v_pipe.organization_id;
  end if;

  v_code := coalesce(nullif(btrim(v_pipe.project_code), ''), 'PIPE-' || left(p_pipeline_id::text, 8));
  select count(*) into v_n from mfin.project where organization_id = v_pipe.organization_id and upper(project_code) = upper(v_code);
  if v_n > 0 then v_code := v_code || '-' || left(p_pipeline_id::text, 8); end if;

  insert into mfin.project (organization_id, legal_entity_id, customer_id, project_code, project_name,
                            payment_term_id, billing_currency_code, project_type, billing_model,
                            start_date, end_date, status, created_by, updated_by)
  values (v_pipe.organization_id, v_le, p_customer_id, v_code, v_pipe.project_name,
          v_term, v_ccy, 'EXTERNAL', 'TIME_AND_MATERIALS',
          coalesce(v_pipe.expected_start_date, current_date), v_pipe.expected_end_date, 'ACTIVE', p_actor, p_actor)
  returning id into v_new_id;

  update wfo.wfo_project set promoted_mfin_project_id = v_new_id, updated_at = now() where project_id = p_pipeline_id;
  return v_new_id;
end $$;
revoke all on function wfo.fn_promote_pipeline_project(uuid, uuid, uuid) from public;
do $$ begin
  if exists (select 1 from pg_roles where rolname = 'anon') then revoke all on function wfo.fn_promote_pipeline_project(uuid, uuid, uuid) from anon; end if;
  if exists (select 1 from pg_roles where rolname = 'authenticated') then grant execute on function wfo.fn_promote_pipeline_project(uuid, uuid, uuid) to authenticated; end if;
end $$;

-- ═══════════════════════════════════════════════════════════════════════════════
-- PART 5: inline fn_replace_timesheet_entries back into fn_save_my_timesheet, drop the helper. The live "v2" body
-- (20261014232919) is the base -- NOT the earlier draft this file replaces -- so the privilege checks
-- (admin.fn_session_must_change_password, WFO_MY_TIMESHEET UPDATE) and JSON return shape (via fn_my_timesheet,
-- untouched) are exactly what is live today. Only the DELETE+INSERT loop that used to be a separate SECURITY
-- DEFINER call (reachable by anon/authenticated on its own) is now a local block, reachable only from inside this
-- function's own already-authorized path.
-- ═══════════════════════════════════════════════════════════════════════════════
create or replace function wfo.fn_save_my_timesheet(
    p_week_start date,
    p_entries    jsonb,
    p_note       text
)
returns jsonb
language plpgsql
security definer
set search_path = wfo, admin, mfin, pg_temp
as $$
declare
    v_uid         uuid   := auth.uid();
    v_org         bigint := admin.fn_caller_organization_id();
    v_emp         uuid   := wfo.fn_current_employee_id();
    v_ts          wfo.wfo_timesheet;
    v_total_hours numeric := 0;
    v_e           record;
    v_billable    boolean;
begin
    if p_week_start is null or extract(isodow from p_week_start) <> 1 then
        raise exception 'week_start must be a Monday.' using errcode = '22023';
    end if;
    if v_uid is null or v_org is null then
        raise exception 'No active session.' using errcode = '28000';
    end if;
    if admin.fn_session_must_change_password() then
        raise exception 'You must change your temporary password before using this service.'
            using errcode = '42501', hint = 'must_change_password';
    end if;
    if not admin.fn_has_interface_privilege_in_org(v_org, array['WFO_MY_TIMESHEET'], 'UPDATE') then
        raise exception 'Not authorized to save timesheets.' using errcode = '42501';
    end if;
    if v_emp is null then
        raise exception 'No employee record found for the signed-in user.'
            using errcode = 'P0002';
    end if;

    select * into v_ts
    from wfo.wfo_timesheet
    where organization_id = v_org and employee_id = v_emp and week_start = p_week_start;

    if not found then
        insert into wfo.wfo_timesheet (organization_id, employee_id, week_start, status, note)
        values (v_org, v_emp, p_week_start, 'draft', p_note)
        returning * into v_ts;
    else
        if v_ts.status not in ('draft', 'rejected') then
            raise exception 'Timesheet cannot be edited (status: %).',
                v_ts.status using errcode = '55000';
        end if;
    end if;

    -- ⚠️ Inlined from wfo.fn_replace_timesheet_entries (20261014232902), now dropped. Reachable only from here --
    --    v_org/v_emp are this function's OWN session-derived values, never caller-supplied parameters.
    delete from wfo.wfo_timesheet_entry where timesheet_id = v_ts.timesheet_id;
    if p_entries is not null and jsonb_array_length(p_entries) > 0 then
        for v_e in
            select * from jsonb_to_recordset(p_entries) as x(project_id uuid, work_date date, hours numeric, description text)
        loop
            if v_e.project_id is null then
                v_billable := false;
            else
                select (pr.billing_type_code is not null) into v_billable
                from mfin.project pr where pr.id = v_e.project_id and pr.organization_id = v_org;
                if not found then v_billable := false; end if;
            end if;
            insert into wfo.wfo_timesheet_entry (
                timesheet_id, organization_id, employee_id,
                project_id, work_date, hours, description, is_billable
            ) values (
                v_ts.timesheet_id, v_org, v_emp,
                v_e.project_id, v_e.work_date, v_e.hours, v_e.description, v_billable
            );
            v_total_hours := v_total_hours + coalesce(v_e.hours, 0);
        end loop;
    end if;

    update wfo.wfo_timesheet
    set    note        = p_note,
           total_hours = v_total_hours,
           status      = case when status = 'rejected' then 'draft' else status end,
           updated_at  = now()
    where  timesheet_id = v_ts.timesheet_id;

    return wfo.fn_my_timesheet(p_week_start);
end;
$$;

drop function if exists wfo.fn_replace_timesheet_entries(uuid, jsonb, bigint, uuid);

-- ═══════════════════════════════════════════════════════════════════════════════
-- PART L: POSTCONDITIONS
-- ═══════════════════════════════════════════════════════════════════════════════
do $$
begin
  if to_regclass('wfo.wfo_project') is null or to_regclass('wfo.wfo_project_old') is not null then
    raise exception 'Post-condition failed: the rename did not complete as expected.';
  end if;
  if not exists (select 1 from pg_policies where schemaname = 'wfo' and tablename = 'wfo_project' and policyname = 'active_organization_only') then
    raise exception 'Post-condition failed: wfo.wfo_project lost its active_organization_only policy across the rename.';
  end if;
  if to_regprocedure('wfo.fn_replace_timesheet_entries(uuid,jsonb,bigint,uuid)') is not null then
    raise exception 'Post-condition failed: wfo.fn_replace_timesheet_entries still exists.';
  end if;
  if to_regprocedure('wfo.fn_promote_pipeline_project(uuid,uuid,uuid)') is null then
    raise exception 'Post-condition failed: wfo.fn_promote_pipeline_project was not created.';
  end if;
  if (select count(*) from wfo.wfo_project) <> 3 then
    raise exception 'Post-condition failed: wfo.wfo_project row count changed -- no row may be deleted.';
  end if;
end $$;

commit;

notify pgrst, 'reload schema';
