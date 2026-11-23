-- ═══════════════════════════════════════════════════════════════════════════════
-- ROLLBACK 20260930239100 — MFIN project lifecycle status
-- ═══════════════════════════════════════════════════════════════════════════════
-- Returns mfin.project to the two-state status 20260930239100 found. Each
-- project keeps the `status` its stage derived (APPROVED / PLANNED / ACTIVE →
-- ACTIVE, every other stage → INACTIVE); the stage itself is dropped with its
-- column, trigger, mapping function and CHECK. The PROJECT_STATUS code list is
-- untouched (it predates this migration).
-- ═══════════════════════════════════════════════════════════════════════════════
begin;
do $pre$ begin
  if current_user <> 'postgres' then raise exception 'ROLLBACK R0 REFUSED: run as postgres, not %.', current_user; end if;
  if not exists (select 1 from pg_attribute where attrelid = 'mfin.project'::regclass and attname = 'lifecycle_status_code' and not attisdropped) then
    raise exception 'ROLLBACK R1 REFUSED: 20260930239100 is not applied (mfin.project.lifecycle_status_code is missing).';
  end if;
  raise notice 'ROLLBACK PREFLIGHT PASSED.';
end $pre$;

drop trigger if exists trg_mfin_project_lifecycle on mfin.project;
alter table mfin.project drop constraint if exists project_lifecycle_status_chk;
drop function if exists mfin.fn_mfin_project_lifecycle();
drop function if exists mfin.fn_mfin_project_status_for_stage(text);
alter table mfin.project drop column lifecycle_status_code;

do $post$ begin
  if exists (select 1 from mfin.project where status not in ('ACTIVE', 'INACTIVE')) then
    raise exception 'ROLLBACK POST-CONDITION FAILED: a project has a status other than ACTIVE / INACTIVE.';
  end if;
  raise notice 'ROLLBACK 20260930239100 COMPLETE.';
end $post$;
commit;
