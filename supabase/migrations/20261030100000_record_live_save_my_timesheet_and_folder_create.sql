-- Records production's actual bodies of wfo.fn_save_my_timesheet(date,jsonb,text) and
-- mfin.fn_mfin_document_folder_create(jsonb) in the repository, and restores
-- wfo.fn_replace_timesheet_entries(uuid,jsonb,bigint,uuid), the helper fn_save_my_timesheet's
-- live body calls. It does not change what production does in any way.
--
-- Owner decision (2026-10-30, C16_DRIFT.md rows #24 and #25): production is correct for
-- both functions; the repo is wrong. Row #24: production never got 20261015110000's
-- billable-hours rewrite of fn_save_my_timesheet (it still calls the separate
-- wfo.fn_replace_timesheet_entries(uuid,jsonb,bigint,uuid) helper that file drops). Row
-- #25: production's fn_mfin_document_folder_create was patched directly, outside any
-- migration, to resolve a fiscal year's organization with an EXISTS join on
-- mfin.fiscal_year/mfin.fiscal_calendar instead of calling
-- mfin.fn_mfin_org_of_fiscal_year(v_fy) the way C10b's version in this repo does.
--
-- ⚠️ DEFECT FIXED (found after the first version of this file was committed): the live
-- fn_save_my_timesheet restored below calls wfo.fn_replace_timesheet_entries, but
-- 20261015110000 DROPS that helper (it inlines the same logic directly into its own,
-- unapplied, fn_save_my_timesheet rewrite). On production this was harmless -- the helper
-- is live and untouched, and this migration never ran there. But on a FRESH database
-- replayed from this repo's own migration history, 20261015110000's DROP would already
-- have run, the helper would be missing, and every call to fn_save_my_timesheet would fail
-- with "function wfo.fn_replace_timesheet_entries(...) does not exist" -- the thing a
-- migration-replay database exists to catch. The helper block below runs FIRST, before
-- fn_save_my_timesheet, and restores it (with production's exact grants) whenever it is
-- missing.
--
-- The exact live bodies are captured, read-only, in
-- supabase/ats-adoption/live-snapshots/fn_save_my_timesheet_2026-10-30.sql,
-- fn_mfin_document_folder_create_2026-10-30.sql and
-- fn_replace_timesheet_entries_2026-10-30.sql (pg_get_functiondef, md5(prosrc) and, for the
-- helper, the live ACL, all confirmed against production on 2026-10-30). This file re-creates
-- all three with exactly those bodies -- signature, LANGUAGE, SECURITY DEFINER and
-- search_path unchanged from the snapshots, byte-identical prosrc.
--
-- ⚠️ APPLIED TO PRODUCTION, THIS MIGRATION IS STILL A NO-OP. Production already has the
-- live body for fn_save_my_timesheet and fn_mfin_document_folder_create (their guards find
-- md5(prosrc) already equal to the live value and return without calling CREATE OR
-- REPLACE), and the helper already exists there with the live body (its own guard finds the
-- live md5 and returns too). It exists to fix the REPOSITORY's record -- and, specifically,
-- to make a database REPLAYED FROM THE REPO actually work -- nothing about the live database.
--
-- Forward-only: 20261015110000 and C10b (mfin_c10b_01_download_grants_and_vault_folders)
-- are not edited or reverted, and nothing else either one created or changed is touched --
-- not wfo.wfo_project's rename, not fn_promote_pipeline_project, not fn_save_my_timesheet's
-- or fn_mfin_document_folder_create's own grants (CREATE OR REPLACE with an unchanged
-- signature preserves existing grants; none are restated for those two). The helper's grants
-- ARE restated, deliberately, only in the branch that re-creates it from nothing (a fresh
-- CREATE FUNCTION grants PUBLIC nothing by default but still needs production's explicit
-- service_role-only ACL restated to match, not just whatever Postgres defaults to).
--
-- Rollback: supabase/rollbacks/20261030100000_record_live_save_my_timesheet_and_folder_create_rollback.sql

begin;

-- ============================================================================
-- wfo.fn_replace_timesheet_entries(uuid, jsonb, bigint, uuid) -- restored FIRST: the live
-- fn_save_my_timesheet block below calls it, and must find it already in place.
-- ============================================================================
do $migrate_helper$
declare
  v_md5 text;
  v_live_md5 constant text := '438a308edbf1efbbefc7b4e0ad78a3ee';
  v_sig constant text := 'wfo.fn_replace_timesheet_entries(uuid,jsonb,bigint,uuid)';
  v_ddl constant text := $ddl$
create or replace function wfo.fn_replace_timesheet_entries(p_timesheet_id uuid, p_entries jsonb, p_org bigint, p_emp uuid)
 returns numeric
 language plpgsql
 security definer
 set search_path to 'wfo', 'admin', 'mfin', 'pg_temp'
as $function$
DECLARE
    v_e           record;
    v_billable    boolean;
    v_total_hours numeric := 0;
BEGIN
    DELETE FROM wfo.wfo_timesheet_entry WHERE timesheet_id = p_timesheet_id;

    IF p_entries IS NOT NULL AND jsonb_array_length(p_entries) > 0 THEN
        FOR v_e IN
            SELECT *
            FROM jsonb_to_recordset(p_entries) AS x(
                project_id  uuid,
                work_date   date,
                hours       numeric,
                description text
            )
        LOOP
            IF v_e.project_id IS NULL THEN
                v_billable := false;
            ELSE
                SELECT (pr.billing_type_code IS NOT NULL) INTO v_billable
                FROM mfin.project pr
                WHERE pr.id = v_e.project_id AND pr.organization_id = p_org;
                IF NOT FOUND THEN v_billable := false; END IF;
            END IF;

            INSERT INTO wfo.wfo_timesheet_entry (
                timesheet_id, organization_id, employee_id,
                project_id, work_date, hours, description, is_billable
            ) VALUES (
                p_timesheet_id, p_org, p_emp,
                v_e.project_id, v_e.work_date, v_e.hours, v_e.description, v_billable
            );

            v_total_hours := v_total_hours + COALESCE(v_e.hours, 0);
        END LOOP;
    END IF;

    RETURN v_total_hours;
END;
$function$;
$ddl$;
begin
  select md5(prosrc) into v_md5 from pg_proc where oid = to_regprocedure(v_sig);

  if v_md5 = v_live_md5 then
    raise notice '20261030100000: % already matches production (%). Nothing to do.', v_sig, v_live_md5;
    return;
  end if;

  if v_md5 is not null then
    raise exception '20261030100000: % body is % -- expected either the live value (%) or to not exist at all (20261015110000''s drop already ran). Nothing was changed.',
      v_sig, v_md5, v_live_md5;
  end if;

  -- Does not exist: 20261015110000's DROP already ran (the replay case this fixes), or this
  -- is a database that never had 20261014232902 applied. Re-create it, then restate
  -- production's exact grants -- a fresh CREATE FUNCTION is not production's ACL by default.
  execute v_ddl;

  execute format('revoke all on function %s from public', v_sig);
  if exists (select 1 from pg_roles where rolname = 'anon') then
    execute format('revoke all on function %s from anon', v_sig);
  end if;
  if exists (select 1 from pg_roles where rolname = 'authenticated') then
    execute format('revoke all on function %s from authenticated', v_sig);
  end if;
  if exists (select 1 from pg_roles where rolname = 'service_role') then
    execute format('grant execute on function %s to service_role', v_sig);
  else
    raise exception '20261030100000: role service_role does not exist; cannot grant % production''s ACL.', v_sig;
  end if;

  select md5(prosrc) into v_md5 from pg_proc where oid = to_regprocedure(v_sig);
  if v_md5 <> v_live_md5 then
    raise exception '20261030100000: % came out as %, not the expected live body (%).', v_sig, v_md5, v_live_md5;
  end if;

  if has_function_privilege('service_role', to_regprocedure(v_sig), 'execute') is not true then
    raise exception '20261030100000: % is not executable by service_role after granting it.', v_sig;
  end if;
  if exists (select 1 from pg_roles where rolname = 'anon') and has_function_privilege('anon', to_regprocedure(v_sig), 'execute') is true then
    raise exception '20261030100000: % is executable by anon; production grants it to service_role only.', v_sig;
  end if;
  if exists (select 1 from pg_roles where rolname = 'authenticated') and has_function_privilege('authenticated', to_regprocedure(v_sig), 'execute') is true then
    raise exception '20261030100000: % is executable by authenticated; production grants it to service_role only.', v_sig;
  end if;

  raise notice '20261030100000: % restored with production''s grants (service_role only).', v_sig;
end;
$migrate_helper$;

-- ============================================================================
-- wfo.fn_save_my_timesheet(date, jsonb, text)
-- ============================================================================
do $migrate_wfo$
declare
  v_md5 text;
  v_live_md5 constant text := '3e97687ca31da5c508bad8589431e79e';
  v_repo_md5 constant text := '968cc628751e3d29cf8ca1583f7dbedc'; -- 20261015110000's body
  v_ddl constant text := $ddl$
create or replace function wfo.fn_save_my_timesheet(p_week_start date, p_entries jsonb, p_note text)
 returns jsonb
 language plpgsql
 security definer
 set search_path to 'wfo', 'admin', 'mfin', 'pg_temp'
as $function$
DECLARE
    v_uid         uuid   := auth.uid();
    v_org         bigint := admin.fn_caller_organization_id();
    v_emp         uuid   := wfo.fn_current_employee_id();
    v_ts          wfo.wfo_timesheet;
    v_total_hours numeric;
BEGIN
    IF p_week_start IS NULL OR extract(isodow FROM p_week_start) <> 1 THEN
        RAISE EXCEPTION 'week_start must be a Monday.' USING ERRCODE = '22023';
    END IF;
    IF v_uid IS NULL OR v_org IS NULL THEN
        RAISE EXCEPTION 'No active session.' USING ERRCODE = '28000';
    END IF;
    IF admin.fn_session_must_change_password() THEN
        RAISE EXCEPTION 'You must change your temporary password before using this service.'
            USING ERRCODE = '42501', HINT = 'must_change_password';
    END IF;
    IF NOT admin.fn_has_interface_privilege_in_org(v_org, ARRAY['WFO_MY_TIMESHEET'], 'UPDATE') THEN
        RAISE EXCEPTION 'Not authorized to save timesheets.' USING ERRCODE = '42501';
    END IF;
    IF v_emp IS NULL THEN
        RAISE EXCEPTION 'No employee record found for the signed-in user.'
            USING ERRCODE = 'P0002';
    END IF;

    -- Find or create timesheet header
    SELECT * INTO v_ts
    FROM wfo.wfo_timesheet
    WHERE organization_id = v_org AND employee_id = v_emp AND week_start = p_week_start;

    IF NOT FOUND THEN
        INSERT INTO wfo.wfo_timesheet (organization_id, employee_id, week_start, status, note)
        VALUES (v_org, v_emp, p_week_start, 'draft', p_note)
        RETURNING * INTO v_ts;
    ELSE
        IF v_ts.status NOT IN ('draft', 'rejected') THEN
            RAISE EXCEPTION 'Timesheet cannot be edited (status: %).',
                v_ts.status USING ERRCODE = '55000';
        END IF;
    END IF;

    -- Replace entries via helper (DELETE + INSERT isolated in separate function)
    v_total_hours := wfo.fn_replace_timesheet_entries(v_ts.timesheet_id, p_entries, v_org, v_emp);

    -- Update timesheet header
    UPDATE wfo.wfo_timesheet
    SET    note        = p_note,
           total_hours = v_total_hours,
           status      = CASE WHEN status = 'rejected' THEN 'draft' ELSE status END,
           updated_at  = now()
    WHERE  timesheet_id = v_ts.timesheet_id;

    RETURN wfo.fn_my_timesheet(p_week_start);
END;
$function$;
$ddl$;
begin
  select md5(prosrc) into v_md5 from pg_proc where oid = 'wfo.fn_save_my_timesheet(date,jsonb,text)'::regprocedure;
  if v_md5 is null then
    raise exception '20261030100000: wfo.fn_save_my_timesheet(date,jsonb,text) does not exist. Nothing was changed.';
  end if;
  if v_md5 = v_live_md5 then
    raise notice '20261030100000: wfo.fn_save_my_timesheet already matches production (%). Nothing to do.', v_live_md5;
    return;
  end if;
  if v_md5 is distinct from v_repo_md5 then
    raise exception '20261030100000: wfo.fn_save_my_timesheet body is % -- neither the live value (%) nor 20261015110000''s value (%). Nothing was changed.',
      v_md5, v_live_md5, v_repo_md5;
  end if;

  execute v_ddl;

  select md5(prosrc) into v_md5 from pg_proc where oid = 'wfo.fn_save_my_timesheet(date,jsonb,text)'::regprocedure;
  if v_md5 <> v_live_md5 then
    raise exception '20261030100000: wfo.fn_save_my_timesheet came out as %, not the expected live body (%).', v_md5, v_live_md5;
  end if;
  raise notice '20261030100000: wfo.fn_save_my_timesheet now matches production (%).', v_live_md5;
end;
$migrate_wfo$;

-- ============================================================================
-- mfin.fn_mfin_document_folder_create(jsonb)
-- ============================================================================
do $migrate_mfin$
declare
  v_md5 text;
  v_live_md5 constant text := 'e5faa53fef7d77e3e917178d99186553';
  v_repo_md5 constant text := 'f60e0da664db603a0962bbd5219a6ebb'; -- C10b's body
  v_ddl constant text := $ddl$
create or replace function mfin.fn_mfin_document_folder_create(p_payload jsonb)
 returns jsonb
 language plpgsql
 security definer
 set search_path to 'mfin', 'admin', 'pg_temp'
as $function$
declare
  v_org bigint;
  v_actor uuid := auth.uid();
  v_name text;
  v_type text;
  v_parent uuid;
  v_fy uuid;
  v_quarter int;
  v_id uuid;
begin
  perform mfin.fn_mfin_assert_payload_keys(p_payload,
    array['folderName', 'folderTypeCode', 'parentFolderId', 'fiscalYearId', 'quarterNumber'], 'The folder');
  -- Authenticated, active app user, active organization, CREATE on MFIN_DOC_VAULT.
  v_org := mfin.fn_mfin_write_org('MFIN_DOC_VAULT', 'CREATE');
  if admin.fn_session_must_change_password() is true then
    raise exception 'Password change is required before using this service.' using errcode = '42501';
  end if;

  v_name := nullif(btrim(coalesce(p_payload->>'folderName', '')), '');
  v_type := coalesce(upper(nullif(btrim(coalesce(p_payload->>'folderTypeCode', '')), '')), 'GENERAL');
  v_parent := nullif(p_payload->>'parentFolderId', '')::uuid;
  v_fy := nullif(p_payload->>'fiscalYearId', '')::uuid;
  v_quarter := nullif(p_payload->>'quarterNumber', '')::int;

  if v_name is null then raise exception 'A folder name is required.' using errcode = 'null_value_not_allowed'; end if;
  if length(v_name) > 120 or v_name ~ '[/\\[:cntrl:]]' then
    raise exception 'The folder name must be at most 120 characters with no slashes or control characters.' using errcode = '23514';
  end if;
  if v_type !~ '^[A-Z][A-Z0-9_]{1,39}$' then
    raise exception 'folderTypeCode must be an upper-case code such as GENERAL or TAX.' using errcode = '23514';
  end if;
  if v_quarter is not null and (v_quarter not between 1 and 4 or v_fy is null) then
    raise exception 'quarterNumber must be 1 to 4 and needs a fiscalYearId.' using errcode = '23514';
  end if;
  if v_fy is not null and not exists (select 1 from mfin.fiscal_year fy join mfin.fiscal_calendar fc on fc.id = fy.fiscal_calendar_id
                                      where fy.id = v_fy and fc.organization_id = v_org) then
    raise exception 'That fiscal year does not belong to the current organization.' using errcode = 'foreign_key_violation';
  end if;
  if v_parent is not null and not exists (select 1 from mfin.document_folder f where f.id = v_parent and f.organization_id = v_org and f.status = 'ACTIVE') then
    raise exception 'That parent folder does not exist in this organization.' using errcode = 'foreign_key_violation';
  end if;
  if exists (select 1 from mfin.document_folder f
             where f.organization_id = v_org and f.status <> 'DELETED' and f.parent_folder_id is not distinct from v_parent
               and lower(btrim(f.folder_name)) = lower(v_name)) then
    raise exception 'A folder named "%" already exists here.', v_name using errcode = '23505';
  end if;

  insert into mfin.document_folder (organization_id, parent_folder_id, folder_name, folder_type_code, fiscal_year_id,
                                    quarter_number, created_by, updated_by)
  values (v_org, v_parent, v_name, v_type, v_fy, v_quarter, v_actor, v_actor)
  returning id into v_id;

  perform mfin.fn_mfin_log_audit_event('FOLDER_CREATED', 'document_folder', v_id,
    jsonb_build_object('name', v_name, 'parentFolderId', v_parent, 'folderTypeCode', v_type));

  return jsonb_build_object('folderId', v_id, 'name', v_name, 'status', 'ACTIVE');
end;
$function$;
$ddl$;
begin
  select md5(prosrc) into v_md5 from pg_proc where oid = 'mfin.fn_mfin_document_folder_create(jsonb)'::regprocedure;
  if v_md5 is null then
    raise exception '20261030100000: mfin.fn_mfin_document_folder_create(jsonb) does not exist. Nothing was changed.';
  end if;
  if v_md5 = v_live_md5 then
    raise notice '20261030100000: mfin.fn_mfin_document_folder_create already matches production (%). Nothing to do.', v_live_md5;
    return;
  end if;
  if v_md5 is distinct from v_repo_md5 then
    raise exception '20261030100000: mfin.fn_mfin_document_folder_create body is % -- neither the live value (%) nor C10b''s value (%). Nothing was changed.',
      v_md5, v_live_md5, v_repo_md5;
  end if;

  execute v_ddl;

  select md5(prosrc) into v_md5 from pg_proc where oid = 'mfin.fn_mfin_document_folder_create(jsonb)'::regprocedure;
  if v_md5 <> v_live_md5 then
    raise exception '20261030100000: mfin.fn_mfin_document_folder_create came out as %, not the expected live body (%).', v_md5, v_live_md5;
  end if;
  raise notice '20261030100000: mfin.fn_mfin_document_folder_create now matches production (%).', v_live_md5;
end;
$migrate_mfin$;

notify pgrst, 'reload schema';

commit;
