-- ═══════════════════════════════════════════════════════════════════════════════
-- 20260930239100  —  MFIN: project lifecycle status (issue #39, MFIN-06 follow-up)
-- ═══════════════════════════════════════════════════════════════════════════════
--
-- WHY. Every MFIN organization is provisioned with a PROJECT_STATUS code list
-- (DRAFT, PROPOSED, APPROVED, PLANNED, ACTIVE, ON_HOLD, COMPLETED, CANCELLED,
-- ARCHIVED — 20260923110000 / 20260930230000), but mfin.project only has the
-- two-state `status` (ACTIVE / INACTIVE) that every document guard, picker and
-- report reads. The Projects screen could therefore only offer an Active toggle.
--
-- WHAT
--   1. mfin.project.lifecycle_status_code — the stage, one of the organization's
--      active PROJECT_STATUS values (or, for an organization that has no such
--      list yet, one of the out-of-the-box codes).
--   2. `status` is DERIVED from the stage and nobody has to change what reads it:
--        APPROVED, PLANNED, ACTIVE                    → status ACTIVE   (usable on documents)
--        DRAFT, PROPOSED, ON_HOLD, COMPLETED,
--        CANCELLED, ARCHIVED, any tenant-added code   → status INACTIVE
--      A CHECK holds the pair consistent even for writers that bypass triggers.
--   3. Writers that only know `status` keep working: an insert without a stage
--      gets ACTIVE (status ACTIVE) or ON_HOLD (status INACTIVE); an update that
--      only flips `status` moves the stage to ACTIVE / ON_HOLD. When a writer
--      changes the stage, the stage wins and `status` follows it.
--   4. Backfill: ACTIVE → ACTIVE, INACTIVE → ON_HOLD. No `status` value changes.
--
-- A stage is validated only when it is set or changed, so deactivating a code
-- value later never blocks editing a project that already carries it.
--
-- APPLY:    after 20260930239000, as postgres. The preflight refuses — and changes
--           nothing — if a project has a status other than ACTIVE / INACTIVE.
-- ROLLBACK: supabase/rollbacks/20260930239100_mfin_project_lifecycle_rollback.sql
-- VERIFY:   supabase/probes/mfin_project_lifecycle_verify.sql
-- ═══════════════════════════════════════════════════════════════════════════════

begin;

do $pre$
declare v_bad text;
begin
  if current_user <> 'postgres' then raise exception 'PREFLIGHT P0 FAILED: apply as postgres, not %.', current_user; end if;
  if to_regprocedure('mfin.fn_mfin_normalize_master_data()') is null
     or to_regprocedure('mfin.fn_mfin_oob_code_value_spec()') is null then
    raise exception 'PREFLIGHT P1 FAILED: apply 20260930239000 first (fn_mfin_normalize_master_data is missing).';
  end if;
  if exists (select 1 from pg_attribute where attrelid = 'mfin.project'::regclass and attname = 'lifecycle_status_code' and not attisdropped) then
    raise exception 'PREFLIGHT P2 FAILED: 20260930239100 is already applied (mfin.project.lifecycle_status_code exists).';
  end if;
  select string_agg(format('%s x%s', coalesce(status, '<null>'), n), ', ') into v_bad
    from (select status, count(*) n from mfin.project where status is distinct from 'ACTIVE' and status is distinct from 'INACTIVE' group by 1) s;
  if v_bad is not null then
    raise exception 'PREFLIGHT P3 FAILED: projects with a status other than ACTIVE / INACTIVE: %. Nothing was changed.', v_bad;
  end if;
  raise notice 'PREFLIGHT PASSED.';
end $pre$;

-- ═══════════════════════════════════════════════════════════════════════════════
-- PART 1 — the column, backfilled from today's status
-- ═══════════════════════════════════════════════════════════════════════════════
alter table mfin.project add column lifecycle_status_code text;
update mfin.project set lifecycle_status_code = case when status = 'ACTIVE' then 'ACTIVE' else 'ON_HOLD' end;
alter table mfin.project alter column lifecycle_status_code set not null;
comment on column mfin.project.lifecycle_status_code is
  'Lifecycle stage (PROJECT_STATUS code list). status is derived: APPROVED/PLANNED/ACTIVE → ACTIVE, every other stage → INACTIVE. 20260930239100.';

-- ═══════════════════════════════════════════════════════════════════════════════
-- PART 2 — the one mapping, and the trigger that applies it
-- ═══════════════════════════════════════════════════════════════════════════════
create or replace function mfin.fn_mfin_project_status_for_stage(p_stage text)
returns text language sql immutable parallel safe set search_path = pg_catalog as $$
  select case when p_stage in ('APPROVED', 'PLANNED', 'ACTIVE') then 'ACTIVE' else 'INACTIVE' end
$$;
comment on function mfin.fn_mfin_project_status_for_stage(text) is
  'Project stage → the two-state status every document guard reads. The single source of this mapping. 20260930239100.';

create or replace function mfin.fn_mfin_project_lifecycle()
returns trigger language plpgsql security definer set search_path = mfin, admin, pg_temp as $$
declare
  v_stage_changed boolean;
  v_has_list boolean;
begin
  new.lifecycle_status_code := nullif(upper(btrim(new.lifecycle_status_code)), '');

  if tg_op = 'INSERT' then
    v_stage_changed := new.lifecycle_status_code is not null;
    if not v_stage_changed then
      new.lifecycle_status_code := case when coalesce(new.status, 'ACTIVE') = 'ACTIVE' then 'ACTIVE' else 'ON_HOLD' end;
    end if;
  else
    v_stage_changed := new.lifecycle_status_code is distinct from old.lifecycle_status_code;
    if new.lifecycle_status_code is null then
      -- a writer that does not know the column sent it back empty: keep the stage
      new.lifecycle_status_code := old.lifecycle_status_code;
      v_stage_changed := false;
    end if;
    if not v_stage_changed and new.status is distinct from old.status then
      -- a status-only writer (the legacy Active toggle, Import's `active` column)
      if new.status = 'ACTIVE' and mfin.fn_mfin_project_status_for_stage(old.lifecycle_status_code) <> 'ACTIVE' then
        new.lifecycle_status_code := 'ACTIVE';
        v_stage_changed := true;
      elsif new.status = 'INACTIVE' and mfin.fn_mfin_project_status_for_stage(old.lifecycle_status_code) = 'ACTIVE' then
        new.lifecycle_status_code := 'ON_HOLD';
        v_stage_changed := true;
      end if;
    end if;
  end if;

  if v_stage_changed then
    select exists (select 1 from admin.code_value v join admin.code_list l on l.id = v.code_list_id
                   where l.list_code = 'PROJECT_STATUS' and v.organization_id = new.organization_id)
      into v_has_list;
    if v_has_list then
      if not exists (select 1 from admin.code_value v join admin.code_list l on l.id = v.code_list_id
                     where l.list_code = 'PROJECT_STATUS' and v.organization_id = new.organization_id
                       and v.status = 'ACTIVE' and upper(v.value_code) = new.lifecycle_status_code) then
        raise exception 'Project status % is not an active value of this organization''s Project Lifecycle Status list.', new.lifecycle_status_code
          using errcode = '23514', hint = 'project_lifecycle_status';
      end if;
    elsif not exists (select 1 from mfin.fn_mfin_oob_code_value_spec() s
                      where s.list_code = 'PROJECT_STATUS' and s.value_code = new.lifecycle_status_code) then
      raise exception 'Project status % is not a Project Lifecycle Status.', new.lifecycle_status_code
        using errcode = '23514', hint = 'project_lifecycle_status';
    end if;
  end if;

  new.status := mfin.fn_mfin_project_status_for_stage(new.lifecycle_status_code);
  return new;
end $$;
comment on function mfin.fn_mfin_project_lifecycle() is
  'BEFORE INSERT/UPDATE on mfin.project: validates a new stage against the organization''s PROJECT_STATUS list and derives status. 20260930239100.';

revoke all on function mfin.fn_mfin_project_status_for_stage(text) from public;
revoke all on function mfin.fn_mfin_project_lifecycle() from public;
grant execute on function mfin.fn_mfin_project_status_for_stage(text) to authenticated, service_role;
grant execute on function mfin.fn_mfin_project_lifecycle() to service_role;

drop trigger if exists trg_mfin_project_lifecycle on mfin.project;
create trigger trg_mfin_project_lifecycle before insert or update on mfin.project
  for each row execute function mfin.fn_mfin_project_lifecycle();

alter table mfin.project add constraint project_lifecycle_status_chk
  check (status = mfin.fn_mfin_project_status_for_stage(lifecycle_status_code));

-- ═══════════════════════════════════════════════════════════════════════════════
-- POST-CONDITIONS
-- ═══════════════════════════════════════════════════════════════════════════════
do $post$
begin
  if exists (select 1 from mfin.project where lifecycle_status_code is null
             or status <> mfin.fn_mfin_project_status_for_stage(lifecycle_status_code)) then
    raise exception 'POST-CONDITION FAILED: a project has no stage or a status that disagrees with it.';
  end if;
  if not exists (select 1 from pg_trigger where tgname = 'trg_mfin_project_lifecycle' and tgenabled = 'O') then
    raise exception 'POST-CONDITION FAILED: trg_mfin_project_lifecycle is missing or disabled.';
  end if;
  raise notice 'POST-CONDITIONS PASSED.';
end $post$;

commit;
